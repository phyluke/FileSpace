part of '../main.dart';

extension _ArchiveOperations on _FileSpaceAppState {
  Future<String> _compressToProvider(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories,
    String destinationDirectory,
    String archiveName,
  ) => _runExclusiveLongOperation(() async {
    _activeLongOperationKind = 'compression';
    try {
      return await _compressToProviderActive(
        provider,
        paths,
        names,
        directories,
        destinationDirectory,
        archiveName,
      );
    } finally {
      _activeLongOperationKind = null;
    }
  });

  Future<String> _compressToProviderActive(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories,
    String destinationDirectory,
    String archiveName,
  ) async {
    if (paths.isEmpty ||
        paths.length != names.length ||
        paths.length != directories.length) {
      throw ArgumentError(
        'Choose at least one valid file or folder to compress.',
      );
    }
    if (!archiveName.toLowerCase().endsWith('.zip')) {
      archiveName = '$archiveName.zip';
    }
    final archive = await _createZip(
      provider,
      paths,
      names,
      directories,
      operationLabel: 'Compressing ${names.first}',
      serializeOperation: false,
    );
    try {
      final existing = (await provider.listDirectory(
        destinationDirectory,
      )).map((entry) => entry.name.toLowerCase()).toSet();
      final originalName = archiveName;
      var suffix = 2;
      while (existing.contains(archiveName.toLowerCase())) {
        archiveName =
            '${p.basenameWithoutExtension(originalName)} ($suffix).zip';
        suffix++;
      }
      final destination = p.posix.join(destinationDirectory, archiveName);
      await provider.writeStream(destination, archive.openRead());
      return destination;
    } finally {
      await archive.parent.delete(recursive: true);
    }
  }

  Future<String> _extractZip(
    StorageProvider provider,
    String zipPath,
    String parentPath,
    String archiveName,
  ) => _runExclusiveLongOperation(() async {
    String? output;
    await _runWithProgress('Extracting $archiveName', (_) async {
      output = await _extractZipActive(
        provider,
        zipPath,
        parentPath,
        archiveName,
      );
    });
    return output!;
  });

  Future<String> _extractZipActive(
    StorageProvider provider,
    String zipPath,
    String parentPath,
    String archiveName,
  ) async {
    if (p.extension(archiveName).toLowerCase() != '.zip') {
      throw ArgumentError('Only ZIP archives can be extracted.');
    }
    final archiveStem = p
        .basenameWithoutExtension(archiveName)
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .trim();
    if (archiveStem.isEmpty || archiveStem == '.' || archiveStem == '..') {
      throw ArgumentError('The ZIP archive has an invalid name.');
    }

    final existing = (await provider.listDirectory(
      parentPath,
    )).map((entry) => entry.name.toLowerCase()).toSet();
    var outputName = archiveStem;
    var suffix = 2;
    while (existing.contains(outputName.toLowerCase())) {
      outputName = '$archiveStem ($suffix)';
      suffix++;
    }
    final outputPath = p.posix.join(parentPath, outputName);

    if (provider is LocalStorageProvider && !provider.useRoot) {
      final outputDirectory = Directory(outputPath);
      await outputDirectory.create(recursive: true);
      try {
        await compute(_extractLocalZipOnWorker, [zipPath, outputPath]);
        return outputPath;
      } catch (_) {
        try {
          await outputDirectory.delete(recursive: true);
        } catch (_) {
          // Preserve the extraction error if partial output cannot be removed.
        }
        rethrow;
      }
    }

    final tempDirectory = await getTemporaryDirectory();
    final workDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-extract-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    final cachedZip = File(p.join(workDirectory.path, 'source.zip'));
    try {
      final sink = cachedZip.openWrite();
      try {
        await sink.addStream(provider.openRead(zipPath));
        await sink.flush();
      } finally {
        await sink.close();
      }

      final extractedDirectory = Directory(
        p.join(workDirectory.path, 'contents'),
      );
      await extractedDirectory.create(recursive: true);
      await extractFileToDisk(cachedZip.path, extractedDirectory.path);

      await provider.createDirectory(outputPath);
      Future<void> copyDirectory(Directory source, String targetPath) async {
        final entities = await source.list(followLinks: false).toList();
        for (final entity in entities) {
          final name = p.basename(entity.path);
          if (name.isEmpty || name == '.' || name == '..') continue;
          final childPath = p.posix.join(targetPath, name);
          if (entity is Directory) {
            await provider.createDirectory(childPath);
            await copyDirectory(entity, childPath);
          } else if (entity is File) {
            await provider.writeStream(childPath, entity.openRead());
          }
        }
      }

      await copyDirectory(extractedDirectory, outputPath);
      return outputPath;
    } catch (_) {
      try {
        await provider.deleteResilient(outputPath, recursive: true);
      } catch (_) {
        // Preserve the extraction error; a provider may reject deleting partial output.
      }
      rethrow;
    } finally {
      if (await workDirectory.exists()) {
        await workDirectory.delete(recursive: true);
      }
    }
  }

