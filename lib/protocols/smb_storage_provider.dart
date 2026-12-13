import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import 'storage_provider.dart';

class SmbStorageProvider implements StorageProvider {
  @override
  final String id;

  @override
  final String label;

  final String host;
  final String share;
  final String username;
  final String password;
  final String domain;
  final bool encrypt;
  final Duration timeout;

  Smb2Pool? _pool;

  SmbStorageProvider({
    required this.id,
    required this.label,
    required this.host,
    required this.share,
    this.username = '',
    this.password = '',
    this.domain = '',
    this.encrypt = false,
    this.timeout = const Duration(seconds: 15),
  });

  Smb2Pool get _activePool => _pool ?? (throw StateError('SMB is disconnected.'));

  static Future<List<dynamic>> listShares({
    required String host,
    required String username,
    required String password,
    required String domain,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    try {
      return (await Smb2Pool.listSharesOn(
        host: host,
        user: username,
        password: password,
        domain: domain,
        timeoutSeconds: timeout.inSeconds,
      )).cast<dynamic>();
    } catch (error) {
      throw _explainSmbConnectionError(error, host);
    }
  }

  @override
  Future<void> connect() async {
    if (_pool != null) return;
    if (share.trim().isEmpty) throw ArgumentError('Choose an SMB share.');
    try {
      _pool = await Smb2Pool.connect(
        host: host,
        share: share,
        user: username,
        password: password,
        domain: domain,
        seal: encrypt,
        timeoutSeconds: timeout.inSeconds,
      );
    } catch (error) {
      throw _explainSmbConnectionError(error, host);
    }
  }

  @override
  Future<void> disconnect() async {
    final pool = _pool;
    _pool = null;
    if (pool != null) await pool.disconnect();
  }

  @override
  Future<StorageSpace> getFreeSpace() async {
    final stat = await _activePool.statvfs('');
    return StorageSpace(totalBytes: stat.totalSize, freeBytes: stat.availableSize);
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    late final List<dynamic> entries;
    try {
      entries = (await _activePool.listDirectory(_normalize(path))).cast<dynamic>();
    } catch (error) {
      throw _explainSmbConnectionError(error, host);
    }
    final mapped = entries.map((entry) => RemoteEntry(
      name: entry.name,
      path: _join(path, entry.name),
      kind: entry.isDirectory ? EntryKind.directory : EntryKind.file,
      sizeBytes: entry.isFile ? entry.size : 0,
      modified: entry.stat.modified,
    )).toList();
    mapped.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return mapped;
  }

  @override
  Future<void> createDirectory(String path) async {
    final parts = _normalize(path).split('/').where((part) => part.isNotEmpty);
    var current = '';
    for (final part in parts) {
      current = current.isEmpty ? part : '$current/$part';
      if (!await _activePool.exists(current)) await _activePool.mkdir(current);
    }
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    final target = _normalize(path);
    final stat = await _activePool.stat(target);
    if (stat.isDirectory) {
      if (recursive) {
        for (final child in await listDirectory(target)) {
          await delete(child.path, recursive: true);
        }
      }
      await _activePool.rmdir(target);
    } else {
      await _activePool.deleteFile(target);
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) =>
      _activePool.rename(_normalize(oldPath), _normalize(newPath));

  @override
  Stream<List<int>> openRead(String path) => _activePool.streamFile(_normalize(path));

  @override
  Future<void> writeStream(String path, Stream<List<int>> data, {int? length}) =>
      _activePool.streamWrite(
        _normalize(path),
        data.map(Uint8List.fromList),
      );

  String _normalize(String path) {
    final normalized = p.posix.normalize(path.trim().replaceAll('\\', '/'));
    return normalized == '.' ? '' : normalized.replaceFirst(RegExp(r'^/+'), '');
  }

  String _join(String directory, String name) =>
      p.posix.join(_normalize(directory), name);
}

Object _explainSmbConnectionError(Object error, String host) {
  final details = error.toString();
  if (details.contains('113') ||
      details.toLowerCase().contains('network is unreachable') ||
      details.toLowerCase().contains('no route to host')) {
    return StateError(
      'Cannot reach the NAS at $host on SMB port 445. Check the NAS address, '
      'that this device can reach the NAS network, and that SMB is enabled.',
    );
  }
  return StateError('SMB connection to $host failed: $details');
}
