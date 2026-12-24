part of '../main.dart';

extension _CopyMoveOperations on _FileSpaceAppState {
  Future<void> _transferBetweenProviders(
    StorageProvider sourceProvider,
    String sourcePath,
    StorageProvider targetProvider,
    String targetPath, {
    required bool move,
    _TransferCancellation? cancellation,
    void Function(double progress)? onProgress,
  }) async {
    validateTransferPaths(
      sourceProvider,
      sourcePath,
      targetProvider,
      targetPath,
    );
    final sameProvider = sourceProvider.id == targetProvider.id;
    var sameItem =
        sameProvider &&
        p.posix.normalize(sourcePath) == p.posix.normalize(targetPath);
    String? sourceDisplayName;
    if (sameProvider &&
        p.posix.dirname(sourcePath) == p.posix.dirname(targetPath)) {
      final siblings = await sourceProvider.listDirectory(
        p.posix.dirname(sourcePath),
      );
      final sourceEntry = siblings
          .where((entry) => entry.path == sourcePath)
          .firstOrNull;
      if (sourceEntry != null) {
        sourceDisplayName = sourceEntry.name;
        sameItem = sameItem || sourceEntry.name == p.posix.basename(targetPath);
      }
    }
    if (sameItem) {
      if (move) {
        throw StateError('The item is already in this folder.');
      }
      final parent = p.posix.dirname(sourcePath);
      final fileName = sourceDisplayName ?? p.posix.basename(sourcePath);
      final extension = p.posix.extension(fileName);
      final stem = extension.isEmpty
          ? fileName
          : fileName.substring(0, fileName.length - extension.length);
      final siblings = await targetProvider.listDirectory(parent);
      final existing = siblings.map((entry) => entry.name).toSet();
      var suffix = 1;
      var candidateName = '$stem (copy)$extension';
      while (existing.contains(candidateName)) {
        suffix++;
        candidateName = '$stem (copy $suffix)$extension';
      }
      targetPath = p.posix.join(parent, candidateName);
    }
    if (sourceProvider.id == targetProvider.id &&
        move &&
        (sourceProvider.supportsPathMove ||
            p.posix.dirname(sourcePath) == p.posix.dirname(targetPath)) &&
        await targetProvider.pathExists(targetPath) == false) {
      cancellation?.throwIfCancelled();
      await sourceProvider.rename(sourcePath, targetPath);
      if (cancellation?.isCancelled == true) {
        try {
          await sourceProvider.rename(targetPath, sourcePath);
        } catch (_) {
          // Preserve the cancellation outcome; a provider may not support rollback rename.
        }
        cancellation?.throwIfCancelled();
      }
      onProgress?.call(1);
      return;
    }
    final sourceParent = p.posix.dirname(sourcePath);
    final sourceName = p.posix.basename(sourcePath);
    final sourceEntries = await sourceProvider.listDirectory(sourceParent);
    RemoteEntry? sourceEntry;
    for (final entry in sourceEntries) {
      if (entry.path == sourcePath || entry.name == sourceName) {
        sourceEntry = entry;
        break;
      }
    }
    final selectedSourceEntry = sourceEntry;
    if (selectedSourceEntry == null) {
      throw FileSystemException('Source item not found.', sourcePath);
    }

    var totalBytes = 0;
    var emptyFiles = 0;
    var measuredDirs = 0;
    final measureClock = Stopwatch()..start();
    Future<void> measure(RemoteEntry item, int depth) async {
      cancellation?.throwIfCancelled();
      if (item.isDirectory) {
        if (sourceProvider.id != 'local' &&
            (depth >= 3 || measuredDirs >= 64 || measureClock.elapsedMilliseconds > 1500)) {
          return;
        }
        measuredDirs++;
        final children = await sourceProvider.listDirectory(item.path);
        for (final child in children) {
          cancellation?.throwIfCancelled();
          await measure(child, depth + 1);
        }
      } else {
        totalBytes += item.sizeBytes;
        if (item.sizeBytes == 0) emptyFiles++;
      }
    }

    if (selectedSourceEntry.isDirectory) { await measure(selectedSourceEntry, 0); } else { totalBytes = selectedSourceEntry.sizeBytes; if (selectedSourceEntry.sizeBytes == 0) emptyFiles++; }
    var copiedBytes = 0;
    var copiedEmptyFiles = 0;
    final totalUnits = totalBytes + emptyFiles;
    final progressClock = Stopwatch()..start();
    var lastProgressTime = -250;
    var lastProgress = -1.0;
    void reportCopyProgress(double value) {
      if (value != 0 &&
          value != 1 &&
          progressClock.elapsedMilliseconds - lastProgressTime < 200 &&
          (value - lastProgress).abs() < .01) {
        return;
      }
      lastProgress = value;
      lastProgressTime = progressClock.elapsedMilliseconds;
      onProgress?.call(move ? value * 0.9 : value);
    }

    reportCopyProgress(0);

    Future<(String, bool)?> resolveFileDestination(String destination) async {
      final parent = p.posix.dirname(destination);
      final name = p.posix.basename(destination);
      final entries = await targetProvider.listDirectory(parent);
      final existing = entries.where((entry) => entry.name == name).firstOrNull;
      if (existing == null) return (destination, false);
      if (existing.kind != EntryKind.file) {
        throw StateError(
          'A directory or link already exists at the destination.',
        );
      }
      final policy = _appSettings['overwrite'] as String? ?? 'ask';
      if (policy == 'replace') {
        return (destination, true);
      }
      if (policy == 'keep-both') {
        final extension = p.posix.extension(name);
        final stem = extension.isEmpty
            ? name
            : name.substring(0, name.length - extension.length);
        var suffix = 1;
        var candidate = destination;
        while (entries.any(
          (entry) => entry.name == p.posix.basename(candidate),
        )) {
          candidate = p.posix.join(parent, '$stem ($suffix)$extension');
          suffix++;
        }
        return (candidate, false);
      }
      if (!mounted) return null;
      final replace = await showDialog<bool>(
        context: _uiContext,
        builder: (dialogContext) => AlertDialog(
          title: const Text('File already exists'),
          content: Text('Replace “$name” in ${targetProvider.label}?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Replace'),
            ),
          ],
        ),
      );
      if (replace != true) return null;
      return (destination, true);
    }

    Future<void> copyItem(RemoteEntry item, String destination) async {
      cancellation?.throwIfCancelled();
      if (item.isDirectory) {
        final parent = p.posix.dirname(destination);
        final name = p.posix.basename(destination);
        final existing = await targetProvider.listDirectory(parent);
        final conflict = existing
            .where((entry) => entry.name == name)
            .firstOrNull;
        if (conflict != null && !conflict.isDirectory) {
          throw StateError('A file already exists at the folder destination.');
        }
        final createdHere = conflict == null;
        if (createdHere) await targetProvider.createDirectory(destination);
        // Some providers return opaque document IDs for directory paths.
        final created = (await targetProvider.listDirectory(parent))
            .where((entry) => entry.name == name && entry.isDirectory)
            .firstOrNull;
        if (created == null) {
          throw StateError('The destination folder could not be located.');
        }
        destination = created.path;
        try {
          for (final child in await sourceProvider.listDirectory(item.path)) {
            cancellation?.throwIfCancelled();
            await copyItem(child, p.posix.join(destination, child.name));
          }
        } catch (_) {
          if (createdHere) {
            try {
              await targetProvider.deleteResilient(
                destination,
                recursive: true,
              );
            } catch (_) {
              // Preserve the original transfer error if cleanup also fails.
            }
          }
          rethrow;
        }
      } else {
        final resolved = await resolveFileDestination(destination);
        if (resolved == null) throw StateError('Transfer cancelled.');
        destination = resolved.$1;
        var itemBytes = 0;
        Stream<List<int>> boundedRead() async* {
          try {
            final stream = sourceProvider.openRead(item.path);
            await for (final chunk in cancellation?.bind(stream) ?? stream) {
              for (var offset = 0; offset < chunk.length; offset += 65536) {
                cancellation?.throwIfCancelled();
                final end = (offset + 65536).clamp(0, chunk.length).toInt();
                yield Uint8List.sublistView(chunk is Uint8List ? chunk : Uint8List.fromList(chunk), offset, end);
              }
            }
          } catch (error) {
            if (cancellation?.isCancelled != true) {
              sourceProvider.reportOperationFailure(error);
            }
            rethrow;
          }
        }

        try {
          await writeFileSafely(
            targetProvider,
            destination,
            boundedRead().transform(
              StreamTransformer<List<int>, List<int>>.fromHandlers(
                handleData: (chunk, sink) {
                  if (cancellation?.isCancelled == true) {
                    sink.addError(StateError('Transfer cancelled.'));
                    return;
                  }
                  itemBytes += chunk.length;
                  copiedBytes += chunk.length;
                  sink.add(chunk);
                  final complete = totalUnits == 0
                      ? 1.0
                      : (copiedBytes + copiedEmptyFiles) / totalUnits;
                  reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
                },
              ),
            ),
            replace: resolved.$2,
            beforeCommit: () => cancellation?.throwIfCancelled(),
          );
        } catch (error) {
          if (cancellation?.isCancelled != true) {
            targetProvider.reportOperationFailure(error);
          }
          rethrow;
        }
        if (move && sourceProvider.id != targetProvider.id) {
          final entries = await targetProvider.listDirectory(
            p.posix.dirname(destination),
          );
          final written = entries
              .where((entry) => entry.name == p.posix.basename(destination))
              .firstOrNull;
          if (written == null ||
              written.kind != EntryKind.file ||
              written.sizeBytes != itemBytes ||
              (item.sizeBytes > 0 && item.sizeBytes != itemBytes)) {
            throw FileSystemException(
              'Destination size could not be verified. Source was retained.',
              destination,
            );
          }
        }
        if (itemBytes == 0) {
          copiedEmptyFiles++;
          final complete = totalUnits == 0
              ? 1.0
              : (copiedBytes + copiedEmptyFiles) / totalUnits;
          reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
        }
        sourceProvider.reportOperationSuccess();
        targetProvider.reportOperationSuccess();
      }
    }

    await copyItem(selectedSourceEntry, targetPath);
    cancellation?.throwIfCancelled();
    if (move) {
      await _deleteWithProgress(
        sourceProvider,
        sourcePath,
        recursive: true,
        cancellation: cancellation,
        onProgress: (progress) => onProgress?.call(0.9 + progress * 0.1),
      );
    } else {
      onProgress?.call(1);
    }
  }
}
