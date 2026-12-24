import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Removes FileSpace-owned temporary staging left by an interrupted process.
/// This runs once before player initialization; persistent app data is outside
/// the system temporary directory and is never touched here.
Future<void> cleanupStaleMediaFiles() async {
  final temp = await getTemporaryDirectory();
  await for (final entity in temp.list(followLinks: false)) {
    final name = p.basename(entity.path);
    if (!name.startsWith('filespace-')) continue;
    try {
      if (entity is Directory) {
        await entity.delete(recursive: true);
      } else if (entity is File) {
        await entity.delete();
      } else if (await FileSystemEntity.type(entity.path, followLinks: false) ==
          FileSystemEntityType.link) {
        await Link(entity.path).delete();
      }
    } on FileSystemException {
      // A previous interrupted session may already have removed the entry.
    }
  }
}
