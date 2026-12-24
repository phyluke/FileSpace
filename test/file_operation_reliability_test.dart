import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:filespace/models/remote_entry.dart';
import 'package:filespace/protocols/root_directory_listing.dart';
import 'package:filespace/protocols/storage_provider.dart';
import 'package:filespace/services/safe_file_write.dart';

class _MemoryStorage extends StorageProvider {
  @override
  String get id => 'memory';
  @override
  String get label => 'Memory';
  final files = <String, List<int>>{
    '/file': [1, 2, 3],
  };
  bool failWrite = false;
  bool failCommit = false;
  bool failRestore = false;

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async => [
    for (final entry in files.entries)
      if (p.posix.dirname(entry.key) == path)
        RemoteEntry(
          name: p.posix.basename(entry.key),
          path: entry.key,
          kind: EntryKind.file,
          sizeBytes: entry.value.length,
        ),
  ];

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) async {
    files[path] = [];
    await for (final chunk in data) {
      files[path]!.addAll(chunk);
      if (failWrite) throw StateError('Write failed');
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    if (failCommit && oldPath.contains('.filespace-stage')) {
      throw StateError('Commit failed');
    }
    if (failRestore && oldPath.contains('.filespace-backup')) {
      throw StateError('Restore failed');
    }
    final data = files.remove(oldPath);
    if (data == null) throw StateError('Missing source');
    files[newPath] = data;
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    files.remove(path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Stream<List<int>> replacement() => Stream.value([4, 5]);

  test('Replacement commits after staging', () async {
    final storage = _MemoryStorage();
    await writeFileSafely(storage, '/file', replacement(), replace: true);
    expect(storage.files, {
      '/file': [4, 5],
    });
  });

  test('Failed write preserves the original', () async {
    final storage = _MemoryStorage()..failWrite = true;
    await expectLater(
      writeFileSafely(storage, '/file', replacement(), replace: true),
      throwsStateError,
    );
    expect(storage.files, {
      '/file': [1, 2, 3],
    });
  });

  test('Failed commit restores the original', () async {
    final storage = _MemoryStorage()..failCommit = true;
    await expectLater(
      writeFileSafely(storage, '/file', replacement(), replace: true),
      throwsStateError,
    );
    expect(storage.files, {
      '/file': [1, 2, 3],
    });
  });

  test('Failed restore retains the backup', () async {
    final storage = _MemoryStorage()
      ..failCommit = true
      ..failRestore = true;
    await expectLater(
      writeFileSafely(storage, '/file', replacement(), replace: true),
      throwsStateError,
    );
    expect(storage.files.values.single, [1, 2, 3]);
    expect(storage.files.keys.single, contains('.filespace-backup'));
  });

  test('Cancellation before commit preserves the original', () async {
    final storage = _MemoryStorage();
    await expectLater(
      writeFileSafely(
        storage,
        '/file',
        replacement(),
        replace: true,
        beforeCommit: () => throw StateError('Cancelled'),
      ),
      throwsStateError,
    );
    expect(storage.files, {
      '/file': [1, 2, 3],
    });
  });

  test('Rejects transfers into or over the source tree', () {
    final storage = _MemoryStorage();
    expect(
      () => validateTransferPaths(storage, '/a', storage, '/a/b'),
      throwsStateError,
    );
    expect(
      () => validateTransferPaths(storage, '/a/b', storage, '/a'),
      throwsStateError,
    );
    expect(
      () => validateTransferPaths(storage, '/a', storage, '/ab'),
      returnsNormally,
    );
  });

  test('Root listing preserves spaces and excludes timezone', () {
    const output = '''
total 4
drwxr-xr-x 2 0 0 4096 2026-12-01 12:34:56.000000000 +0000 .
-rw-r--r-- 1 0 0 42 2026-12-01 12:34:56.000000000 +0000 my file.txt
lrwxrwxrwx 1 0 0 4 2026-12-01 12:34:56.000000000 +0000 link -> target
''';
    final entries = parseRootDirectoryListing(output, '/root');
    expect(entries.map((entry) => entry.name), ['my file.txt', 'link']);
    expect(entries.first.path, '/root/my file.txt');
    expect(entries.first.sizeBytes, 42);
    expect(entries.last.kind, EntryKind.symlink);
  });
}
