import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/remote_entry.dart';
import 'storage_provider.dart';

class AndroidSafStorageProvider extends StorageProvider {
  static const MethodChannel _channel = MethodChannel(
    'filespace/cloud_documents',
  );

  @override
  final String id;

  @override
  final String label;

  final String treeUri;
  final String rootDocumentId;

  AndroidSafStorageProvider({
    required this.id,
    required this.label,
    required this.treeUri,
    required this.rootDocumentId,
  });

  static Future<Map<String, String>?> pickFolder() async {
    final selected = await _channel.invokeMapMethod<String, dynamic>(
      'pickCloudFolder',
    );
    if (selected == null) return null;
    return selected.map((key, value) => MapEntry(key, value.toString()));
  }

  Future<void> releasePersistablePermission() async {
    await _channel.invokeMethod<void>('releaseCloudFolder', {
      'treeUri': treeUri,
    });
  }

  String _documentId(String path) {
    final normalized = path
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty) return rootDocumentId;
    final encodedId = normalized.split('/').last;
    try {
      return utf8.decode(base64Url.decode(base64Url.normalize(encodedId)));
    } on FormatException {
      throw ArgumentError('Invalid cloud document path.');
    }
  }

  String _encodedDocumentId(String id) =>
      base64Url.encode(utf8.encode(id)).replaceAll('=', '');

  Future<Map<String, dynamic>> _call(
    String method, [
    Map<String, Object?> arguments = const {},
  ]) async {
    final result = await _channel.invokeMapMethod<String, dynamic>(method, {
      'treeUri': treeUri,
      ...arguments,
    });
    return result ?? <String, dynamic>{};
  }

  @override
  Future<void> connect() async {
    await _call('listCloudDocuments', {'documentId': rootDocumentId});
  }

  @override
  Future<void> disconnect() async {}

  @override
  Future<StorageSpace> getFreeSpace() async {
    final result = await _call('getCloudSpace', {
      'rootDocumentId': rootDocumentId,
    });
    return StorageSpace(
      totalBytes: (result['totalBytes'] as num?)?.toInt() ?? 0,
      freeBytes: (result['freeBytes'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    final documentId = _documentId(path);
    final result = await _call('listCloudDocuments', {
      'documentId': documentId,
    });
    final entries = result['entries'] as List<dynamic>? ?? const [];
    final parentPath = path == '/' ? '/' : path.replaceAll(RegExp(r'/+$'), '');
    return entries.map((value) {
      final entry = Map<String, dynamic>.from(value as Map);
      final documentId = entry['documentId'] as String;
      final encodedId = _encodedDocumentId(documentId);
      final entryPath = p.posix.join(parentPath, encodedId);
      final modifiedMillis = (entry['modifiedMillis'] as num?)?.toInt();
      return RemoteEntry(
        name: entry['name'] as String? ?? encodedId,
        path: entryPath,
        kind: entry['isDirectory'] == true
            ? EntryKind.directory
            : EntryKind.file,
        sizeBytes: (entry['sizeBytes'] as num?)?.toInt() ?? 0,
        modified: modifiedMillis != null && modifiedMillis > 0
            ? DateTime.fromMillisecondsSinceEpoch(modifiedMillis)
            : null,
        permissions: null,
      );
    }).toList();
  }

  @override
  Future<void> createDirectory(String path) async {
    final parentPath = p.posix.dirname(path);
    final name = p.posix.basename(path);
    await _call('createCloudDirectory', {
      'parentDocumentId': _documentId(parentPath),
      'name': name,
    });
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    await _call('deleteCloudDocument', {
      'documentId': _documentId(path),
      'recursive': recursive,
    });
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await _call('renameCloudDocument', {
      'documentId': _documentId(oldPath),
      'name': p.posix.basename(newPath),
    });
  }

  @override
  bool get supportsPathMove => false;

  @override
  Stream<List<int>> openRead(String path) async* {
    final result = await _call('copyCloudDocumentToCache', {
      'documentId': _documentId(path),
      'name': p.posix.basename(path),
    });
    final cachedFile = File(result['path'] as String);
    try {
      yield* cachedFile.openRead();
    } finally {
      await _removeTemporaryFile(cachedFile);
    }
  }

  Future<void> _removeTemporaryFile(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Android may already have reclaimed the cached file.
    }
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) async {
    final tempDirectory = await getTemporaryDirectory();
    final tempFile = File(
      p.join(
        tempDirectory.path,
        'filespace-cloud-write-${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    try {
      final sink = tempFile.openWrite();
      try {
        await sink.addStream(data);
      } finally {
        await sink.close();
      }
      await _call('writeCloudDocument', {
        'parentDocumentId': _documentId(p.posix.dirname(path)),
        'name': p.posix.basename(path),
        'sourcePath': tempFile.path,
      });
    } finally {
      await _removeTemporaryFile(tempFile);
    }
  }
}
