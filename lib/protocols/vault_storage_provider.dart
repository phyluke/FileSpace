import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:disk_space_plus/disk_space_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/remote_entry.dart';
import 'storage_provider.dart';

/// Password-gated storage in the app-private directory. Vault file contents and
/// the index are stored unencrypted; a PIN or password gates access in FileSpace.
class VaultStorageProvider extends StorageProvider {
  VaultStorageProvider({Directory? root}) : _rootOverride = root;

  final Directory? _rootOverride;
  final _kdf = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 310000, bits: 256);
  final _secureStorage = const FlutterSecureStorage();
  Directory? _root;
  bool _unlocked = false;
  Map<String, Map<String, dynamic>> _entries = {};

  @override
  String get id => 'local-vault';

  @override
  String get label => 'Vault Storage';

  Future<Directory> get _directory async => _root ??= _rootOverride ??
      Directory(p.join((await getApplicationSupportDirectory()).path, 'filespace-vault'));

  Future<bool> get isConfigured async => File(p.join((await _directory).path, 'vault.json')).exists();
  bool get isUnlocked => _unlocked;
  Future<String> get credentialType async {
    final directory = await _directory;
    final file = File(p.join(directory.path, 'vault.json'));
    if (!await file.exists()) return 'password';
    final config = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    return config['credentialType'] == 'pin' ? 'pin' : 'password';
  }

  static const _verifierKey = 'filespace.vault.passwordVerifier';
  static const _attemptStateKey = 'filespace.vault.unlockAttempts';

  Future<int> getUsedBytes() async {
    final directory = await _directory;
    if (!await directory.exists()) return 0;
    var used = 0;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File) used += await entity.length();
    }
    return used;
  }

  Future<void> deleteAllContents() async {
    await _requireUnlocked();
    final directory = await _directory;
    final configFile = File(p.join(directory.path, 'vault.json'));
    if (!await configFile.exists()) throw StateError('Vault configuration is missing.');
    await for (final entity in directory.list(followLinks: false)) {
      if (entity.path == configFile.path) continue;
      if (entity is File) await entity.delete();
      if (entity is Directory) await entity.delete(recursive: true);
    }
    _entries.clear();
    await File(p.join(directory.path, 'index.json')).writeAsString('{}', flush: true);
  }

  @override
  Future<void> connect() async {
    if (!isUnlocked) throw StateError('Vault is locked. Enter its PIN or password to unlock it.');
  }

  Future<void> create(String credential, {required String credentialType}) async {
    _validateCredential(credential, credentialType);
    final directory = await _directory;
    await directory.create(recursive: true);
    final salt = _randomBytes(16);
    final verifier = await _derivePasswordVerifier(credential, salt);
    await _secureStorage.write(key: _verifierKey, value: base64Encode(verifier));
    _entries = {};
    await File(p.join(directory.path, 'index.json')).writeAsString('{}', flush: true);
    await File(p.join(directory.path, 'vault.json')).writeAsString(
      jsonEncode({'format': 3, 'credentialType': credentialType, 'salt': base64Encode(salt)}),
      flush: true,
    );
    _unlocked = true;
    await _clearAttemptState();
  }

  Future<void> unlock(String credential, {String? credentialType}) async {
    final remaining = await lockoutRemaining;
    if (remaining != null) {
      throw StateError('Too many failed attempts. Try again in ${_formatDuration(remaining)}.');
    }
    final directory = await _directory;
    final configFile = File(p.join(directory.path, 'vault.json'));
    if (!await configFile.exists()) throw StateError('Set up a vault PIN or password first.');
    final config = jsonDecode(await configFile.readAsString()) as Map<String, dynamic>;
    final salt = base64Decode(config['salt'] as String);
    final storedType = config['credentialType'] == 'pin' ? 'pin' : 'password';
    final suppliedType = credentialType ?? storedType;
    _validateCredential(credential, suppliedType);
    if (suppliedType != storedType) {
      final wait = await _recordFailedAttempt();
      throw StateError(_failedAttemptMessage(storedType, wait));
    }
    if (config['format'] == 2 || config['format'] == 3) {
      final storedVerifier = config['format'] == 2
          ? config['verifier'] as String?
          : await _secureStorage.read(key: _verifierKey);
      if (storedVerifier == null) {
        throw StateError('Vault credential data is missing from secure storage.');
      }
      final expected = base64Decode(storedVerifier);
      final actual = await _derivePasswordVerifier(credential, salt);
      if (!_constantTimeEquals(expected, actual)) {
        final wait = await _recordFailedAttempt();
        throw StateError(_failedAttemptMessage(storedType, wait));
      }
      try {
        final decoded = jsonDecode(
          await File(p.join(directory.path, 'index.json')).readAsString(),
        ) as Map<String, dynamic>;
        _entries = decoded.map(
          (path, entry) => MapEntry(path, Map<String, dynamic>.from(entry as Map)),
        );
      } catch (_) {
        throw StateError('Vault index is damaged.');
      }
      if (config['format'] == 2) {
        await _secureStorage.write(key: _verifierKey, value: storedVerifier);
        await configFile.writeAsString(
          jsonEncode({'format': 3, 'credentialType': storedType, 'salt': base64Encode(salt)}),
          flush: true,
        );
      }
      _unlocked = true;
      await _clearAttemptState();
      return;
    }

    // Migrate vaults created by earlier FileSpace versions, which encrypted
    // their index and contents, without discarding the user's existing files.
    try {
      final key = await _kdf.deriveKeyFromPassword(password: credential, nonce: salt);
      final encryptedIndex = await File(p.join(directory.path, 'index.bin')).readAsBytes();
      final plainIndex = await _decryptLegacy(encryptedIndex, key);
      final decoded = jsonDecode(utf8.decode(plainIndex)) as Map<String, dynamic>;
      final legacyEntries = decoded.map(
        (path, entry) => MapEntry(path, Map<String, dynamic>.from(entry as Map)),
      );
      final migratedEntries = <String, Map<String, dynamic>>{};
      final oldDataIds = <(String, int)>[];
      final staged = <(String, String)>[];
      for (final entry in legacyEntries.entries) {
        final metadata = Map<String, dynamic>.from(entry.value);
        final oldDataId = metadata['data'] as String?;
        if (oldDataId != null) {
          final chunks = (metadata['chunks'] as num?)?.toInt() ?? 1;
          final newDataId = base64UrlEncode(_randomBytes(18)).replaceAll('=', '');
          for (var i = 0; i < chunks; i++) {
            final encrypted = await File(p.join(directory.path, '${oldDataId}_$i.bin')).readAsBytes();
            final bytes = await _decryptLegacy(encrypted, key);
            final tempPath = p.join(directory.path, '${newDataId}_$i.migrating');
            await File(tempPath).writeAsBytes(bytes, flush: true);
            staged.add((tempPath, p.join(directory.path, '${newDataId}_$i.bin')));
          }
          metadata['data'] = newDataId;
          oldDataIds.add((oldDataId, chunks));
        }
        migratedEntries[entry.key] = metadata;
      }
      for (final item in staged) {
        await File(item.$1).rename(item.$2);
      }
      await File(p.join(directory.path, 'index.json')).writeAsString(
        jsonEncode(migratedEntries),
        flush: true,
      );
      final verifier = await _derivePasswordVerifier(credential, salt);
      await _secureStorage.write(key: _verifierKey, value: base64Encode(verifier));
      await configFile.writeAsString(
        jsonEncode({'format': 3, 'credentialType': 'password', 'salt': base64Encode(salt)}),
        flush: true,
      );
      _entries = migratedEntries;
      _unlocked = true;
      await _clearAttemptState();
      for (final old in oldDataIds) {
        try {
          await _deleteChunks(directory, old.$1, old.$2);
        } catch (_) {
          // The new unencrypted index is committed; legacy leftovers are safe
          // to clean up on a later maintenance pass.
        }
      }
      final legacyIndex = File(p.join(directory.path, 'index.bin'));
      try {
        if (await legacyIndex.exists()) await legacyIndex.delete();
      } catch (_) {}
    } catch (error) {
      final wait = await _recordFailedAttempt();
      throw StateError(_failedAttemptMessage('password', wait));
    }
  }

  Future<void> changeCredential({
    required String currentCredential,
    required String newCredential,
    required String newCredentialType,
  }) async {
    final oldType = await credentialType;
    await unlock(currentCredential, credentialType: oldType);
    _validateCredential(newCredential, newCredentialType);
    final directory = await _directory;
    final configFile = File(p.join(directory.path, 'vault.json'));
    final salt = _randomBytes(16);
    final verifier = await _derivePasswordVerifier(newCredential, salt);
    await _secureStorage.write(key: _verifierKey, value: base64Encode(verifier));
    await configFile.writeAsString(
      jsonEncode({'format': 3, 'credentialType': newCredentialType, 'salt': base64Encode(salt)}),
      flush: true,
    );
    await _clearAttemptState();
  }

  Future<Duration?> get lockoutRemaining async {
    final raw = await _secureStorage.read(key: _attemptStateKey);
    if (raw == null) return null;
    try {
      final state = jsonDecode(raw) as Map<String, dynamic>;
      final until = (state['until'] as num?)?.toInt() ?? 0;
      final milliseconds = until - DateTime.now().millisecondsSinceEpoch;
      return milliseconds > 0 ? Duration(milliseconds: milliseconds) : null;
    } catch (_) {
      return null;
    }
  }

  Future<Duration?> _recordFailedAttempt() async {
    final raw = await _secureStorage.read(key: _attemptStateKey);
    var failures = 0;
    if (raw != null) {
      try {
        failures = ((jsonDecode(raw) as Map<String, dynamic>)['failures'] as num?)?.toInt() ?? 0;
      } catch (_) {}
    }
    failures++;
    final seconds = switch (failures) {
      < 5 => 0,
      5 => 30,
      6 => 60,
      7 => 300,
      _ => 900,
    };
    final until = seconds == 0
        ? 0
        : DateTime.now().add(Duration(seconds: seconds)).millisecondsSinceEpoch;
    await _secureStorage.write(
      key: _attemptStateKey,
      value: jsonEncode({'failures': failures, 'until': until}),
    );
    return seconds == 0 ? null : Duration(seconds: seconds);
  }

  Future<void> _clearAttemptState() async {
    try {
      await _secureStorage.delete(key: _attemptStateKey);
    } catch (_) {
      // Authentication is still valid if cleanup of retry metadata fails.
    }
  }

  String _failedAttemptMessage(String type, Duration? wait) {
    final message = 'Incorrect ${_credentialLabel(type)}.';
    if (wait != null) return '$message Try again in ${_formatDuration(wait)}.';
    return message;
  }

  String _formatDuration(Duration duration) => duration.inSeconds >= 60
      ? '${duration.inMinutes} minute${duration.inMinutes == 1 ? '' : 's'}'
      : '${duration.inSeconds} seconds';

  String _credentialLabel(String type) => type == 'pin' ? 'PIN' : 'password';

  void _validateCredential(String credential, String type) {
    final valid = type == 'pin'
        ? RegExp(r'^\d{6,12}$').hasMatch(credential)
        : type == 'password' && credential.length >= 8;
    if (!valid) {
      throw ArgumentError(type == 'pin'
          ? 'Use a PIN with 6 to 12 digits.'
          : 'Use a password with at least 8 characters.');
    }
  }

  void lock() {
    _unlocked = false;
    _entries = {};
  }

  List<int> _randomBytes(int count) => List<int>.generate(count, (_) => Random.secure().nextInt(256));

  Future<List<int>> _derivePasswordVerifier(String password, List<int> salt) async {
    final key = await _kdf.deriveKeyFromPassword(password: password, nonce: salt);
    return key.extractBytes();
  }

  bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a[i] ^ b[i];
    }
    return difference == 0;
  }

  Future<List<int>> _decryptLegacy(List<int> encoded, SecretKey key) async {
    final cipher = AesGcm.with256bits();
    final box = jsonDecode(utf8.decode(encoded)) as Map<String, dynamic>;
    final secretBox = SecretBox(
      base64Decode(box['cipher'] as String),
      nonce: base64Decode(box['nonce'] as String),
      mac: Mac(base64Decode(box['mac'] as String)),
    );
    return cipher.decrypt(secretBox, secretKey: key);
  }

  Future<void> _saveIndex() async {
    if (!_unlocked) throw StateError('Vault is locked.');
    final directory = await _directory;
    await File(p.join(directory.path, 'index.json')).writeAsString(
      jsonEncode(_entries),
      flush: true,
    );
  }

  String _normalize(String path) {
    final normalized = p.posix.normalize('/${path.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '')}');
    if (normalized == '/..' || normalized.startsWith('/../')) throw ArgumentError('Invalid vault path.');
    return normalized;
  }

  Future<void> _requireUnlocked() async {
    if (!_unlocked) throw StateError('Vault is locked. Unlock it from Settings first.');
  }

  @override
  Future<StorageSpace> getFreeSpace() async {
    final diskSpace = DiskSpacePlus();
    final freeMb = await diskSpace.getFreeDiskSpace ?? 0.0;
    final totalMb = await diskSpace.getTotalDiskSpace ?? 0.0;
    final totalBytes = (totalMb * 1048576).round();
    return StorageSpace(
      totalBytes: totalBytes,
      freeBytes: (freeMb * 1048576).round().clamp(0, totalBytes),
    );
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
      yield await File(p.join(directory.path, '${dataId}_$index.bin')).readAsBytes();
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
      await File(p.join(directory.path, '${dataId}_$chunkCount.bin')).writeAsBytes(plain, flush: true);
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

  @override
  Future<void> refreshConnection() async {
    // A vault has no socket to refresh; disconnecting would lock it and prevent
    // the one safe retry from running.
    await connect();
  }
}
