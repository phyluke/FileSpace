import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:disk_space_plus/disk_space_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/remote_entry.dart';
import 'storage_provider.dart';

/// Password-derived AES-256-GCM encrypted storage in the app-private directory.
/// The encrypted index also keeps names and directory structure private.
class VaultStorageProvider implements StorageProvider {
  VaultStorageProvider({Directory? root}) : _rootOverride = root;

  final Directory? _rootOverride;
  final _cipher = AesGcm.with256bits();
  final _kdf = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 310000, bits: 256);
  Directory? _root;
  SecretKey? _key;
  Map<String, Map<String, dynamic>> _entries = {};

  @override
  String get id => 'local-vault';

  @override
  String get label => 'Secret Storage Vault';

  Future<Directory> get _directory async => _root ??= _rootOverride ??
      Directory(p.join((await getApplicationSupportDirectory()).path, 'filespace-vault'));

  Future<bool> get isConfigured async => File(p.join((await _directory).path, 'vault.json')).exists();
  bool get isUnlocked => _key != null;

  Future<int> getUsedBytes() async {
    final directory = await _directory;
    if (!await directory.exists()) return 0;
    var used = 0;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File) used += await entity.length();
    }
    return used;
  }

  @override
  Future<void> connect() async {
    if (!isUnlocked) throw StateError('Vault is locked. Enter its password to unlock it.');
  }

  Future<void> create(String password) async {
    if (password.length < 8) throw ArgumentError('Use a vault password with at least 8 characters.');
    final directory = await _directory;
    await directory.create(recursive: true);
    final salt = _randomBytes(16);
    _key = await _kdf.deriveKeyFromPassword(password: password, nonce: salt);
    _entries = {};
    await File(p.join(directory.path, 'vault.json')).writeAsString(jsonEncode({'salt': base64Encode(salt)}));
    await _saveIndex();
  }

  Future<void> unlock(String password) async {
    final directory = await _directory;
    final configFile = File(p.join(directory.path, 'vault.json'));
    if (!await configFile.exists()) throw StateError('Set a vault password first.');
    final config = jsonDecode(await configFile.readAsString()) as Map<String, dynamic>;
    final salt = base64Decode(config['salt'] as String);
    final key = await _kdf.deriveKeyFromPassword(password: password, nonce: salt);
    try {
      final encryptedIndex = await File(p.join(directory.path, 'index.bin')).readAsBytes();
      final plain = await _decrypt(encryptedIndex, key);
      final decoded = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
      _entries = decoded.map((path, entry) => MapEntry(path, Map<String, dynamic>.from(entry as Map)));
      _key = key;
    } catch (_) {
      throw StateError('Incorrect vault password or the vault data is damaged.');
    }
  }

  void lock() {
    _key = null;
    _entries = {};
  }

  List<int> _randomBytes(int count) => List<int>.generate(count, (_) => Random.secure().nextInt(256));

  Future<List<int>> _encrypt(List<int> plain, SecretKey key) async {
    final box = await _cipher.encrypt(plain, secretKey: key);
    return utf8.encode(jsonEncode({
      'nonce': base64Encode(box.nonce),
      'cipher': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    }));
  }

  Future<List<int>> _decrypt(List<int> encoded, SecretKey key) async {
    final box = jsonDecode(utf8.decode(encoded)) as Map<String, dynamic>;
    final secretBox = SecretBox(
      base64Decode(box['cipher'] as String),
      nonce: base64Decode(box['nonce'] as String),
      mac: Mac(base64Decode(box['mac'] as String)),
    );
    return _cipher.decrypt(secretBox, secretKey: key);
  }

  Future<void> _saveIndex() async {
    final key = _key;
    if (key == null) throw StateError('Vault is locked.');
    final directory = await _directory;
    final encrypted = await _encrypt(utf8.encode(jsonEncode(_entries)), key);
    await File(p.join(directory.path, 'index.bin')).writeAsBytes(encrypted, flush: true);
  }

  String _normalize(String path) {
    final normalized = p.posix.normalize('/${path.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '')}');
    if (normalized == '/..' || normalized.startsWith('/../')) throw ArgumentError('Invalid vault path.');
    return normalized;
  }

  Future<void> _requireUnlocked() async {
    if (_key == null) throw StateError('Vault is locked. Unlock it from Settings first.');
  }

  @override
  Future<StorageSpace> getFreeSpace() async {
    final diskSpace = DiskSpacePlus();
    final freeMb = await diskSpace.getFreeDiskSpace ?? 0.0;
    final totalMb = await diskSpace.getTotalDiskSpace ?? 0.0;
    return StorageSpace(totalBytes: (totalMb * 1048576).round(), freeBytes: (freeMb * 1048576).round());
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    await _requireUnlocked();
    final parent = _normalize(path);
    final result = <RemoteEntry>[];
    for (final item in _entries.entries) {
      if (p.posix.dirname(item.key) != parent) continue;
      final data = item.value;
      result.add(RemoteEntry(
        name: p.posix.basename(item.key), path: item.key,
        kind: data['directory'] == true ? EntryKind.directory : EntryKind.file,
        sizeBytes: (data['size'] as num?)?.toInt() ?? 0,
        modified: DateTime.tryParse(data['modified'] as String? ?? ''),
      ));
    }
    result.sort((a,b) => a.isDirectory != b.isDirectory ? (a.isDirectory ? -1 : 1) : a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return result;
  }

  @override
  Future<void> createDirectory(String path) async {
    await _requireUnlocked();
    final normalized = _normalize(path);
    _entries[normalized] = {'directory': true, 'modified': DateTime.now().toIso8601String(), 'size': 0};
    await _saveIndex();
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    await _requireUnlocked();
    final normalized = _normalize(path);
    final targets = _entries.keys.where((key) => key == normalized || (recursive && key.startsWith('$normalized/'))).toList();
    final directory = await _directory;
    for (final key in targets) {
      final dataId = _entries[key]?['data'] as String?;
      if (dataId != null) await _deleteChunks(directory, dataId, (_entries[key]?['chunks'] as num?)?.toInt() ?? 1);
      _entries.remove(key);
    }
    await _saveIndex();
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await _requireUnlocked();
    final oldName = _normalize(oldPath), newName = _normalize(newPath);
    final moving = _entries.keys.where((key) => key == oldName || key.startsWith('$oldName/')).toList();
    if (moving.isEmpty) throw FileSystemException('Vault item not found.', oldName);
    for (final key in moving) {
      final mapped = '$newName${key.substring(oldName.length)}';
      if (_entries.containsKey(mapped)) throw FileSystemException('A vault item already exists.', mapped);
    }
    final updates = <String, Map<String, dynamic>>{};
    for (final key in moving) { updates['$newName${key.substring(oldName.length)}'] = _entries.remove(key)!; }
    _entries.addAll(updates);
    await _saveIndex();
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    await _requireUnlocked();
    final normalized = _normalize(path);
    final item = _entries[normalized];
    if (item == null || item['directory'] == true) throw FileSystemException('Vault file not found.', normalized);
    final directory = await _directory;
    final dataId = item['data'] as String;
    final chunks = (item['chunks'] as num?)?.toInt() ?? 1;
    for (var index = 0; index < chunks; index++) {
      final encrypted = await File(p.join(directory.path, '${dataId}_$index.bin')).readAsBytes();
      yield await _decrypt(encrypted, _key!);
    }
  }

  @override
  Future<void> writeStream(String path, Stream<List<int>> data, {int? length}) async {
    await _requireUnlocked();
    final normalized = _normalize(path);
    final dataId = base64UrlEncode(_randomBytes(18)).replaceAll('=', '');
    final directory = await _directory;
    const chunkSize = 1024 * 1024;
    var buffer = BytesBuilder(copy: false);
    var chunkCount = 0;
    var totalBytes = 0;
    Future<void> flushChunk() async {
      final plain = buffer.takeBytes();
      final encrypted = await _encrypt(plain, _key!);
      await File(p.join(directory.path, '${dataId}_$chunkCount.bin')).writeAsBytes(encrypted, flush: true);
      chunkCount++;
      buffer = BytesBuilder(copy: false);
    }
    try {
      await for (final incoming in data) {
        var offset = 0;
        totalBytes += incoming.length;
        while (offset < incoming.length) {
          final remaining = chunkSize - buffer.length;
          final count = remaining < incoming.length - offset ? remaining : incoming.length - offset;
          buffer.add(incoming.sublist(offset, offset + count));
          offset += count;
          if (buffer.length == chunkSize) await flushChunk();
        }
      }
      if (buffer.length > 0 || chunkCount == 0) await flushChunk();
    } catch (_) {
      await _deleteChunks(directory, dataId, chunkCount + (buffer.length > 0 ? 1 : 0));
      rethrow;
    }
    final oldData = _entries[normalized]?['data'] as String?;
    final oldChunkCount = (_entries[normalized]?['chunks'] as num?)?.toInt() ?? 1;
    _entries[normalized] = {'directory': false, 'data': dataId, 'chunks': chunkCount, 'size': totalBytes, 'modified': DateTime.now().toIso8601String()};
    await _saveIndex();
    if (oldData != null) await _deleteChunks(directory, oldData, oldChunkCount);
  }

  Future<void> _deleteChunks(Directory directory, String dataId, int count) async {
    for (var index = 0; index < count; index++) {
      final file = File(p.join(directory.path, '${dataId}_$index.bin'));
      if (await file.exists()) await file.delete();
    }
  }

  @override
  Future<void> disconnect() async => lock();
}
