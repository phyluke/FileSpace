import '../models/remote_entry.dart';

class StorageSpace {
  final int totalBytes;
  final int freeBytes;

  const StorageSpace({required this.totalBytes, required this.freeBytes});

  int get usedBytes => totalBytes - freeBytes;

  double get freeFraction =>
      totalBytes > 0 ? (freeBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
}

abstract class StorageProvider {
  String get id;
  String get label;

  Future<void> connect();
  Future<void> disconnect();
  Future<StorageSpace> getFreeSpace();
  Future<List<RemoteEntry>> listDirectory(String path);
  Future<void> createDirectory(String path);
  Future<void> delete(String path, {bool recursive = true});
  Future<void> rename(String oldPath, String newPath);
  Stream<List<int>> openRead(String path);
  Future<void> writeStream(String path, Stream<List<int>> data, {int? length});
}
