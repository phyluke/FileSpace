import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ftpconnect/ftpconnect.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/remote_entry.dart';
import 'storage_provider.dart';
import 'tls_certificate.dart';

class FtpStorageProvider implements StorageProvider {
  @override
  final String id;
  @override
  final String label;

  final String host;
  final int port;
  final String username;
  final String password;
  final String rootPath;
  final bool explicitTls;
  final bool implicitTls;
  final bool passive;
  final String? trustedCertificateFingerprint;
  final String? trustedCertificatePem;

  late final FTPConnect _client = FTPConnect(
    host,
    port: port,
    user: username.isEmpty ? 'anonymous' : username,
    pass: password,
    securityType: implicitTls
        ? SecurityType.ftps
        : explicitTls
            ? SecurityType.ftpes
            : SecurityType.ftp,
    timeout: 20,
  );
  bool _connected = false;

  FtpStorageProvider({
    required this.id,
    required this.label,
    required this.host,
    this.port = 21,
    this.username = '',
    this.password = '',
    this.rootPath = '/',
    this.explicitTls = false,
    this.implicitTls = false,
    this.passive = true,
    this.trustedCertificateFingerprint,
    this.trustedCertificatePem,
  });

  String _resolve(String path) {
    final value = path.isEmpty ? rootPath : path;
    return p.posix.normalize(value.startsWith('/') ? value : p.posix.join(rootPath, value));
  }

  @override
  Future<void> connect() async {
    if (_connected) return;
    if (!passive) {
      throw UnsupportedError('FTP active mode is not supported by the pinned FTP client.');
    }
    if (implicitTls || explicitTls) await _verifyFtpsCertificate();
    if (!await _client.connect()) throw StateError('FTP server refused the connection.');
    _connected = true;
    final root = _resolve('');
    if (root != '/' && root.isNotEmpty) await _client.changeDirectory(root);
  }

