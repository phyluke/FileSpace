part of '../main.dart';

extension _DeleteOperations on _FileSpaceAppState {
  Future<void> _deleteWithProgress(
    StorageProvider provider,
    String path, {
    required bool recursive,
    _TransferCancellation? cancellation,
    void Function(double progress)? onProgress,
  }) async {
    final parent = p.posix.dirname(path);
    final name = p.posix.basename(path);
    RemoteEntry? root;
    List<RemoteEntry> siblings;
    try {
      siblings = await provider.listDirectory(parent);
    } catch (_) {
      await provider.deleteResilient(path, recursive: recursive);
      onProgress?.call(1);
      return;
    }
    for (final entry in siblings) {
      if (entry.name == name) {
        root = entry;
        break;
      }
    }
    if (root == null || !root.isDirectory || !recursive) {
      await provider.deleteResilient(path, recursive: recursive);
      onProgress?.call(1);
      return;
    }
    final paths = <String>[];
    Future<void> collect(RemoteEntry entry) async {
      cancellation?.throwIfCancelled();
      if (entry.isDirectory) {
        for (final child in await provider.listDirectory(entry.path)) {
          cancellation?.throwIfCancelled();
          await collect(child);
        }
      }
      paths.add(entry.path);
    }

    await collect(root);
    final count = paths.length;
    for (var index = 0; index < count; index++) {
      cancellation?.throwIfCancelled();
      await provider.deleteResilient(paths[index], recursive: false);
      onProgress?.call((index + 1) / count);
    }
  }
}
