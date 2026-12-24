import 'package:path/path.dart' as p;
import 'package:flutter/foundation.dart';

import '../models/remote_entry.dart';

class StorageSpace {
  final int totalBytes;
  final int freeBytes;

  const StorageSpace({required this.totalBytes, required this.freeBytes});

  int get usedBytes => totalBytes - freeBytes;

  double get freeFraction =>
      totalBytes > 0 ? (freeBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
}

enum StorageOperationState { idle, reconnecting, error, available }

abstract class StorageProvider {
  final operationState = ValueNotifier(StorageOperationState.idle);

  void reportOperationSuccess() =>
      operationState.value = StorageOperationState.available;

  void reportOperationFailure(Object error) {
    final message = error.toString().toLowerCase();
    operationState.value =
        message.contains('channel closed') ||
            message.contains('sftp channel closed') ||
            message.contains('errno = 103') ||
            message.contains('errno = 104')
        ? StorageOperationState.reconnecting
        : StorageOperationState.error;
  }

  String get id;
  String get label;

  Future<void> connect();
  Future<void> disconnect();
  Future<void> refreshConnection() async {
    await disconnect();
    await connect();
  }

  Future<StorageSpace> getFreeSpace();
  Future<List<RemoteEntry>> listDirectory(String path);
  Future<void> createDirectory(String path);
  Future<void> delete(String path, {bool recursive = true});

  /// Deletes with a verify/reconnect/retry pass to absorb lost responses and
  /// stale remote sessions without reporting already-completed deletes as
  /// failures. All user initiated deletes should use this method.
  Future<void> deleteResilient(String path, {bool recursive = true}) async {
    try {
      await delete(path, recursive: recursive);
      return;
    } catch (error, stackTrace) {
      var exists = await pathExists(path);
      if (exists == false) return;

      try {
        await refreshConnection();
      } catch (_) {
        exists = await pathExists(path);
        if (exists == false) return;
        Error.throwWithStackTrace(error, stackTrace);
      }

      exists = await pathExists(path);
      if (exists == false) return;
      try {
        await delete(path, recursive: recursive);
      } catch (retryError, retryStackTrace) {
        exists = await pathExists(path);
        if (exists == false || (exists == null && _looksMissing(retryError))) {
          return;
        }
        Error.throwWithStackTrace(retryError, retryStackTrace);
      }
    }
  }

  Future<bool?> pathExists(String path) async {
    final target = p.posix.normalize(path.trim().replaceAll('\\', '/'));
    final name = p.posix.basename(target);
    final parent = p.posix.dirname(target);
    try {
      final entries = await listDirectory(parent == '.' ? '/' : parent);
      return entries.any((entry) => entry.name == name);
    } catch (_) {
      return null;
    }
  }

  bool _looksMissing(Object error) {
    final details = error.toString().toLowerCase();
    return details.contains('status_object_name_not_found') ||
        details.contains('filenotfound') ||
        details.contains('file not found') ||
        details.contains('no such file') ||
        details.contains('not found') ||
        details.contains('errno=2') ||
        details.contains('http 404') ||
        details.contains('http 410');
  }

  Future<void> rename(String oldPath, String newPath);

  /// Whether rename can also move an item between directories.
  bool get supportsPathMove => true;
  Stream<List<int>> openRead(String path);

  /// Reads at most [length] bytes beginning at [start]. Providers with native
  /// random access should override this method. The default remains compatible
  /// with sequential providers, but seeking on those providers may restart a
  /// stream and is intentionally advertised as unsupported.
  bool get supportsRangeRead => false;

  /// True for providers that can stream incrementally from byte zero but do
  /// not support efficient offsets. Range requests then discard the prefix.
  bool get supportsProgressiveRead => false;

  Stream<List<int>> readRange(String path, int start, int length) async* {
    if (start < 0 || length < 0) {
      throw RangeError('Range start and length must be non-negative.');
    }
    var skipped = 0;
    var remaining = length;
    await for (final chunk in openRead(path)) {
      if (remaining == 0) break;
      final skipNow = (start - skipped).clamp(0, chunk.length).toInt();
      skipped += skipNow;
      if (skipped < start) continue;
      final available = chunk.length - skipNow;
      final take = available < remaining ? available : remaining;
      if (take > 0) {
        yield chunk.sublist(skipNow, skipNow + take);
        remaining -= take;
      }
    }
  }

  Future<void> writeStream(String path, Stream<List<int>> data, {int? length});
}

/// Calculates the combined size of files below a directory without blocking
/// the caller's UI while the provider lists each subdirectory.
Future<int> calculateStorageFolderSize(
  StorageProvider provider,
  String rootPath,
) async {
  final pendingDirectories = <String>[rootPath];
  final visitedDirectories = <String>{};
  var totalBytes = 0;

  while (pendingDirectories.isNotEmpty) {
    final directory = pendingDirectories.removeLast();
    final normalized = p.posix.normalize(directory.replaceAll('\\', '/'));
    if (!visitedDirectories.add(normalized)) continue;

    final entries = await provider.listDirectory(directory);
    for (final entry in entries) {
      if (entry.isDirectory) {
        pendingDirectories.add(entry.path);
      } else {
        totalBytes += entry.sizeBytes;
      }
    }
  }

  return totalBytes;
}
