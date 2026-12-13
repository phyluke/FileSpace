import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:disk_space_plus/disk_space_plus.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import 'storage_provider.dart';

class LocalStorageProvider implements StorageProvider {
  @override
  final String id;

  @override
  final String label;

  final String rootPath;
  final bool useRoot;

  LocalStorageProvider({
    required this.id,
    required this.label,
    required this.rootPath,
    this.useRoot = false,
  });

  @override
  Future<void> connect() async {
    if (useRoot) {
      final result = await Process.run('su', ['-c', 'id']);
      if (result.exitCode != 0) {
        throw StateError('Root shell (su) unavailable: ${result.stderr}');
      }
    }
  }

  @override
  Future<void> disconnect() async {}

  @override
  Future<StorageSpace> getFreeSpace() async {
    final diskSpace = DiskSpacePlus();
    final freeMb = await diskSpace.getFreeDiskSpace ?? 0.0;
    final totalMb = await diskSpace.getTotalDiskSpace ?? 0.0;

    return StorageSpace(
      totalBytes: (totalMb * 1024 * 1024).round(),
      freeBytes: (freeMb * 1024 * 1024).round(),
    );
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    final targetPath = path.isEmpty ? rootPath : path;

    if (!useRoot) {
      final dir = Directory(targetPath);
      final entities = await dir.list(followLinks: false).toList();
      final entries = <RemoteEntry>[];

      for (final entity in entities) {
        final entityType = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        final stat = entityType == FileSystemEntityType.link
            ? null
            : await entity.stat();
        final kind = switch (entityType) {
          FileSystemEntityType.directory => EntryKind.directory,
          FileSystemEntityType.link => EntryKind.symlink,
          _ => EntryKind.file,
        };

        entries.add(
          RemoteEntry(
            name: p.basename(entity.path),
            path: entity.path,
            kind: kind,
            sizeBytes: kind == EntryKind.file ? stat?.size ?? 0 : 0,
            modified: stat?.modified,
            permissions: stat?.modeString() ?? '',
          ),
        );
      }

      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) {
          return a.isDirectory ? -1 : 1;
        }
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return entries;
    }

    final escaped = targetPath.replaceAll("'", "'\\''");
    final result = await Process.run('su', [
      '-c',
      "ls -la --time-style=full-iso '$escaped'",
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Root ls failed on $targetPath: ${result.stderr}',
      );
    }

    final lines = const LineSplitter().convert(result.stdout as String);
    final entries = <RemoteEntry>[];

    for (final line in lines) {
      if (line.isEmpty || line.startsWith('total ')) continue;
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length < 8) continue;

      final perms = parts[0];
      final name = parts.sublist(7).join(' ');
      if (name == '.' || name == '..') continue;

      final kind = switch (perms[0]) {
        'd' => EntryKind.directory,
        'l' => EntryKind.symlink,
        _ => EntryKind.file,
      };
      final size = int.tryParse(parts[4]) ?? 0;

      entries.add(
        RemoteEntry(
          name: name,
          path: p.join(targetPath, name),
          kind: kind,
          sizeBytes: kind == EntryKind.file ? size : 0,
          permissions: perms,
        ),
      );
    }

    return entries;
  }

  @override
  Future<void> createDirectory(String path) async {
    if (!useRoot) {
      await Directory(path).create(recursive: true);
      return;
    }
    final escaped = path.replaceAll("'", "'\\''");
    final res = await Process.run('su', ['-c', "mkdir -p '$escaped'"]);
    if (res.exitCode != 0) {
      throw FileSystemException('Failed to create directory: ${res.stderr}');
    }
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    if (!useRoot) {
      final entityType = await FileSystemEntity.type(path, followLinks: false);
      if (entityType == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: recursive);
      } else if (entityType != FileSystemEntityType.notFound) {
        await File(path).delete();
      }
      return;
    }
    final escaped = path.replaceAll("'", "'\\''");
    final flag = recursive ? '-rf' : '-f';
    final res = await Process.run('su', ['-c', "rm $flag '$escaped'"]);
    if (res.exitCode != 0) {
      throw FileSystemException('Failed to delete $path: ${res.stderr}');
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    if (!useRoot) {
      final entityType = await FileSystemEntity.type(
        oldPath,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.directory) {
        await Directory(oldPath).rename(newPath);
      } else {
        await File(oldPath).rename(newPath);
      }
      return;
    }
    final oldEsc = oldPath.replaceAll("'", "'\\''");
    final newEsc = newPath.replaceAll("'", "'\\''");
    final res = await Process.run('su', ['-c', "mv '$oldEsc' '$newEsc'"]);
    if (res.exitCode != 0) {
      throw FileSystemException('Failed to rename $oldPath: ${res.stderr}');
    }
  }

  @override
  Stream<List<int>> openRead(String path) {
    if (!useRoot) {
      return File(path).openRead();
    }
    final controller = StreamController<List<int>>();
    final escaped = path.replaceAll("'", "'\\''");
    Process.start('su', ['-c', "cat '$escaped'"])
        .then((proc) {
          proc.stdout.listen(
            controller.add,
            onError: controller.addError,
            onDone: () async {
              final code = await proc.exitCode;
              if (code != 0) {
                final err = await proc.stderr.transform(utf8.decoder).join();
                controller.addError(
                  FileSystemException('su cat failed ($code): $err'),
                );
              }
              await controller.close();
            },
          );
        })
        .catchError((Object e, StackTrace st) {
          controller.addError(e, st);
          controller.close();
        });
    return controller.stream;
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) async {
    await Directory(p.dirname(path)).create(recursive: true);
    if (!useRoot) {
      final sink = File(path).openWrite();
      try {
        await sink.addStream(data);
        await sink.flush();
      } finally {
        await sink.close();
      }
      return;
    }
    final escaped = path.replaceAll("'", "'\\''");
    final proc = await Process.start('su', ['-c', "cat > '$escaped'"]);
    await proc.stdin.addStream(data);
    await proc.stdin.close();
    final code = await proc.exitCode;
    if (code != 0) {
      final err = await proc.stderr.transform(utf8.decoder).join();
      throw FileSystemException('su write failed ($code): $err');
    }
  }
}