  Future<File> _createZip(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories, {
    _TransferCancellation? cancellation,
    void Function(double progress)? onProgress,
    String? operationLabel,
    bool serializeOperation = true,
  }) async {
    Future<File> create() async {
      final activeCancellation = cancellation ?? _TransferCancellation();
      _activeTransferCancellation = activeCancellation;
      await _startForegroundOperationService(
        operation: operationLabel ?? 'Creating ZIP',
        fileName: names.isEmpty ? 'Archive' : names.first,
        itemCount: 1,
      );
      _updateForegroundTransferService(
        fileName: names.isEmpty ? 'Archive' : names.first,
        progress: 0,
        itemIndex: 1,
        itemCount: 1,
        force: true,
      );
      try {
        File? archive;
        await _runWithProgress(operationLabel ?? 'Creating ZIP', (
          report,
        ) async {
          archive = await _createZipActive(
            provider,
            paths,
            names,
            directories,
            cancellation: activeCancellation,
            onProgress: (progress) {
              report(progress);
              onProgress?.call(progress);
              _updateForegroundTransferService(
                fileName: names.isEmpty ? 'Archive' : names.first,
                progress: progress,
                itemIndex: 1,
                itemCount: 1,
              );
            },
          );
        }, onCancel: activeCancellation.cancel);
        return archive!;
      } finally {
        await _stopForegroundTransferService();
        if (identical(_activeTransferCancellation, activeCancellation)) {
          _activeTransferCancellation = null;
        }
      }
    }

    return serializeOperation ? _runExclusiveLongOperation(create) : create();
  }

