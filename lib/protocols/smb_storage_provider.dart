import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import 'storage_provider.dart';

class SmbStorageProvider extends StorageProvider {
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
  bool get isConnected => _pool != null;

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

  Smb2Pool get _activePool =>
      _pool ?? (throw StateError('SMB is disconnected.'));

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
    return StorageSpace(
      totalBytes: stat.totalSize,
      freeBytes: stat.availableSize,
    );
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    late final List<dynamic> entries;
    try {
      entries = (await _activePool.listDirectory(
        _normalize(path),
      )).cast<dynamic>();
    } catch (error) {
      throw _explainSmbConnectionError(error, host);
    }
    final mapped = entries
        .map(
          (entry) => RemoteEntry(
            name: entry.name,
            path: _join(path, entry.name),
            kind: entry.isDirectory ? EntryKind.directory : EntryKind.file,
            sizeBytes: entry.isFile ? entry.size : 0,
            modified: entry.stat.modified,
          ),
        )
        .toList();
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
    try {
      await _deleteTarget(target, recursive: recursive);
    } catch (error) {
      if (_isMissingPath(error)) {
        if (!await _targetExists(target)) return;
      } else if (!_isConnectionFailure(error)) {
        rethrow;
      }

      try {
        await disconnect();
      } catch (_) {
        _pool = null;
      }
      await connect();
      final exists = await _targetExists(target);
      if (!exists) return;
      try {
        await _deleteTarget(target, recursive: recursive);
      } catch (retryError) {
        if (_isMissingPath(retryError) &&
            !await _targetExists(target)) {
          return;
        }
        rethrow;
      }
    }
  }

  Future<void> _deleteTarget(String target, {required bool recursive}) async {
    target = _normalize(target);
    final pool = _activePool;
    final stat = await pool.stat(target);
    if (stat.isDirectory) {
      if (recursive) {
        final children = (await pool.listDirectory(target)).cast<dynamic>();
        for (final child in children) {
          await _deleteTarget(
            _join(target, child.name as String),
            recursive: true,
          );
        }
      }
      await pool.rmdir(target);
    } else {
      await pool.deleteFile(target);
    }
  }

  Future<bool> _targetExists(String target) async {
    try {
      await _activePool.stat(_normalize(target));
      return true;
    } catch (error) {
      if (_isMissingPath(error)) return false;
      rethrow;
    }
  }

  @override
  Future<bool?> pathExists(String path) async {
    try {
      return await _targetExists(path);
    } catch (_) {
      return null;
    }
  }

  bool _isMissingPath(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('status_object_name_not_found') ||
        text.contains('smb2errortype.filenotfound') ||
        text.contains('file not found') ||
        text.contains('no such file') ||
        text.contains('errno=2');
  }

  bool _isConnectionFailure(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('smb2errortype.connection') ||
        text.contains('read from socket failed') ||
        text.contains('remote closed connection') ||
        text.contains('connection reset') ||
        text.contains('socket closed');
  }

  @override
  Future<void> rename(String oldPath, String newPath) =>
      _activePool.rename(_normalize(oldPath), _normalize(newPath));

  @override
  Stream<List<int>> openRead(String path) =>
      _activePool.streamFile(_normalize(path));

  @override
  bool get supportsRangeRead => true;

  @override
  Stream<List<int>> readRange(String path, int start, int length) {
    return _readRange(path, start, length);
  }

  /// Diagnostic variant used by the video-start trace. The callback is invoked
  /// after the pool has opened the file handle and after the first data chunk.
  Stream<List<int>> readRangeWithTiming(
    String path,
    int start,
    int length, {
    required int knownSize,
    required void Function(
      String stage,
      int offset,
      int requestedLength,
      int actualLength,
      int elapsedMilliseconds,
    )
    onTiming,
  }) =>
      _readRange(path, start, length, knownSize: knownSize, onTiming: onTiming);

  Stream<List<int>> _readRange(
    String path,
    int start,
    int length, {
    int? knownSize,
    void Function(
      String stage,
      int offset,
      int requestedLength,
      int actualLength,
      int elapsedMilliseconds,
    )?
    onTiming,
  }) {
    if (start < 0 || length < 0) {
      return Stream<List<int>>.error(
        RangeError('Range start and length must be non-negative.'),
      );
    }
    if (length == 0) return const Stream<List<int>>.empty();

    final rangeWatch = Stopwatch()..start();
    final controller = StreamController<List<int>>();
    var cancelled = false;
    controller.onCancel = () {
      // dart_smb2 0.1.3 does not accept a cancel token on Smb2File.read.
      // Stop issuing more reads as soon as the HTTP consumer disconnects; the
      // one SMB request already in flight must finish before withFile closes.
      cancelled = true;
    };

    late final Future<void> readTask;
    try {
      readTask = _activePool.withFile(_normalize(path), (file) async {
        onTiming?.call(
          'handle-acquired',
          start,
          0,
          0,
          rangeWatch.elapsedMilliseconds,
        );
        var offset = start;
        var remaining = length;
        var isFirstChunk = true;
        while (!cancelled && remaining > 0) {
          final requested = math.min(remaining, 512 * 1024);
          final chunk = await file.read(offset: offset, length: requested);
          if (chunk.isEmpty) break;
          if (cancelled) break;
          if (isFirstChunk) {
            onTiming?.call(
              'first-chunk',
              offset,
              requested,
              chunk.length,
              rangeWatch.elapsedMilliseconds,
            );
            isFirstChunk = false;
          }
          if (controller.hasListener) controller.add(chunk);
          offset += chunk.length;
          remaining -= chunk.length;
        }
      }, knownSize: knownSize);
    } catch (error, stackTrace) {
      readTask = Future<void>.error(error, stackTrace);
    }

    unawaited(
      readTask.then<void>(
        (_) async {
          if (!controller.isClosed) await controller.close();
        },
        onError: (Object error, StackTrace stackTrace) async {
          if (!cancelled && controller.hasListener) {
            controller.addError(error, stackTrace);
          }
          if (!controller.isClosed) await controller.close();
        },
      ),
    );
    return controller.stream;
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) => _activePool.streamWrite(_normalize(path), data.map(Uint8List.fromList));

  String _normalize(String path) {
    final normalized = p.posix.normalize(path.trim().replaceAll('\\', '/'));
    return normalized == '.' ? '' : normalized.replaceFirst(RegExp(r'^/+'), '');
  }

  String _join(String directory, String name) {
    final normalized = p.posix.normalize(
      directory.trim().replaceAll('\\', '/'),
    );
    final rootedDirectory = normalized == '.' || normalized.isEmpty
        ? '/'
        : normalized.startsWith('/')
        ? normalized
        : '/$normalized';
    // Keep UI paths rooted and share-relative. _normalize strips the leading
    // slash only when sending the path to the SMB protocol client.
    return p.posix.join(rootedDirectory, name);
  }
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
