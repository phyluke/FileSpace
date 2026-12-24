import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';

class StorageBreakdown {
  const StorageBreakdown({
    this.mediaBytes = 0,
    this.archiveBytes = 0,
    this.complete = true,
  });

  final int mediaBytes;
  final int archiveBytes;
  final bool complete;
}

const _mediaExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.bmp',
  '.heic',
  '.heif',
  '.tif',
  '.tiff',
  '.dng',
  '.raw',
  '.cr2',
  '.nef',
  '.arw',
  '.iso',
  '.img',
  '.mp4',
  '.m4v',
  '.mov',
  '.mkv',
  '.webm',
  '.avi',
  '.3gp',
  '.ts',
  '.mpeg',
  '.mpg',
  '.mp3',
  '.m4a',
  '.aac',
  '.wav',
  '.ogg',
  '.oga',
  '.flac',
  '.opus',
  '.aiff',
  '.wma',
};
const _archiveExtensions = {
  '.zip',
  '.rar',
  '.7z',
  '.tar',
  '.gz',
  '.bz2',
  '.xz',
  '.tgz',
  '.zst',
  '.cab',
  '.bak',
  '.backup',
  '.bkp',
};

/// Reads directory metadata only. Inaccessible folders make the result partial.
Future<StorageBreakdown> calculateStorageBreakdown(
  StorageProvider provider,
  String root, {
  bool Function()? cancelled,
}) async {
  await provider.connect();
  final pending = <String>[root];
  final visited = <String>{};
  var media = 0;
  var archives = 0;
  var complete = true;
  while (pending.isNotEmpty) {
    if (cancelled?.call() == true) {
      complete = false;
      break;
    }
    final directory = pending.removeLast();
    if (!visited.add(p.posix.normalize(directory))) continue;
    if (visited.length > 10000) {
      complete = false;
      break;
    }
    try {
      final entries = await provider.listDirectory(directory);
      for (final entry in entries) {
        if (entry.isDirectory) {
          pending.add(entry.path);
        } else if (entry.kind == EntryKind.file) {
          final extension = p.extension(entry.name).toLowerCase();
          if (_mediaExtensions.contains(extension)) media += entry.sizeBytes;
          if (_archiveExtensions.contains(extension)) {
            archives += entry.sizeBytes;
          }
        }
      }
    } catch (_) {
      complete = false;
    }
  }
  return StorageBreakdown(
    mediaBytes: media,
    archiveBytes: archives,
    complete: complete,
  );
}
