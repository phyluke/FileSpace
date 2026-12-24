import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:filespace/models/remote_entry.dart';
import 'package:filespace/protocols/storage_provider.dart';
import 'package:filespace/services/file_space_cache.dart';
import 'package:filespace/services/storage_breakdown.dart';
import 'package:path/path.dart' as p;

class _TreeStorage extends StorageProvider {
  @override
  String get id => 'tree';
  @override
  String get label => 'Tree';
  @override
  Future<void> connect() async {}
  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    if (path == '/blocked') throw StateError('Unavailable');
    if (path == '/') {
      return const [
        RemoteEntry(
          name: 'photo.JPG',
          path: '/photo.JPG',
          kind: EntryKind.file,
          sizeBytes: 10,
        ),
        RemoteEntry(name: 'folder', path: '/folder', kind: EntryKind.directory),
        RemoteEntry(
          name: 'blocked',
          path: '/blocked',
          kind: EntryKind.directory,
        ),
      ];
    }
    return const [
      RemoteEntry(
        name: 'backup.zip',
        path: '/folder/backup.zip',
        kind: EntryKind.file,
        sizeBytes: 20,
      ),
      RemoteEntry(
        name: 'notes.txt',
        path: '/folder/notes.txt',
        kind: EntryKind.file,
        sizeBytes: 30,
      ),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'Breakdown counts matching files and marks inaccessible folders partial',
    () async {
      final result = await calculateStorageBreakdown(_TreeStorage(), '/');
      expect(result.mediaBytes, 10);
      expect(result.archiveBytes, 20);
      expect(result.complete, false);
    },
  );

  test('Cache cleanup only removes old FileSpace staging files', () async {
    final directory = await Directory.systemTemp.createTemp('filespace-test-');
    try {
      final old = File(p.join(directory.path, 'filespace-preview-123.jpg'));
      final recent = File(p.join(directory.path, 'filespace-open-456.pdf'));
      final unrelated = File(p.join(directory.path, 'personal.zip'));
      for (final file in [old, recent, unrelated]) {
        await file.writeAsString('abc');
      }
      final yesterday = DateTime.now().subtract(const Duration(days: 2));
      await old.setLastModified(yesterday);
      await unrelated.setLastModified(yesterday);
      final cache = FileSpaceCache(directory);
      expect(await cache.size(), 6);
      final result = await cache.clearStale();
      expect(result.removedItems, 1);
      expect(result.freedBytes, 3);
      expect(result.recentItems, 1);
      expect(result.failedItems, 0);
      expect(await old.exists(), false);
      expect(await recent.exists(), true);
      expect(await unrelated.exists(), true);
    } finally {
      await directory.delete(recursive: true);
    }
  });
}
