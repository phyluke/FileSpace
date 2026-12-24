part of '../main.dart';

Future<void> _renameStorageEntry(
  StorageProvider provider,
  String oldPath,
  String newPath,
) => provider.rename(oldPath, newPath);