  Future<File> _createZipActive(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories, {
    required _TransferCancellation cancellation,
    void Function(double progress)? onProgress,
  }) async {
    final tempDirectory = await getTemporaryDirectory();
    final workDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-archive-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    final outputDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-archive-output-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    try {
      var totalBytes = 0;
      var emptyFiles = 0;
      for (var index = 0; index < paths.length; index++) {
        cancellation.throwIfCancelled();
        final measured = await _measureZipEntry(
          provider,
          paths[index],
          directories[index],
          cancellation,
        );
        totalBytes += measured.$1;
        emptyFiles += measured.$2;
      }
      var stagedBytes = 0;
      var stagedEmptyFiles = 0;
      final totalUnits = totalBytes + emptyFiles;
      onProgress?.call(0);
      for (var index = 0; index < paths.length; index++) {
        cancellation.throwIfCancelled();
        final itemName = p.basename(names[index].replaceAll('\\', '/'));
        if (itemName.isEmpty || itemName == '.' || itemName == '..') {
          throw StateError('The selected item has an invalid file name.');
        }
        await _stageProviderEntry(
          provider,
          paths[index],
          p.join(workDirectory.path, itemName),
          directories[index],
          cancellation: cancellation,
          onChunk: (length) {
            stagedBytes += length;
            if (totalUnits > 0) {
              onProgress?.call(
                ((stagedBytes + stagedEmptyFiles) / totalUnits * 0.82)
                    .clamp(0.0, 0.82)
                    .toDouble(),
              );
            }
          },
          onEmptyFile: () => stagedEmptyFiles++,
        );
      }
      onProgress?.call(0.84);
      cancellation.throwIfCancelled();
      final zipFile = File(
        p.join(outputDirectory.path, 'FileSpace-Archive.zip'),
      );
      await _encodeZipCancellable(workDirectory, zipFile, cancellation);
      cancellation.throwIfCancelled();
      onProgress?.call(1);
      await workDirectory.delete(recursive: true);
      return zipFile;
    } catch (_) {
      if (await workDirectory.exists()) {
        await workDirectory.delete(recursive: true);
      }
      if (await outputDirectory.exists()) {
        await outputDirectory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<void> _encodeZipCancellable(
    Directory sourceDirectory,
    File outputFile,
    _TransferCancellation? cancellation,
  ) async {
    final resultPort = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    final isolate = await Isolate.spawn<List<Object?>>(
      _encodeZipDirectoryWorker,
      [resultPort.sendPort, sourceDirectory.path, outputFile.path],
      onExit: exitPort.sendPort,
      onError: errorPort.sendPort,
    );
    var finished = false;
    final result = Completer<void>();
    final resultSubscription = resultPort.listen((message) {
      if (finished || result.isCompleted) return;
      if (message is Map && message['error'] != null) {
        result.completeError(StateError(message['error'].toString()));
      } else {
        result.complete();
      }
    });
    final errorSubscription = errorPort.listen((message) {
      if (finished || result.isCompleted) return;
      result.completeError(
        StateError(
          message is List && message.isNotEmpty
              ? message.first.toString()
              : 'ZIP creation failed.',
        ),
      );
    });
    unawaited(
      cancellation?.whenCancelled.then((_) {
            if (finished || result.isCompleted) return;
            isolate.kill(priority: Isolate.immediate);
            result.completeError(StateError('Transfer cancelled.'));
          }) ??
          Future<void>.value(),
    );
    try {
      await result.future;
    } finally {
      finished = true;
      isolate.kill(priority: Isolate.immediate);
      try {
        await exitPort.first.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        // A killed worker can take a moment to release its ZIP file handle.
      }
      await resultSubscription.cancel();
      await errorSubscription.cancel();
      resultPort.close();
      exitPort.close();
      errorPort.close();
    }
  }

  Future<(int, int)> _measureZipEntry(
    StorageProvider provider,
    String path,
    bool isDirectory,
    _TransferCancellation? cancellation,
  ) async {
    cancellation?.throwIfCancelled();
    if (!isDirectory) {
      final entries = await provider.listDirectory(p.posix.dirname(path));
      final entry = entries
          .where(
            (item) => item.path == path || item.name == p.posix.basename(path),
          )
          .firstOrNull;
      final size = entry?.sizeBytes ?? 0;
      return (size, size == 0 ? 1 : 0);
    }
    var bytes = 0;
    var zeroLengthFiles = 0;
    for (final child in await provider.listDirectory(path)) {
      cancellation?.throwIfCancelled();
      final measured = await _measureZipEntry(
        provider,
        child.path,
        child.isDirectory,
        cancellation,
      );
      bytes += measured.$1;
      zeroLengthFiles += measured.$2;
    }
    return (bytes, zeroLengthFiles);
  }

  Future<void> _stageProviderEntry(
    StorageProvider provider,
    String sourcePath,
    String destinationPath,
    bool isDirectory, {
    _TransferCancellation? cancellation,
    void Function(int length)? onChunk,
    void Function()? onEmptyFile,
  }) async {
    cancellation?.throwIfCancelled();
    if (isDirectory) {
      final destination = Directory(destinationPath);
      await destination.create(recursive: true);
      final entries = await provider.listDirectory(sourcePath);
      for (final entry in entries) {
        cancellation?.throwIfCancelled();
        if (entry.name == '.' || entry.name == '..') continue;
        await _stageProviderEntry(
          provider,
          entry.path,
          p.join(destination.path, entry.name),
          entry.isDirectory,
          cancellation: cancellation,
          onChunk: onChunk,
          onEmptyFile: onEmptyFile,
        );
      }
      return;
    }

    final destination = File(destinationPath);
    await destination.parent.create(recursive: true);
    final sink = destination.openWrite();
    var fileBytes = 0;
    try {
      await sink.addStream(
        (cancellation?.bind(provider.openRead(sourcePath)) ??
                provider.openRead(sourcePath))
            .map((chunk) {
              cancellation?.throwIfCancelled();
              fileBytes += chunk.length;
              onChunk?.call(chunk.length);
              return chunk;
            }),
      );
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (fileBytes == 0) onEmptyFile?.call();
  }
}
