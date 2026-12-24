part of '../main.dart';

extension _ShareOperations on _FileSpaceAppState {
  Future<Map<String, dynamic>> _shareFiles(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories, {
    List<int?>? knownSizes,
  }) async {
    if (paths.isEmpty ||
        paths.length != names.length ||
        paths.length != directories.length) {
      throw ArgumentError('Choose at least one valid file or folder to share.');
    }
    if (!directories.any((value) => value)) {
      if (provider is LocalStorageProvider && !provider.useRoot) {
        if (Platform.isAndroid) {
          await _shareContentChannel.invokeMethod<bool>('shareLocal', {
            'paths': paths,
            'names': names,
            'mimeTypes': names.map(_mimeTypeForPath).toList(),
            'title': paths.length == 1
                ? 'Share ${names.single}'
                : 'Share files',
          });
        } else {
          await SharePlus.instance.share(
            ShareParams(
              files: List.generate(
                paths.length,
                (index) => XFile(
                  paths[index],
                  mimeType: _mimeTypeForPath(names[index]),
                ),
              ),
              title: paths.length == 1
                  ? 'Share ${names.single}'
                  : 'Share files',
            ),
          );
        }
        return {'status': 'shared'};
      }

      if (Platform.isAndroid &&
          (provider.supportsRangeRead || provider.supportsProgressiveRead)) {
        final sizes = <int>[];
        for (var index = 0; index < paths.length; index++) {
          var size = index < (knownSizes?.length ?? 0)
              ? knownSizes![index]
              : null;
          if (size == null) {
            try {
              final parentEntries = await provider.listDirectory(
                p.posix.dirname(paths[index]),
              );
              size = parentEntries
                  .where(
                    (entry) => entry.name == p.posix.basename(paths[index]),
                  )
                  .map((entry) => entry.sizeBytes)
                  .firstOrNull;
            } catch (_) {
              size = null;
            }
          }
          if (size == null || size < 0) break;
          sizes.add(size);
        }
        if (sizes.length == paths.length) {
          return _shareRemoteFiles(provider, paths, names, sizes);
        }
      }
    }

    Directory? shareDirectory;
    File? temporaryArchive;
    _TransferCancellation? cancellation;
    var shareStarted = false;
    var shareAccepted = false;
    try {
      if (directories.any((value) => value)) {
        final shareCancellation = _TransferCancellation();
        cancellation = shareCancellation;
        temporaryArchive = await _createZip(
          provider,
          paths,
          names,
          directories,
          cancellation: shareCancellation,
          operationLabel: 'Preparing ZIP to share',
        );
        shareCancellation.throwIfCancelled();
        final shareResult = await SharePlus.instance.share(
          ShareParams(
            files: [XFile(temporaryArchive.path, mimeType: 'application/zip')],
            title: paths.length == 1
                ? 'Share ${p.basename(names.single)}'
                : 'Share files',
          ),
        );
        shareStarted = true;
        shareAccepted = shareResult.status != ShareResultStatus.dismissed;
        return {'status': shareResult.status.name};
      }

      final tempDirectory = await getTemporaryDirectory();
      shareDirectory = await Directory(
        p.join(
          tempDirectory.path,
          'filespace-share-${DateTime.now().microsecondsSinceEpoch}',
        ),
      ).create(recursive: true);
      final shareCancellation = _TransferCancellation();
      cancellation = shareCancellation;
      _activeTransferCancellation = shareCancellation;
      final totalBytes =
          knownSizes?.fold<int>(0, (total, size) => total + (size ?? 0)) ?? 0;
      var stagedBytes = 0;
      final stagedFiles = <File>[];
      await _runWithProgress('Preparing files to share', (report) async {
        for (var index = 0; index < paths.length; index++) {
          shareCancellation.throwIfCancelled();
          final safeName = p
              .basename(names[index])
              .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
          if (safeName.isEmpty || safeName == '.' || safeName == '..') {
            throw StateError('The selected item has an invalid file name.');
          }
          final itemDirectory = await Directory(
            p.join(shareDirectory!.path, 'item-$index'),
          ).create(recursive: true);
          final stagedFile = File(p.join(itemDirectory.path, safeName));
          final sink = stagedFile.openWrite();
          try {
            await sink.addStream(
              shareCancellation.bind(provider.openRead(paths[index])).map((
                chunk,
              ) {
                stagedBytes += chunk.length;
                if (totalBytes > 0) {
                  report((stagedBytes / totalBytes).clamp(0.0, 0.98));
                }
                return chunk;
              }),
            );
            await sink.flush();
          } finally {
            await sink.close();
          }
          stagedFiles.add(stagedFile);
          if (totalBytes <= 0) report((index + 1) / paths.length);
        }
      }, onCancel: shareCancellation.cancel);
      shareCancellation.throwIfCancelled();
      final shareResult = await SharePlus.instance.share(
        ShareParams(
          files: stagedFiles
              .map(
                (file) =>
                    XFile(file.path, mimeType: _mimeTypeForPath(file.path)),
              )
              .toList(),
          title: paths.length == 1 ? 'Share ${names.single}' : 'Share files',
        ),
      );
      shareStarted = true;
      shareAccepted = shareResult.status != ShareResultStatus.dismissed;
      if (shareResult.status == ShareResultStatus.dismissed) {
        await shareDirectory.delete(recursive: true);
        shareDirectory = null;
      }
      return {'status': shareResult.status.name};
    } on StateError {
      if (cancellation?.isCancelled == true) {
        return {'status': 'cancelled'};
      }
      rethrow;
    } finally {
      if (identical(_activeTransferCancellation, cancellation)) {
        _activeTransferCancellation = null;
      }
      if (temporaryArchive != null && await temporaryArchive.parent.exists()) {
        final archiveDirectory = temporaryArchive.parent;
        if (shareAccepted) {
          Timer(const Duration(minutes: 10), () async {
            if (await archiveDirectory.exists()) {
              await archiveDirectory.delete(recursive: true);
            }
          });
        } else {
          await archiveDirectory.delete(recursive: true);
        }
      }
      if (shareDirectory != null && await shareDirectory.exists()) {
        if (shareStarted) {
          final directoryToClean = shareDirectory;
          Timer(const Duration(minutes: 10), () async {
            if (await directoryToClean.exists()) {
              await directoryToClean.delete(recursive: true);
            }
          });
        } else {
          await shareDirectory.delete(recursive: true);
        }
      }
    }
  }

