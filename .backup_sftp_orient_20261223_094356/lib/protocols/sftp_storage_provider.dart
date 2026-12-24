import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import 'storage_provider.dart';
import 'tls_certificate.dart';

class SftpStorageProvider extends StorageProvider {
  @override
  final String id;

  @override
  final String label;

  final String host;
  final int port;
  final String username;
  final String password;
  final String? privateKeyPem;
  final String privateKeyPassphrase;
  final String? knownHostFingerprint;
  final String rootPath;

  SSHClient? _client;
  SftpClient? _sftp;
  Future<void>? _connectFuture;

  SftpStorageProvider({
    required this.id,
    required this.label,
    required this.host,
    this.port = 22,
    required this.username,
    this.password = '',
    this.privateKeyPem,
    this.privateKeyPassphrase = '',
    this.knownHostFingerprint,
    this.rootPath = '/',
  });

  SftpClient get _activeSftp {
    final sftp = _sftp;
    if (sftp == null) {
      throw StateError('SFTP client is not connected for $label');
    }
    return sftp;
  }

  String _resolvePath(String path) {
    if (path.isEmpty) return rootPath;
    if (path.startsWith('/')) return path;
    return p.posix.join(rootPath, path);
  }

  @override
  Future<void> connect() async { if (_sftp != null) return; if (_connectFuture != null) return _connectFuture!; _connectFuture = _connectInternal(); try { await _connectFuture; } finally { _connectFuture = null; } } Future<void> _connectInternal() async {
    final socket = await SSHSocket.connect(host, port);
    final identities = privateKeyPem != null && privateKeyPem!.isNotEmpty
        ? SSHKeyPair.fromPem(privateKeyPem!, privateKeyPassphrase)
        : null;

    String? receivedFingerprint;
    String? receivedKeyType;
    final client = SSHClient(
      socket,
      username: username,
      identities: identities,
      onPasswordRequest: () => password,
      onVerifyHostKey: (type, fingerprint) {
        receivedKeyType = type;
        receivedFingerprint = utf8.decode(fingerprint);
        final expected = normalizeFingerprint(knownHostFingerprint); final actual = normalizeFingerprint(receivedFingerprint); return expected.isNotEmpty && actual == expected;
      },
    );

    try {
      await client.authenticated;
    } catch (error) {
      client.close();
      if (receivedFingerprint != null &&
          receivedFingerprint != knownHostFingerprint) {
        throw SftpHostKeyException(
          receivedKeyType ?? 'SSH host key',
          receivedFingerprint!,
          knownHostFingerprint,
        );
      }
      rethrow;
    }
    final sftp = await client.sftp();
    _client = client;
    _sftp = sftp;
  }

  @override
  Future<void> disconnect() async {
    final sftp = _sftp;
    final client = _client;
    _sftp = null;
    _client = null;
    try { sftp?.close(); } catch (_) {} try { client?.close(); await client?.done; } catch (_) {}
  }

  @override
  Future<StorageSpace> getFreeSpace() async {
    _activeSftp;
    return const StorageSpace(totalBytes: 0, freeBytes: 0);
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    final target = _resolvePath(path);
    final items = await _activeSftp.listdir(target);
    final entries = <RemoteEntry>[];

    for (final item in items) {
      final name = item.filename;
      if (name == '.' || name == '..') continue;
      final attrs = item.attr;
      final kind = attrs.isDirectory
          ? EntryKind.directory
          : attrs.isSymbolicLink
          ? EntryKind.symlink
          : EntryKind.file;

      final modifiedSec = attrs.modifyTime;
      entries.add(
        RemoteEntry(
          name: name,
          path: p.posix.join(target, name),
          kind: kind,
          sizeBytes: kind == EntryKind.file ? (attrs.size ?? 0) : 0,
          modified: modifiedSec != null
              ? DateTime.fromMillisecondsSinceEpoch(modifiedSec * 1000)
              : null,
        ),
      );
    }

    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  @override
  Future<void> createDirectory(String path) async {
    await _activeSftp.mkdir(_resolvePath(path));
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    final target = _resolvePath(path);
    final stat = await _activeSftp.stat(target);
    if (stat.isDirectory) {
      if (recursive) {
        final children = await _activeSftp.listdir(target);
        for (final child in children) {
          if (child.filename == '.' || child.filename == '..') continue;
          await delete(p.posix.join(target, child.filename), recursive: true);
        }
      }
      await _activeSftp.rmdir(target);
    } else {
      await _activeSftp.remove(target);
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await _activeSftp.rename(_resolvePath(oldPath), _resolvePath(newPath));
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    final file = await _activeSftp.open(
      _resolvePath(path),
      mode: SftpFileOpenMode.read,
    );
    try {
      await for (final chunk in file.read()) {
        yield chunk;
      }
    } finally {
      await file.close();
    }
  }

  @override
  bool get supportsRangeRead => true;

  @override
  Stream<List<int>> readRange(String path, int start, int length) async* {
    if (start < 0 || length < 0) {
      throw RangeError('Range start and length must be non-negative.');
    }
    if (length == 0) return;
    final file = await _activeSftp.open(
      _resolvePath(path),
      mode: SftpFileOpenMode.read,
    );
    try {
      await for (final chunk in file.read(length: length, offset: start)) {
        yield chunk;
      }
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) async {
    final file = await _activeSftp.open(
      _resolvePath(path),
      mode:
          SftpFileOpenMode.create |
          SftpFileOpenMode.write |
          SftpFileOpenMode.truncate,
    );
    try {
      final uintStream = data.map((chunk) => Uint8List.fromList(chunk));
      await file.write(uintStream).done;
    } finally {
      await file.close();
    }
  }
}

class SftpHostKeyException implements Exception {
  final String keyType;
  final String receivedFingerprint;
  final String? expectedFingerprint;

  const SftpHostKeyException(
    this.keyType,
    this.receivedFingerprint,
    this.expectedFingerprint,
  );

  @override
  String toString() => expectedFingerprint == null
      ? 'Verify the SFTP server fingerprint before trusting it: $receivedFingerprint'
      : 'SFTP host key changed. Expected $expectedFingerprint but received $receivedFingerprint';
}
