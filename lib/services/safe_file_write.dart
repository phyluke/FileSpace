import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';

/// Prevents a directory from being copied or moved into its own subtree.
void validateTransferPaths(
  StorageProvider source,
  String sourcePath,
  StorageProvider target,
  String targetPath,
) {
  if (source.id != target.id) return;
  String normalize(String path) => p.posix.normalize(
    '/${path.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '')}',
  );
  final from = normalize(sourcePath);
  final to = normalize(targetPath);
  if (p.posix.isWithin(from, to) || p.posix.isWithin(to, from)) {
    throw StateError('An item cannot be transferred into its own folder tree.');
  }
}

/// Writes a sibling staging file before replacing an existing destination.
/// A failed commit attempts to restore the original from a sibling backup.
Future<void> writeFileSafely(
  StorageProvider provider,
  String destination,
  Stream<List<int>> data, {
  required bool replace,
  List<RemoteEntry>? initialEntries,
  int? length,
  void Function()? beforeCommit,
}) async {
  final parent = p.posix.dirname(destination);
  final name = p.posix.basename(destination);
  final entries = initialEntries ?? await provider.listDirectory(parent);
  final existing = entries.where((entry) => entry.name == name).firstOrNull;
  if (existing != null && (!replace || existing.kind != EntryKind.file)) {
    throw StateError('The destination already exists or is not a file.');
  }
  final names = entries.map((entry) => entry.name).toSet();
  final stamp = DateTime.now().microsecondsSinceEpoch;
  var suffix = 0;
  String unusedName(String kind) {
    String candidate;
    do {
      candidate = '.filespace-$kind-$stamp-${suffix++}';
    } while (names.contains(candidate));
    names.add(candidate);
    return p.posix.join(parent, candidate);
  }

  final staging = unusedName('stage');
  final backup = existing == null ? null : unusedName('backup');

  String? resolvedBackupPath;
  var backupMoved = false;
  var committed = false;
  try {
    final writeStopwatch = Stopwatch()..start();
    debugPrint('[PERF] writeFileSafely: starting provider.writeStream to staging');
    await provider.writeStream(staging, data, length: length);
    debugPrint('[PERF] writeFileSafely: writeStream completed in ${writeStopwatch.elapsedMilliseconds}ms');
    beforeCommit?.call();
    debugPrint('[PERF] writeFileSafely: starting listDirectory after write');
    final current = await provider.listDirectory(parent);
    debugPrint('[PERF] writeFileSafely: listDirectory after write completed in ${writeStopwatch.elapsedMilliseconds}ms');
    final stagedEntry = current
        .where((entry) => entry.name == p.posix.basename(staging))
        .firstOrNull;
    if (stagedEntry == null) {
      throw StateError('The staged file could not be located.');
    }
    final currentEntry = current
        .where((entry) => entry.name == name)
        .firstOrNull;
    if ((existing == null) != (currentEntry == null) ||
        (currentEntry != null && currentEntry.kind != EntryKind.file)) {
      throw StateError('The destination changed during the transfer.');
    }
    if (backup != null) {
      try {
        await provider.rename(currentEntry!.path, backup);
        backupMoved = true;
        // The backup path is the requested backup name (rename preserves it).
        resolvedBackupPath = backup;
      } catch (error) {
        throw StateError(
          'Could not back up the destination. Check $destination and $backup. $error',
        );
      }
    }
    try {
      await provider.rename(stagedEntry.path, destination);
      committed = true;
    } catch (error) {
      if (backupMoved && resolvedBackupPath != null) {
        try {
          await provider.rename(resolvedBackupPath, destination);
          backupMoved = false;
        } catch (restoreError) {
          throw StateError(
            'Replacement failed. The original may be at $backup. '
            'Commit: $error. Restore: $restoreError',
          );
        }
      }
      rethrow;
    }
  } finally {
    if (!committed) {
      try {
        // Staging path is known; delete directly without re-listing.
        await provider.delete(staging, recursive: false);
      } catch (_) {
        // Keep the original error if staging cleanup fails.
      }
    }
    if (committed && backupMoved && resolvedBackupPath != null) {
      try {
        await provider.delete(resolvedBackupPath, recursive: false);
      } catch (_) {
        // The new file is committed. Leave the backup if cleanup fails.
      }
    }
  }
}