  Future<Map<String, dynamic>> _shareRemoteFiles(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<int> sizes,
  ) async {
    await provider.connect();
    final handles = <String, _RemoteShareHandle>{};
    try {
      final remoteFiles = <Map<String, Object>>[];
      for (var index = 0; index < paths.length; index++) {
        final tokenBytes = List<int>.generate(
          24,
          (_) => math.Random.secure().nextInt(256),
        );
        final token = base64Url.encode(tokenBytes).replaceAll('=', '');
        final proxy = await RemoteMediaProxy.start(
          provider: provider,
          path: paths[index],
          sizeBytes: sizes[index],
          fileName: names[index],
        );
        final handle = _RemoteShareHandle(proxy);
        handles[token] = handle;
        _remoteShareHandles[token] = handle;
        _scheduleRemoteShareExpiry(token, const Duration(minutes: 30));
        remoteFiles.add({
          'token': token,
          'streamUrl': proxy.uri.toString(),
          'displayName': names[index],
          'mimeType': _mimeTypeForPath(names[index]),
          'sizeBytes': sizes[index],
        });
      }
      await _shareContentChannel.invokeMethod<bool>('shareRemote', {
        'files': remoteFiles,
        'title': paths.length == 1 ? 'Share ${names.single}' : 'Share files',
      });
      return {'status': 'shared'};
    } catch (_) {
      for (final token in handles.keys.toList()) {
        await _closeRemoteShare(token);
      }
      rethrow;
    }
  }

  Future<void> _shareRemoteEntry(
    StorageProvider provider,
    RemoteEntry entry, {
    String? path,
  }) async {
    final sharedPath = path ?? entry.path;
    await _shareFiles(
      provider,
      [sharedPath],
      [entry.name],
      [entry.isDirectory],
      knownSizes: [entry.sizeBytes],
    );
  }
}