  Future<void> _verifyFtpsCertificate() async {
    if (trustedCertificatePem != null && trustedCertificatePem!.isNotEmpty) {
      SecurityContext.defaultContext.setTrustedCertificatesBytes(
        utf8.encode(trustedCertificatePem!),
      );
    }

    X509Certificate? rejectedCertificate;
    bool verify(X509Certificate certificate) {
      rejectedCertificate = certificate;
      return trustedCertificateFingerprint != null &&
          certificateFingerprint(certificate) == trustedCertificateFingerprint;
    }

    if (implicitTls) {
      try {
        final secure = await SecureSocket.connect(
          host,
          port,
          onBadCertificate: verify,
          timeout: const Duration(seconds: 20),
        );
        await secure.close();
      } catch (_) {
        if (rejectedCertificate != null) {
          throw TlsCertificateTrustException.fromCertificate(
            host,
            port,
            rejectedCertificate!,
          );
        }
        rethrow;
      }
    } else {
      final socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 20),
      );
      final lines = StreamIterator<String>(
        socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()),
      );
      Future<String> response() async {
        if (!await lines.moveNext()) throw const SocketException('FTPS server closed the connection.');
        var line = lines.current;
        final code = line.length >= 3 ? line.substring(0, 3) : '';
        while (line.length >= 4 && line.substring(0, 3) == code && line[3] == '-') {
          if (!await lines.moveNext()) throw const SocketException('Incomplete FTPS response.');
          line = lines.current;
        }
        return line;
      }

      try {
        final greeting = await response();
        if (!greeting.startsWith('220')) throw SocketException('FTPS greeting failed: $greeting');
        socket.write('AUTH TLS\r\n');
        final auth = await response();
        if (!auth.startsWith('234')) throw SocketException('FTPS AUTH TLS failed: $auth');
        await lines.cancel();
        try {
          final secure = await SecureSocket.secure(
            socket,
            host: host,
            onBadCertificate: verify,
          ).timeout(const Duration(seconds: 20));
          await secure.close();
        } catch (_) {
          if (rejectedCertificate != null) {
            throw TlsCertificateTrustException.fromCertificate(
              host,
              port,
              rejectedCertificate!,
            );
          }
          rethrow;
        }
      } finally {
        await lines.cancel();
        socket.destroy();
      }
    }

    if (rejectedCertificate != null &&
        trustedCertificateFingerprint != certificateFingerprint(rejectedCertificate!)) {
      throw TlsCertificateTrustException.fromCertificate(
        host,
        port,
        rejectedCertificate!,
      );
    }
    if (rejectedCertificate != null) {
      SecurityContext.defaultContext.setTrustedCertificatesBytes(
        utf8.encode(rejectedCertificate!.pem),
      );
    }
  }

  @override
  Future<void> disconnect() async {
    if (_connected) await _client.disconnect();
    _connected = false;
  }

  @override
  Future<StorageSpace> getFreeSpace() async =>
      const StorageSpace(totalBytes: 0, freeBytes: 0);

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    _requireConnected();
    final target = _resolve(path);
    final previousDirectory = await _client.currentDirectory();
    try {
      if (!await _client.changeDirectory(target)) {
        throw FileSystemException('FTP could not open the directory.', target);
      }
      final rows = await _client.listDirectoryContent();
      final entries = rows.where((entry) => entry.name != '.' && entry.name != '..').map((entry) {
        final kind = switch (entry.type) {
          FTPEntryType.dir => EntryKind.directory,
          FTPEntryType.link => EntryKind.symlink,
          _ => EntryKind.file,
        };
        return RemoteEntry(
          name: entry.name,
          path: p.posix.join(target, entry.name),
          kind: kind,
          sizeBytes: entry.size ?? 0,
          modified: entry.modifyTime,
          permissions: entry.permission,
        );
      }).toList();
      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return entries;
    } finally {
      await _client.changeDirectory(previousDirectory);
    }
  }

  @override
  Future<void> createDirectory(String path) async {
    _requireConnected();
    if (!await _client.makeDirectory(_resolve(path))) throw StateError('FTP could not create the directory.');
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    _requireConnected();
    final target = _resolve(path);
    final parent = p.posix.dirname(target);
    final name = p.posix.basename(target);
    RemoteEntry? entry;
    for (final row in await listDirectory(parent)) {
      if (row.name == name) {
        entry = row;
        break;
      }
    }
    if (entry == null) throw FileSystemException('Remote item not found.', target);
    if (entry.isDirectory && recursive) {
      for (final child in await listDirectory(target)) {
        await delete(child.path, recursive: true);
      }
    }
    final success = entry.isDirectory
        ? await _client.deleteDirectory(target)
        : await _client.deleteFile(target);
    if (!success) throw FileSystemException('FTP could not delete the item.', target);
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    _requireConnected();
    if (!await _client.rename(_resolve(oldPath), _resolve(newPath))) {
      throw FileSystemException('FTP could not rename the item.', oldPath);
    }
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    _requireConnected();
    final tempDir = await getTemporaryDirectory();
    final file = File(p.join(tempDir.path, 'filespace-ftp-${DateTime.now().microsecondsSinceEpoch}'));
    try {
      if (!await _client.downloadFile(_resolve(path), file)) {
        throw FileSystemException('FTP download failed.', path);
      }
      yield* file.openRead();
    } finally {
      if (await file.exists()) await file.delete();
    }
  }

  @override
  Future<void> writeStream(String path, Stream<List<int>> data, {int? length}) async {
    _requireConnected();
    final tempDir = await getTemporaryDirectory();
    final tempFolder = await Directory(
      p.join(tempDir.path, 'filespace-ftp-${DateTime.now().microsecondsSinceEpoch}'),
    ).create();
    final target = _resolve(path);
    final file = File(p.join(tempFolder.path, p.posix.basename(target)));
    final previousDirectory = await _client.currentDirectory();
    try {
      final sink = file.openWrite();
      await sink.addStream(data);
      await sink.close();
      if (!await _client.changeDirectory(p.posix.dirname(target)) ||
          !await _client.uploadFile(file)) {
        throw FileSystemException('FTP upload failed.', path);
      }
    } finally {
      await _client.changeDirectory(previousDirectory);
      if (await tempFolder.exists()) await tempFolder.delete(recursive: true);
    }
  }

  void _requireConnected() {
    if (!_connected) throw StateError('FTP is disconnected.');
  }
}
