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
        if (sourceProvider is! LocalStorageProvider &&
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

    final unknownTotal = selectedSourceEntry.isDirectory &&
        sourceProvider is! LocalStorageProvider;
    // final transferStopwatch = Stopwatch()..start();
    debugPrint('[PERF] Transfer: measure starting, selectedSourceEntry.isDirectory=${selectedSourceEntry.isDirectory}, unknownTotal=$unknownTotal');
    if (selectedSourceEntry.isDirectory) {
      if (!unknownTotal) await measure(selectedSourceEntry, 0);
    } else {
      totalBytes = selectedSourceEntry.sizeBytes;
      if (selectedSourceEntry.sizeBytes == 0) emptyFiles++;
    }
    debugPrint('[PERF] Transfer: measure done in ${measureClock.elapsedMilliseconds}ms, totalBytes=$totalBytes, emptyFiles=$emptyFiles, measuredDirs=$measuredDirs');
    debugPrint('[PERF] Transfer: about to start copyItem for first entry');
    var copiedBytes = 0;
    var completedFiles = 0;
    final totalUnits = totalBytes;
    final progressClock = Stopwatch()..start();
    var lastProgressTime = -250;
    var lastProgress = -1.0;
    void reportCopyProgress(double value) {
      // Keep progress monotonic: never report a value below the last one.
      final floor = lastProgress < 0 ? 0.0 : lastProgress;
      final safe = value.clamp(floor, 1.0).toDouble();
      if (safe != 0 &&
          safe != 1 &&
          progressClock.elapsedMilliseconds - lastProgressTime < 200 &&
          (safe - lastProgress).abs() < .01) {
        return;
      }
      lastProgress = safe;
      lastProgressTime = progressClock.elapsedMilliseconds;
      onProgress?.call(move ? safe * 0.9 : safe);
    }
    // Material Files transfer engine: interval-based streaming with DEFAULT_BUFFER_SIZE (8192)
    // This replaces the artificial 4ms delay that caused UI freezing. Progress is throttled
    // by intervalMillis to maintain UI responsiveness while reporting transfer status.
    const int transferBufferSize = 8192;

    reportCopyProgress(0);

    Future<(String, bool, List<RemoteEntry>)?> resolveFileDestination(String destination) async {
      final parent = p.posix.dirname(destination);
      final name = p.posix.basename(destination);
      final entries = await targetProvider.listDirectory(parent);
      final existing = entries.where((entry) => entry.name == name).firstOrNull;
      if (existing == null) return (destination, false, entries);
      if (existing.kind != EntryKind.file) {
        throw StateError(
          'A directory or link already exists at the destination.',
        );
      }
      final policy = _appSettings['overwrite'] as String? ?? 'ask';
      if (policy == 'replace') {
        return (destination, true, entries);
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
        return (candidate, false, entries);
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
      return (destination, true, entries);
    }

    Future<void> copyItem(RemoteEntry item, String destination) async {
      cancellation?.throwIfCancelled();
      await Future<void>.delayed(Duration.zero);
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
        final created = conflict ?? (await targetProvider.listDirectory(parent))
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
          final stream = sourceProvider.openRead(item.path);
          var sawData = false;
          var firstByteClock = Stopwatch()..start();
          try {
            await for (final chunk in cancellation?.bind(stream) ?? stream) {
              if (!sawData && chunk.isNotEmpty) {
                sawData = true;
                assert(() {
                  debugPrint('[PERF] copy: first source bytes after '
                      '${firstByteClock.elapsedMilliseconds}ms; chunk=${chunk.length}');
                  return true;
                }());
              }
              // Material Files streaming pattern: interval-based progress reporting
              // replaces artificial 4ms delay that caused UI freezing.
              // Stream chunks in _bufferSize intervals, yielding control between chunks
              // to allow UI to remain responsive.
              final end = transferBufferSize.clamp(0, chunk.length).toInt();
              final firstChunk = sawData ? chunk.sublist(0, end) : chunk;
              sawData = true;
              // Count bytes exactly once, here in the source read path.
              itemBytes += firstChunk.length;
              copiedBytes += firstChunk.length;
              yield firstChunk;
              // Report progress at interval boundaries (throttled to prevent UI blocking)
              if (progressClock.elapsedMilliseconds - lastProgressTime >= 100) {
                final complete = unknownTotal
                    ? (totalUnits == 0 ? 1.0 : copiedBytes / totalUnits)
                    : totalUnits == 0
                        ? 1.0
                        : copiedBytes / (totalUnits > 0 ? totalUnits : 1);
                lastProgressTime = progressClock.elapsedMilliseconds;
                reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
              }
              // Continue streaming remaining chunk portion if larger than buffer
              var remainingOffset = end;
              while (remainingOffset < chunk.length) {
                final nextEnd = (remainingOffset + transferBufferSize).clamp(0, chunk.length).toInt();
                final nextChunk = chunk.sublist(remainingOffset, nextEnd);
                remainingOffset = nextEnd;
                // Simulate streaming interval - report progress each buffer interval
                // Count bytes exactly once, here in the source read path.
                itemBytes += nextChunk.length;
                copiedBytes += nextChunk.length;
                yield nextChunk;
                if (progressClock.elapsedMilliseconds - lastProgressTime >= 100) {
                  final complete = unknownTotal
                      ? (totalUnits == 0 ? 1.0 : copiedBytes / totalUnits)
                      : totalUnits == 0
                          ? 1.0
                          : copiedBytes / (totalUnits > 0 ? totalUnits : 1);
                  lastProgressTime = progressClock.elapsedMilliseconds;
                  reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
                }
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
                  // Do NOT re-count bytes here: boundedRead() already counted
                  // them once. Counting again double-counts every byte.
                  sink.add(chunk);
                  final complete = unknownTotal
                      ? (totalUnits == 0 ? 1.0 : (copiedBytes + completedFiles) / totalUnits)
                      : totalUnits == 0
                          ? 1.0
                          : (copiedBytes + completedFiles) / (totalUnits > 0 ? totalUnits : 1);
                  reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
                },
              ),
            ),
            replace: resolved.$2,
            initialEntries: resolved.$3,
            length: item.sizeBytes > 0 ? item.sizeBytes : null,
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
          completedFiles++;
          // Empty files contribute 0 bytes; report based on completed file count
          // relative to total byte count when known, else keep current progress.
          final complete = unknownTotal
              ? (totalUnits == 0 ? 1.0 : copiedBytes / totalUnits)
              : totalUnits == 0
                  ? 1.0
                  : copiedBytes / (totalUnits > 0 ? totalUnits : 1);
          reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
        }
        sourceProvider.reportOperationSuccess();
        targetProvider.reportOperationSuccess();
      }
    }

    await copyItem(selectedSourceEntry, targetPath);
    cancellation?.throwIfCancelled();
    reportCopyProgress(1);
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
