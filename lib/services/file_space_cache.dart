import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class CacheCleanupResult {
  const CacheCleanupResult({
    required this.removedItems,
    required this.freedBytes,
    required this.recentItems,
    required this.failedItems,
  });

  final int removedItems;
  final int freedBytes;
  final int recentItems;
  final int failedItems;
}

/// FileSpace staging files in the app's temporary directory.
class FileSpaceCache {
  FileSpaceCache(this.directory);

  final Directory directory;

  static Future<FileSpaceCache> open() async =>
      FileSpaceCache(await getTemporaryDirectory());

  static final _ownedName = RegExp(
    r'^filespace-(?:preview|open|extract|archive|archive-output|share)-\d+(?:\.[a-zA-Z0-9]{1,16})?$',
  );

  Future<List<FileSystemEntity>> _entries() async {
    if (!await directory.exists()) return [];
    return directory
        .list(followLinks: false)
        .where((entry) => _ownedName.hasMatch(p.basename(entry.path)))
        .toList();
  }

  Future<int> _entrySize(FileSystemEntity entry) async {
    var bytes = 0;
    if (entry is File) return entry.length();
    if (entry is Directory) {
      await for (final child in entry.list(
        recursive: true,
        followLinks: false,
      )) {
        if (child is File) bytes += await child.length();
      }
    }
    return bytes;
  }

  Future<int> size() async {
    var bytes = 0;
    for (final entry in await _entries()) {
      try {
        bytes += await _entrySize(entry);
      } on FileSystemException {
        // Staging files may disappear while being measured.
      }
    }
    return bytes;
  }

  /// Retains recent staging files, which may still be in use.
  Future<CacheCleanupResult> clearStale({
    Duration age = const Duration(hours: 24),
  }) async {
    final cutoff = DateTime.now().subtract(age);
    var removed = 0;
    var freed = 0;
    var recent = 0;
    var failed = 0;
    for (final entry in await _entries()) {
      try {
        final type = await FileSystemEntity.type(
          entry.path,
          followLinks: false,
        );
        if (type != FileSystemEntityType.file &&
            type != FileSystemEntityType.directory) {
          continue;
        }
        if ((await entry.stat()).modified.isAfter(cutoff)) {
          recent++;
          continue;
        }
        var recentChild = false;
        if (type == FileSystemEntityType.directory) {
          await for (final child in (entry as Directory).list(
            recursive: true,
            followLinks: false,
          )) {
            if ((await child.stat()).modified.isAfter(cutoff)) {
              recentChild = true;
              break;
            }
          }
        }
        if (recentChild) {
          recent++;
          continue;
        }
        final bytes = await _entrySize(entry);
        await entry.delete(recursive: type == FileSystemEntityType.directory);
        removed++;
        freed += bytes;
      } on FileSystemException {
        failed++;
      }
    }
    return CacheCleanupResult(
      removedItems: removed,
      freedBytes: freed,
      recentItems: recent,
      failedItems: failed,
    );
  }
}
