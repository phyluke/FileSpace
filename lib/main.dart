import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:cryptography/cryptography.dart' as crypto;
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:file_picker/file_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:pdfx/pdfx.dart';
import 'package:share_plus/share_plus.dart';

import 'models/remote_entry.dart';
import 'protocols/android_saf_storage_provider.dart';
import 'protocols/ftp_storage_provider.dart';
import 'protocols/local_storage_provider.dart';
import 'protocols/sftp_storage_provider.dart';
import 'protocols/smb_storage_provider.dart';
import 'protocols/storage_provider.dart';
import 'protocols/tls_certificate.dart';
import 'protocols/webdav_provider.dart';
import 'protocols/vault_storage_provider.dart';
import 'screens/home_screen.dart';
import 'screens/search_screen.dart';

const _appBackground = Color(0xFF12151C);
const _heroCyan = Color(0xFF00ACC1);
const _platformInfoChannel = MethodChannel('filespace/platform_info');

const _systemUiStyle = SystemUiOverlayStyle(
  statusBarColor: _heroCyan,
  statusBarIconBrightness: Brightness.light,
  systemNavigationBarColor: _appBackground,
  systemNavigationBarIconBrightness: Brightness.light,
);

const _launchSplashUiStyle = SystemUiOverlayStyle(
  statusBarColor: Color(0xFF0A1520),
  statusBarIconBrightness: Brightness.light,
  systemNavigationBarColor: Color(0xFF0A1520),
  systemNavigationBarIconBrightness: Brightness.light,
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  mk.MediaKit.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(_systemUiStyle);
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.phyluke.filespace.audio',
    androidNotificationChannelName: 'FileSpace audio playback',
    androidNotificationOngoing: true,
  );
  runApp(const FileSpaceApp());
}

class FileSpaceApp extends StatefulWidget {
  const FileSpaceApp({super.key});

  @override
  State<FileSpaceApp> createState() => _FileSpaceAppState();
}

class _FileSpaceAppState extends State<FileSpaceApp> {
  static const _sharedStorageRoot = '/storage/emulated/0';
  static const _savedEndpointsKey = 'filespace.native.remote-endpoints';
  static const _settingsKey = 'filespace.native.preferences';

  late final LocalStorageProvider _sharedStorage;
  late final LocalStorageProvider _rootStorage;
  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();
  final Map<String, StorageProvider> _remoteProviders = {};
  VaultStorageProvider? _vaultProvider;
  final Map<String, Map<String, dynamic>> _endpointConfigs = {};
  String? _previewPath;
  String? _previewTempPath;
  String? _previewSourcePath;
  int? _previewOriginalSize;
  DateTime? _previewOriginalModified;
  String? _previewTitle;
  String? _previewKind;
  String? _previewEndpointId;
  Map<String, dynamic> _mediaPreferences = const {'backgroundAudio': true, 'rememberPosition': true};
  bool _previewLoading = false;
  double? _previewTransferProgress;
  int _previewRequestId = 0;
  bool _showLaunchSplash = true;
  Map<String, dynamic> _appSettings = const {
    'theme': 'dark',
    'accent': 'cyan',
    'showHidden': false,
    'sortBy': 'name',
    'layout': 'list',
    'confirmDelete': true,
    'overwrite': 'ask',
    'backgroundAudio': true,
    'rememberPosition': true,
  };
  bool _vaultEnabled = false;
  bool _vaultConfigured = false;
  String? _operationLabel;
  double? _operationProgress;
  DateTime _lastProgressPaint = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _sharedStorage = LocalStorageProvider(
      id: 'local-internal',
      label: 'Local Storage',
      rootPath: _sharedStorageRoot,
    );
    _rootStorage = LocalStorageProvider(
      id: 'local-root',
      label: 'Root Directory',
      rootPath: '/',
      useRoot: true,
    );
    unawaited(_loadNativeState());
  }

  List<StorageProvider> get _availableProviders => [
    _sharedStorage,
    _rootStorage,
    ..._remoteProviders.values,
    if (_vaultProvider?.isUnlocked == true) _vaultProvider!,
  ];

  Future<void> _loadNativeState() async {
    try {
      final savedSettings = await _secureStorage.read(key: _settingsKey);
      if (savedSettings != null) {
        _appSettings = {
          ..._appSettings,
          ...Map<String, dynamic>.from(jsonDecode(savedSettings) as Map),
        };
        _mediaPreferences = {
          'backgroundAudio': _appSettings['backgroundAudio'] != false,
          'rememberPosition': _appSettings['rememberPosition'] != false,
        };
      }
      _vaultEnabled = await _secureStorage.read(key: 'filespace.vault.enabled') == 'true';
      final vault = _vaultProvider ??= VaultStorageProvider();
      _vaultConfigured = await vault.isConfigured;
      final saved = await _secureStorage.read(key: _savedEndpointsKey);
      if (saved != null) {
        final endpoints = (jsonDecode(saved) as List).whereType<Map>();
        for (final item in endpoints) {
          final config = Map<String, dynamic>.from(item);
          final id = config['id']?.toString();
          if (id == null || id.isEmpty) continue;
          _endpointConfigs[id] = config;
          final rawSecrets = await _secureStorage.read(
            key: 'filespace.remote.$id',
          );
          if (rawSecrets == null) continue;
          final secrets = jsonDecode(rawSecrets) as Map<String, dynamic>;
          if (config['protocol'] == 'SFTP' &&
              config['knownHostFingerprint'] == null) {
            config['knownHostFingerprint'] = await _secureStorage.read(
              key: 'filespace.sftp-hostkey.$id',
            );
          }
          _remoteProviders[id] = _makeRemoteProvider(config, {
            'password': secrets['password'] as String? ?? '',
            'privateKey': secrets['privateKey'] as String? ?? '',
            'tlsCertificatePem': secrets['tlsCertificatePem'] as String? ?? '',
          });
        }
      }
    } catch (_) {
      // Keep local browsing available if saved endpoint data is unreadable.
    }
    if (!mounted) return;
    _onInitialPageReady();
  }

  Future<void> _saveEndpointConfigs() async {
    final configs = _endpointConfigs.values
        .where((config) => config['protocol'] != 'VAULT')
        .toList();
    await _secureStorage.write(
      key: _savedEndpointsKey,
      value: jsonEncode(configs),
    );
  }

  Future<void> _saveNativeSettings(Map<String, dynamic> settings) async {
    _appSettings = Map<String, dynamic>.from(settings);
    _mediaPreferences = {
      'backgroundAudio': _appSettings['backgroundAudio'] != false,
      'rememberPosition': _appSettings['rememberPosition'] != false,
    };
    await _secureStorage.write(key: _settingsKey, value: jsonEncode(_appSettings));
    if (mounted) setState(() {});
  }

  Future<void> _setVaultEnabled(bool enabled) async {
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (enabled && (!await vault.isConfigured || !vault.isUnlocked)) {
      await _handleVaultPasswordAction();
      if (!vault.isUnlocked) return;
    }
    if (!enabled && _previewEndpointId == 'local-vault') {
      await _closeImagePreview();
    }
    await _secureStorage.write(key: 'filespace.vault.enabled', value: enabled ? 'true' : 'false');
    if (!enabled) vault.lock();
    _vaultEnabled = enabled;
    _vaultConfigured = await vault.isConfigured;
    if (mounted) setState(() {});
  }

  Future<void> _handleVaultPasswordAction() async {
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (vault.isUnlocked) {
      if (_previewEndpointId == 'local-vault') await _closeImagePreview();
      vault.lock();
      if (mounted) setState(() {});
      return;
    }
    final creating = !await vault.isConfigured;
    final password = TextEditingController();
    final confirmation = TextEditingController();
    final values = await showDialog<(String, String)?>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(creating ? 'Set vault password' : 'Unlock Secret Storage Vault'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: password, autofocus: true, obscureText: true, decoration: const InputDecoration(labelText: 'Password')),
          if (creating) TextField(controller: confirmation, obscureText: true, decoration: const InputDecoration(labelText: 'Confirm password')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, (password.text, confirmation.text)), child: Text(creating ? 'Create vault' : 'Unlock')),
        ],
      ),
    );
    password.dispose();
    confirmation.dispose();
    if (values == null) return;
    try {
      if (creating) {
        if (values.$1.length < 8) throw StateError('Use at least 8 characters for the vault password.');
        if (values.$1 != values.$2) throw StateError('The passwords do not match.');
        await vault.create(values.$1);
        await _secureStorage.write(key: 'filespace.vault.enabled', value: 'true');
        _vaultEnabled = true;
      } else {
        await vault.unlock(values.$1);
      }
      _vaultConfigured = await vault.isConfigured;
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  Future<void> _showAppPermissions() async {
    final storage = await Permission.manageExternalStorage.status;
    final network = await Permission.accessLocalNetwork.status;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('FileSpace permissions'),
        content: Text('File access: ${storage.isGranted ? 'Granted' : 'Not granted'}\nLocal network: ${network.isGranted ? 'Granted' : 'System managed'}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Close')),
          TextButton(onPressed: () { Navigator.pop(dialogContext); openAppSettings(); }, child: const Text('Open settings')),
        ],
      ),
    );
  }

  Future<Map<String, dynamic>> _searchFiles(
    String query,
    String category,
    void Function(Map<String, dynamic> event) onEvent,
  ) async {
    final endpoints = <Map<String, dynamic>>[];
    for (final provider in _availableProviders) {
      if (provider.id == 'local-root') {
        endpoints.add({'root': true});
      } else if (provider.id == 'local-internal') {
        endpoints.add({'root': false});
      } else {
        endpoints.add({'endpoint': _endpointConfigs[provider.id] ?? {
          'id': provider.id,
          'name': provider.label,
          'protocol': provider.id == 'local-vault' ? 'VAULT' : provider.id.split('-').first.toUpperCase(),
          'mountPath': '/',
        }});
      }
    }
    final result = await _handleNativeOperation(
      'searchFiles',
      {
        'query': query,
        'category': category,
        'includeHidden': _appSettings['showHidden'] == true,
        'endpoints': endpoints,
        'searchRequestId': DateTime.now().microsecondsSinceEpoch.toString(),
      },
      null,
      onEvent,
    );
    return Map<String, dynamic>.from(result as Map);
  }

  void _openSearch(String category) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SearchScreen(
        initialCategory: category,
        onSearch: _searchFiles,
        onOpenResult: _openSearchResult,
      ),
    ));
  }

  Future<void> _openSearchResult(Map<String, dynamic> result) async {
    final id = result['endpointId']?.toString() ?? 'local-internal';
    final provider = _availableProviders.where((item) => item.id == id).firstOrNull;
    if (provider == null) return;
    final isDirectory = result['type'] == 'folder';
    final entry = RemoteEntry(
      name: result['name']?.toString() ?? p.posix.basename(result['path']?.toString() ?? ''),
      path: result['path']?.toString() ?? '/',
      kind: isDirectory ? EntryKind.directory : EntryKind.file,
      sizeBytes: (result['size'] as num?)?.toInt() ?? 0,
      modified: DateTime.tryParse(result['modified']?.toString() ?? ''),
    );
    if (!isDirectory) {
      await _openEntry(provider, entry);
      return;
    }
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SingleStorageScreen(
        provider: provider,
        initialPath: entry.path,
        endpointConfig: _endpointConfigs[id],
        showHiddenFiles: _appSettings['showHidden'] == true,
        sortBy: _appSettings['sortBy'] as String? ?? 'name',
        listLayout: _appSettings['layout'] as String? ?? 'list',
        onOpenFile: _openEntry,
        onEntryAction: _handleNativeEntryAction,
      ),
    ));
  }

  Future<void> _removeRemoteEndpoint(String id) async {
    final config = _endpointConfigs[id];
    final provider = _remoteProviders.remove(id);
    await provider?.disconnect();
    await _secureStorage.delete(key: 'filespace.remote.$id');
    await _secureStorage.delete(key: 'filespace.sftp-hostkey.$id');
    if (config?['protocol'] == 'CLOUD') {
      final cloud = AndroidSafStorageProvider(
        id: id,
        label: config?['name']?.toString() ?? id,
        treeUri: config?['treeUri']?.toString() ?? '',
        rootDocumentId: config?['rootDocumentId']?.toString() ?? '',
      );
      await cloud.releasePersistablePermission();
    }
    _endpointConfigs.remove(id);
    await _saveEndpointConfigs();
    if (mounted) setState(() {});
  }

  Future<void> _runWithProgress(
    String label,
    Future<void> Function(void Function(double progress) report) operation,
  ) async {
    if (mounted) setState(() { _operationLabel = label; _operationProgress = 0; });
    try {
      await operation((progress) {
        final now = DateTime.now();
        final normalized = progress.clamp(0.0, 1.0).toDouble();
        if (mounted &&
            (normalized >= 1 ||
                now.difference(_lastProgressPaint).inMilliseconds >= 120)) {
          _lastProgressPaint = now;
          setState(() => _operationProgress = normalized);
        }
      });
    } finally {
      if (mounted) setState(() { _operationLabel = null; _operationProgress = null; });
    }
  }

  Future<void> _addCloudFolder() async {
    final selected = await AndroidSafStorageProvider.pickFolder();
    if (selected == null) return;
    final id = 'cloud-${DateTime.now().microsecondsSinceEpoch}';
    await _addRemoteEndpoint({
      'id': id,
      'name': selected['name'] ?? 'Cloud Folder',
      'protocol': 'CLOUD',
      'host': selected['authority'] ?? 'document-provider',
      'port': 0,
      'treeUri': selected['treeUri'],
      'rootDocumentId': selected['rootDocumentId'],
      'mountPath': '/',
    }, '', '');
  }

  void _onInitialPageReady() {
    if (!_showLaunchSplash || !mounted) return;
    setState(() => _showLaunchSplash = false);
  }

  Future<void> _addRemoteEndpoint(
    Map<String, dynamic> config,
    String password,
    String privateKey,
  ) async {
    await _connectRemoteEndpoint(
      config,
      password: password,
      privateKey: privateKey,
    );
    _endpointConfigs[config['id'] as String] = Map<String, dynamic>.from(config);
    await _saveEndpointConfigs();
    if (mounted) setState(() {});
  }

  Future<void> _handleNativeEntryAction(
    StorageProvider provider,
    RemoteEntry entry,
    String action,
  ) async {
    try {
      switch (action) {
        case 'delete':
          final confirmed = _appSettings['confirmDelete'] == false
              ? true
              : await showDialog<bool>(
                  context: context,
                  builder: (dialogContext) => AlertDialog(
                    title: const Text('Delete item?'),
                    content: Text('Delete “${entry.name}”${entry.isDirectory ? ' and its contents' : ''}?'),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
                      FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Delete')),
                    ],
                  ),
                );
          if (confirmed == true) {
            await _runWithProgress('Deleting ${entry.name}', (report) =>
                _deleteWithProgress(provider, entry.path, recursive: true, onProgress: report));
          }
        case 'rename':
          final controller = TextEditingController(text: entry.name);
          final name = await showDialog<String>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Rename'),
              content: TextField(
                controller: controller,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'New name'),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
                  child: const Text('Rename'),
                ),
              ],
            ),
          );
          controller.dispose();
          if (name != null && name.isNotEmpty && name != entry.name) {
            await provider.rename(entry.path, p.posix.join(p.posix.dirname(entry.path), name));
          }
        case 'share':
          await _shareFiles(provider, [entry.path], [entry.name], [entry.isDirectory]);
        case 'export':
          await _exportFiles(provider, [entry.path], [entry.name], [entry.isDirectory]);
        case 'compress':
          await _runWithProgress('Compressing ${entry.name}', (_) async {
            await _compressToProvider(
              provider,
              [entry.path],
              [entry.name],
              [entry.isDirectory],
              p.posix.dirname(entry.path),
              '${p.basenameWithoutExtension(entry.name)}.zip',
            );
          });
        case 'extract':
          await _runWithProgress('Extracting ${entry.name}', (_) async {
            await _extractZip(provider, entry.path, p.posix.dirname(entry.path), entry.name);
          });
        case 'info':
          await _showNativeEntryInfo(provider, entry);
        case 'copy' || 'move':
          final target = await showDialog<StorageProvider>(
            context: context,
            builder: (dialogContext) => SimpleDialog(
              title: Text(action == 'move' ? 'Move to storage' : 'Copy to storage'),
              children: [
                for (final candidate in _availableProviders)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(dialogContext, candidate),
                    child: Text(candidate.label),
                  ),
              ],
            ),
          );
          if (target != null) {
            if (target.id == 'local-internal' && !await _ensureStorageAccess()) {
              throw StateError('Allow FileSpace to manage files in Android settings, then try again.');
            }
            final endpoint = _endpointConfigs[target.id];
            final destinationRoot = endpoint?['mountPath'] as String? ??
                (target.id == 'local-internal' ? _sharedStorageRoot : target.id == 'local-root' ? '/' : '');
            await _runWithProgress(
              '${action == 'move' ? 'Moving' : 'Copying'} ${entry.name}',
              (report) => _transferBetweenProviders(
                provider,
                entry.path,
                target,
                p.posix.join(destinationRoot, entry.name),
                move: action == 'move',
                onProgress: report,
              ),
            );
          }
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not ${action} ${entry.name}: $error')),
        );
      }
    }
  }

  Future<void> _showNativeEntryInfo(
    StorageProvider provider,
    RemoteEntry entry,
  ) async {
    String formatSize(int bytes) {
      if (bytes < 1024) return '$bytes B';
      const units = ['KB', 'MB', 'GB', 'TB'];
      var value = bytes.toDouble();
      var index = -1;
      while (value >= 1024 && index < units.length - 1) {
        value /= 1024;
        index++;
      }
      return '${value.toStringAsFixed(2)} ${units[index]}';
    }

    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(entry.name),
        content: SelectableText(
          'Storage: ${provider.label}\n'
          'Type: ${entry.isDirectory ? 'Folder' : 'File'}\n'
          'Size: ${entry.isDirectory ? '—' : formatSize(entry.sizeBytes)}\n'
          'Modified: ${entry.modified?.toLocal() ?? 'Unknown'}\n'
          'Path: ${entry.path}',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<StorageProvider> _bridgeProvider(Map<String, dynamic> request) async {
    final id = request['root'] == true ? 'local-root' :
        ((request['endpoint'] as Map?)?['id']?.toString() ?? 'local-internal');
    if (id == 'local-internal' && !await _ensureStorageAccess()) {
      throw StateError('Allow FileSpace to manage files in Android settings, then try again.');
    }
    final config = request['endpoint'];
    if (config is Map) {
      _endpointConfigs[id] = Map<String, dynamic>.from(config);
    }
    return _providerForEndpoint(_endpointConfigs[id] ?? {'id': id});
  }

  String _validatedBridgePath(StorageProvider provider, String path) {
    final endpoint = _endpointConfigs[provider.id];
    if (endpoint != null) return _validatedEndpointPath(path, endpoint);
    final root = provider is LocalStorageProvider ? provider.rootPath : '/';
    return _validatedPath(path, root);
  }

  Future<Object?> _handleNativeOperation(
    String method,
    Map<String, dynamic> request,
    void Function(double progress)? onProgress,
    void Function(Map<String, dynamic> event)? onEvent,
  ) async {
    Map<String, dynamic> jsonEntry(RemoteEntry entry) => {
      'id': entry.path, 'name': entry.name, 'path': entry.path,
      'type': entry.isDirectory ? 'folder' : 'file',
      'size': entry.sizeBytes, 'modified': entry.modified?.toIso8601String(),
      'permissions': entry.permissions,
    };
    switch (method) {
      case 'getAppInfo':
        final storageGranted = await Permission.manageExternalStorage.isGranted;
        return {
          'version': '1.0.0',
          'storagePermission': storageGranted ? 'Granted' : 'Not granted',
          'networkPermission': 'Declared in Android manifest',
        };
      case 'vaultStatus':
        final provider = _vaultProvider ??= VaultStorageProvider();
        return {
          'enabled': await _secureStorage.read(key: 'filespace.vault.enabled') == 'true',
          'configured': await provider.isConfigured,
          'unlocked': provider.isUnlocked,
        };
      case 'getVaultUsage':
        final provider = _vaultProvider ??= VaultStorageProvider();
        return {'usedBytes': await provider.getUsedBytes()};
      case 'setVaultEnabled':
        final enabled = request['enabled'] == true;
        if (enabled) {
          final provider = _vaultProvider ??= VaultStorageProvider();
          if (!await provider.isConfigured) {
            throw StateError('Set a vault password before enabling the vault.');
          }
        }
        await _secureStorage.write(key: 'filespace.vault.enabled', value: enabled ? 'true' : 'false');
        if (!enabled) {
          if (_previewEndpointId == 'local-vault') await _closeImagePreview();
          _vaultProvider?.lock();
        }
        return {'enabled': enabled};
      case 'setVaultPassword':
        final provider = _vaultProvider ??= VaultStorageProvider();
        if (await provider.isConfigured) {
          throw StateError('A vault password is already set. Enter it to unlock the vault.');
        }
        await provider.create(request['password']?.toString() ?? '');
        await _secureStorage.write(key: 'filespace.vault.enabled', value: 'true');
        return {'enabled': true, 'configured': true};
      case 'unlockVault':
        final provider = _vaultProvider ??= VaultStorageProvider();
        await provider.unlock(request['password']?.toString() ?? '');
        return {'unlocked': true};
      case 'lockVault':
        if (_previewEndpointId == 'local-vault') await _closeImagePreview();
        _vaultProvider?.lock();
        return {'unlocked': false};
      case 'listDirectory':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path']?.toString() ?? '/');
        return (await provider.listDirectory(path))
            .map(jsonEntry).toList();
      case 'getSpace':
        final provider = await _bridgeProvider(request);
        final space = await provider.getFreeSpace();
        return {'totalBytes': space.totalBytes, 'freeBytes': space.freeBytes};
      case 'connectEndpoint':
        final config = Map<String, dynamic>.from(request['config'] as Map);
        final space = await _connectRemoteEndpoint(config,
          password: request['password']?.toString() ?? '',
          privateKey: request['privateKey']?.toString() ?? '');
        if (mounted) setState(() => _endpointConfigs[config['id'] as String] = config);
        await _saveEndpointConfigs();
        return space;
      case 'removeEndpoint':
        final id = request['endpointId']?.toString() ?? '';
        if (id.isEmpty || id.startsWith('local-')) {
          throw ArgumentError('Only added network storage connections can be removed.');
        }
        if (_previewEndpointId == id) await _closeImagePreview();
        final provider = _remoteProviders.remove(id);
        await provider?.disconnect();
        await _secureStorage.delete(key: 'filespace.remote.$id');
        await _secureStorage.delete(key: 'filespace.sftp-hostkey.$id');
        final endpoint = request['endpoint'];
        if (endpoint is Map && endpoint['protocol'] == 'CLOUD') {
          final cloudProvider = AndroidSafStorageProvider(
            id: id,
            label: endpoint['name']?.toString() ?? id,
            treeUri: endpoint['treeUri']?.toString() ?? '',
            rootDocumentId: endpoint['rootDocumentId']?.toString() ?? '',
          );
          await cloudProvider.releasePersistablePermission();
        }
        _endpointConfigs.remove(id);
        await _saveEndpointConfigs();
        return {'removed': true};
      case 'listSmbShares':
        final config = Map<String, dynamic>.from(request['config'] as Map);
        return (await _findSmbShares(
          config['host']?.toString() ?? '',
          config['username']?.toString() ?? '',
          config['password']?.toString() ?? '',
          config['domain']?.toString() ?? '',
        )).map((name) => {'name': name, 'remark': ''}).toList();
      case 'discoverLan': return _discoverLanDevices();
      case 'searchFiles':
        final query = (request['query'] as String? ?? '').trim().toLowerCase();
        final category = request['category'] as String? ?? '';
        final includeHidden = request['includeHidden'] == true;
        const extensions = <String, Set<String>>{
          'photos': {'.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.heic', '.heif', '.tif', '.tiff', '.dng', '.raw', '.cr2', '.nef', '.arw'},
          'videos': {'.mp4', '.m4v', '.mov', '.mkv', '.webm', '.avi', '.3gp', '.ts', '.mpeg', '.mpg'},
          'music': {'.mp3', '.m4a', '.aac', '.wav', '.ogg', '.oga', '.flac', '.opus', '.aiff', '.wma'},
          'apps': {'.apk', '.apks', '.xapk', '.aab'},
          'docs': {'.pdf', '.doc', '.docx', '.docm', '.txt', '.md', '.rtf', '.odt', '.xls', '.xlsx', '.xlsm', '.ppt', '.pptx', '.pptm', '.csv', '.epub', '.log', '.json', '.xml', '.yaml', '.yml', '.pages', '.numbers', '.key'},
        };
        final endpointRequests = (request['endpoints'] as List)
            .whereType<Map>()
            .map((endpoint) => Map<String, dynamic>.from(endpoint))
            .toList();
        final results = <Map<String, dynamic>>[];
        final requestId = request['searchRequestId']?.toString() ?? '';
        final errors = <String>[];
        var visitedDirectories = 0;
        var completedStorages = 0;
        var lastSearchEvent = DateTime.fromMillisecondsSinceEpoch(0);
        final pendingSearchBatch = <Map<String, dynamic>>[];
        const maxDirectoriesPerStorage = 10000;
        const maxResultsPerStorage = 200;
        const maxResults = 1000;
        var truncated = false;

        bool matches(RemoteEntry entry) {
          final lowerName = entry.name.toLowerCase();
          if (query.isNotEmpty && !lowerName.contains(query)) return false;
          if (category.isEmpty) return true;
          final dot = lowerName.lastIndexOf('.');
          final extension = dot >= 0 ? lowerName.substring(dot) : '';
          return extensions[category]?.contains(extension) ?? false;
        }

        void sendSearchEvent({bool flush = false}) {
          final now = DateTime.now();
          if (!flush && pendingSearchBatch.length < 20 &&
              now.difference(lastSearchEvent) < const Duration(milliseconds: 350)) {
            return;
          }
          onEvent?.call({
            'type': 'searchProgress',
            'searchRequestId': requestId,
            'batch': List<Map<String, dynamic>>.from(pendingSearchBatch),
            'scannedDirectories': visitedDirectories,
            'completedStorages': completedStorages,
            'totalStorages': endpointRequests.length,
          });
          pendingSearchBatch.clear();
          lastSearchEvent = now;
        }

        for (final endpointRequest in endpointRequests) {
          var endpointDirectories = 0;
          var endpointResults = 0;
          StorageProvider provider;
          String endpointId;
          String endpointName;
          String protocol;
          String startPath;
          try {
            provider = await _bridgeProvider(endpointRequest);
            final endpointConfig = endpointRequest['endpoint'];
            endpointId = endpointConfig is Map
                ? endpointConfig['id']?.toString() ?? provider.id
                : provider.id;
            endpointName = endpointConfig is Map
                ? endpointConfig['name']?.toString() ?? provider.label
                : provider.label;
            protocol = endpointConfig is Map
                ? endpointConfig['protocol']?.toString() ?? 'LOCAL'
                : 'LOCAL';
            startPath = endpointConfig is Map
                ? (endpointConfig['protocol'] == 'SMB'
                    ? ''
                    : endpointConfig['mountPath']?.toString() ?? '/')
                : provider is LocalStorageProvider
                    ? provider.rootPath
                    : '/';
            startPath = _validatedBridgePath(provider, startPath);
          } catch (error) {
            errors.add(error.toString());
              completedStorages++;
              sendSearchEvent(flush: true);
            continue;
          }

          Future<void> walk(String directory, int depth) async {
            if (depth > 32 || endpointDirectories >= maxDirectoriesPerStorage) {
              truncated = true;
              return;
            }
            visitedDirectories++;
            endpointDirectories++;
            List<RemoteEntry> entries;
            try {
              entries = await provider.listDirectory(directory);
            } catch (error) {
              if (directory == startPath) errors.add('$endpointName: $error');
              return;
            }
            sendSearchEvent();
            for (final entry in entries) {
              if (!includeHidden && entry.name.startsWith('.')) continue;
              if (matches(entry) && (!entry.isDirectory || category.isEmpty)) {
                if (results.length < maxResults &&
                    endpointResults < maxResultsPerStorage) {
                  final result = {
                    'id': entry.path,
                    'name': entry.name,
                    'path': entry.path,
                    'type': entry.isDirectory ? 'folder' : 'file',
                    'size': entry.sizeBytes,
                    'modified': entry.modified?.toIso8601String(),
                    'endpointId': endpointId,
                    'endpointName': endpointName,
                    'protocol': protocol,
                  };
                  results.add(result);
                  pendingSearchBatch.add(result);
                  endpointResults++;
                  sendSearchEvent();
                } else {
                  truncated = true;
                }
              }
              if (entry.isDirectory) {
                await walk(entry.path, depth + 1);
                if (endpointDirectories >= maxDirectoriesPerStorage) {
                  truncated = true;
                  return;
                }
              }
            }
          }

          await walk(startPath, 0);
          completedStorages++;
          sendSearchEvent(flush: true);
        }
        sendSearchEvent(flush: true);
        return {
          'results': results,
          'scannedDirectories': visitedDirectories,
          'truncated': truncated,
          'errors': errors,
        };
      case 'createDirectory':
        final provider = await _bridgeProvider(request);
        await provider.createDirectory(
          _validatedBridgePath(provider, request['path'] as String),
        );
        return true;
      case 'delete':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path'] as String);
        await _deleteWithProgress(provider, path,
          recursive: request['recursive'] != false, onProgress: onProgress);
        return true;
      case 'deleteBatch':
        final provider = await _bridgeProvider(request);
        final paths = (request['paths'] as List)
            .cast<String>()
            .map((path) => _validatedBridgePath(provider, path))
            .toList();
        for (var index = 0; index < paths.length; index++) {
          final itemIndex = index;
          await _deleteWithProgress(
            provider,
            paths[index],
            recursive: request['recursive'] != false,
            onProgress: (progress) => onProgress?.call(
              (itemIndex + progress) / paths.length,
            ),
          );
        }
        onProgress?.call(1);
        return true;
      case 'rename':
        final provider = await _bridgeProvider(request);
        await provider.rename(
          _validatedBridgePath(provider, request['oldPath'] as String),
          _validatedBridgePath(provider, request['newPath'] as String),
        );
        return true;
      case 'transfer':
        final sourceConfig = request['sourceEndpoint'];
        final targetConfig = request['targetEndpoint'];
        final source = sourceConfig is Map
            ? await _bridgeProvider({'endpoint': Map<String, dynamic>.from(sourceConfig)})
            : _sharedStorage;
        final target = targetConfig is Map
            ? await _bridgeProvider({'endpoint': Map<String, dynamic>.from(targetConfig)})
            : _sharedStorage;
        await _transferBetweenProviders(
          source,
          _validatedBridgePath(source, request['sourcePath'] as String),
          target,
          _validatedBridgePath(target, request['targetPath'] as String),
          move: request['move'] == true,
          onProgress: onProgress,
        );
        return true;
      case 'transferBatch':
        final sourceConfig = request['sourceEndpoint'];
        final targetConfig = request['targetEndpoint'];
        final source = sourceConfig is Map
            ? await _bridgeProvider({'endpoint': Map<String, dynamic>.from(sourceConfig)})
            : _sharedStorage;
        final target = targetConfig is Map
            ? await _bridgeProvider({'endpoint': Map<String, dynamic>.from(targetConfig)})
            : _sharedStorage;
        final items = (request['items'] as List)
            .cast<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList();
        for (var index = 0; index < items.length; index++) {
          final itemIndex = index;
          final item = items[index];
          await _transferBetweenProviders(
            source,
            _validatedBridgePath(source, item['sourcePath'] as String),
            target,
            _validatedBridgePath(target, item['targetPath'] as String),
            move: request['move'] == true,
            onProgress: (progress) => onProgress?.call(
              (itemIndex + progress) / items.length,
            ),
          );
        }
        onProgress?.call(1);
        return true;
      case 'extractZip':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path'] as String);
        return await _extractZip(
          provider,
          path,
          p.posix.dirname(path),
          request['name'] as String,
        );
      case 'compressFiles':
        final provider = await _bridgeProvider(request);
        final paths = (request['paths'] as List)
            .cast<String>()
            .map((path) => _validatedBridgePath(provider, path))
            .toList();
        return await _compressToProvider(provider,
          paths,
          (request['names'] as List).cast<String>(),
          (request['directories'] as List).cast<bool>(),
          request['destinationDirectory'] as String, request['archiveName'] as String);
      case 'exportFiles':
      case 'shareFiles':
        final provider = await _bridgeProvider(request);
        final paths = (request['paths'] as List)
            .cast<String>()
            .map((path) => _validatedBridgePath(provider, path))
            .toList();
        final names = (request['names'] as List).cast<String>();
        final directories = (request['directories'] as List).cast<bool>();
        return method == 'exportFiles'
            ? _exportFiles(provider, paths, names, directories)
            : _shareFiles(provider, paths, names, directories);
      case 'openMediaPreview':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path'] as String);
        final name = request['name'] as String;
        final entries = await provider.listDirectory(p.posix.dirname(path));
        final entry = entries.firstWhere((item) => item.path == path || item.name == name,
          orElse: () => RemoteEntry(name: name, path: path, kind: EntryKind.file));
        await _openEntry(provider, entry, mediaPreferences: request['preferences'] is Map
            ? Map<String, dynamic>.from(request['preferences'] as Map) : null);
        return true;
      case 'openFile':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path'] as String);
        final name = request['name'] as String;
        final entries = await provider.listDirectory(p.posix.dirname(path));
        final entry = entries.firstWhere((item) => item.path == path || item.name == name,
          orElse: () => RemoteEntry(name: name, path: path, kind: EntryKind.file));
        await _openEntry(provider, entry);
        return true;
      case 'pickCloudFolder':
        return AndroidSafStorageProvider.pickFolder();
      default: throw UnsupportedError('Unknown native operation: $method');
    }
  }

  Future<List<String>> _findSmbShares(
    String host,
    String username,
    String password,
    String domain,
  ) async {
    if (host.isEmpty) throw ArgumentError('Enter a host or IP address first.');
    if (!await _ensureLocalNetworkAccess()) {
      throw StateError('Local Network access is required to find SMB shares.');
    }
    final shares = await SmbStorageProvider.listShares(
      host: host,
      username: username,
      password: password,
      domain: domain,
    );
    final names = <String>[];
    for (final share in shares) {
      String? name;
      if (share is String) {
        name = share;
      } else if (share is Map) {
        name = (share['name'] ?? share['shareName'] ?? share['share'])?.toString();
      } else {
        try {
          name = share.name?.toString();
        } catch (_) {
          name = null;
        }
        if (name == null || name.isEmpty) {
          try {
            name = share.shareName?.toString();
          } catch (_) {
            name = null;
          }
        }
        if (name == null || name.isEmpty) {
          try {
            name = share.share?.toString();
          } catch (_) {
            name = share.toString();
          }
        }
      }
      if (name != null && name.trim().isNotEmpty) names.add(name.trim());
    }
    return names.toSet().toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  Future<void> _openEntry(StorageProvider provider, RemoteEntry entry, {Map<String, dynamic>? mediaPreferences}) async {
    if (entry.isDirectory) {
      return;
    }
    final extension = p.extension(entry.name).toLowerCase();
    final mediaKind = _mediaKindForExtension(extension);
    if (mediaPreferences != null) _mediaPreferences = mediaPreferences;
    final requestId = mediaKind == null ? null : ++_previewRequestId;
    if (mediaKind != null && mounted) {
      setState(() {
        _previewPath = '';
        _previewTempPath = null;
        _previewSourcePath = entry.path;
        _previewOriginalSize = entry.sizeBytes;
        _previewOriginalModified = entry.modified;
        _previewTitle = entry.name;
        _previewKind = mediaKind;
        _previewEndpointId = provider.id;
        _previewLoading = true;
        _previewTransferProgress = null;
      });
    }
    try {
      if (_endpointConfigs.containsKey(provider.id)) {
        provider = await _providerForEndpoint(_endpointConfigs[provider.id]!);
      }
      if (provider.id == 'local-internal' && !await _ensureStorageAccess()) {
        throw StateError('Allow FileSpace to manage files in Android settings, then try again.');
      }
      if (mediaKind != null) {
        var previewPath = entry.path;
        String? tempPath;
        if (provider is! LocalStorageProvider || provider.useRoot) {
          await provider.connect();
          final directory = await getTemporaryDirectory();
          final file = File(p.join(directory.path,
              'filespace-preview-${DateTime.now().microsecondsSinceEpoch}${p.extension(entry.name)}'));
          final sink = file.openWrite();
          var received = 0;
          try {
            await for (final chunk in provider.openRead(entry.path)) {
              sink.add(chunk);
              received += chunk.length;
              if (entry.sizeBytes > 0 && mounted && requestId == _previewRequestId) {
                setState(() => _previewTransferProgress =
                    (received / entry.sizeBytes).clamp(0.0, 1.0));
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          previewPath = file.path;
          tempPath = file.path;
        }
        if (requestId != _previewRequestId) {
          if (tempPath != null) await File(tempPath).delete();
          return;
        }
        if (!mounted) return;
        setState(() {
          _previewPath = previewPath;
          _previewTempPath = tempPath;
          _previewTitle = entry.name;
          _previewKind = mediaKind;
          _previewEndpointId = provider.id;
          _previewLoading = false;
          _previewTransferProgress = null;
        });
      } else {
        await provider.connect();
        await _openWithAndroidApp(provider, entry.path, entry.name);
      }
    } catch (error) {
      if (mounted && mediaKind != null && requestId == _previewRequestId) {
        setState(() {
          _previewPath = null;
          _previewTempPath = null;
          _previewEndpointId = null;
          _previewLoading = false;
          _previewTransferProgress = null;
        });
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open ${entry.name}: $error')),
      );
    }
  }

  Future<bool> _ensureStorageAccess() async {
    if (!Platform.isAndroid) return false;

    final allFiles = Permission.manageExternalStorage;
    if (await allFiles.isGranted) return true;
    final allFilesResult = await allFiles.request();
    if (allFilesResult.isGranted) return true;

    final legacyStorage = Permission.storage;
    if (await legacyStorage.isGranted) return true;
    return (await legacyStorage.request()).isGranted;
  }

  Future<bool> _ensureLocalNetworkAccess() async {
    if (!Platform.isAndroid) return false;
    final apiInfo = await _platformInfoChannel.invokeMapMethod<String, dynamic>(
      'getAndroidApiInfo',
    );
    final deviceSdk = (apiInfo?['deviceSdk'] as num?)?.toInt() ?? 0;
    final targetSdk = (apiInfo?['targetSdk'] as num?)?.toInt() ?? 0;
    if (deviceSdk < 37 || targetSdk < 37) return true;

    final permission = Permission.accessLocalNetwork;
    if (await permission.isGranted) return true;
    final result = await permission.request();
    if (result.isGranted) return true;
    if (result.isPermanentlyDenied) {
      throw StateError(
        'Allow Local Network access for FileSpace in Android settings.',
      );
    }
    throw StateError(
      'Local Network access is required to connect to this server.',
    );
  }

  Future<List<Map<String, dynamic>>> _discoverLanDevices() async {
    if (!Platform.isAndroid) {
      throw StateError('Local network discovery is available on Android only.');
    }
    if (!await _ensureLocalNetworkAccess()) return [];

    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final networkAddresses = <int>{};
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        if (address.type != InternetAddressType.IPv4 ||
            address.isLoopback ||
            address.isLinkLocal) {
          continue;
        }
        final ip = address.rawAddress;
        final value = (ip[0] << 24) | (ip[1] << 16) | (ip[2] << 8) | ip[3];
        final isPrivateLan =
            ip[0] == 10 ||
            (ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31) ||
            (ip[0] == 192 && ip[1] == 168);
        if (isPrivateLan) networkAddresses.add(value & 0xFFFFFF00);
      }
    }
    if (networkAddresses.isEmpty) {
      throw StateError('Connect to Wi-Fi or Ethernet, then scan again.');
    }

    const ports = [445, 139, 22, 21, 80, 443, 5000, 5001, 5005, 8080];
    final hosts = <Map<String, dynamic>>[];
    for (final networkAddress in networkAddresses) {
      final broadcastAddress = networkAddress | 0xFF;
      final candidates = <int>[];
      for (
        var candidate = networkAddress + 1;
        candidate < broadcastAddress;
        candidate++
      ) {
        candidates.add(candidate);
      }

      // Keep socket fan-out bounded. Ten simultaneous port probes across 32
      // hosts can exceed Android's short-lived socket capacity and miss hosts.
      const hostsPerBatch = 8;
      for (
        var offset = 0;
        offset < candidates.length;
        offset += hostsPerBatch
      ) {
        final batch = candidates.skip(offset).take(hostsPerBatch);
        final results = await Future.wait(
          batch.map((candidate) async {
            final ip = InternetAddress.fromRawAddress(
              Uint8List.fromList([
                (candidate >> 24) & 0xFF,
                (candidate >> 16) & 0xFF,
                (candidate >> 8) & 0xFF,
                candidate & 0xFF,
              ]),
            ).address;
            final openPorts = <int>[];
            await Future.wait(
              ports.map((port) async {
                Socket? socket;
                try {
                  socket = await Socket.connect(
                    ip,
                    port,
                    timeout: const Duration(milliseconds: 220),
                  );
                  openPorts.add(port);
                } on SocketException {
                  // Closed or filtered ports are expected during a LAN scan.
                } finally {
                  socket?.destroy();
                }
              }),
            );
            if (openPorts.isNotEmpty) {
              openPorts.sort();
              return <String, dynamic>{'ip': ip, 'ports': openPorts};
            }
            return null;
          }),
        );
        hosts.addAll(results.whereType<Map<String, dynamic>>());
      }
    }
    hosts.sort((a, b) => (a['ip'] as String).compareTo(b['ip'] as String));
    return hosts;
  }

  Future<Map<String, dynamic>> _connectRemoteEndpoint(
    Map<String, dynamic> config, {
    required String password,
    required String privateKey,
  }) async {
    final id = config['id'] as String?;
    final protocol = config['protocol'] as String?;
    final host = config['host'] as String?;
    if (id == null ||
        id.isEmpty ||
        protocol == null ||
        host == null ||
        host.isEmpty) {
      throw ArgumentError('Endpoint name, protocol, and host are required.');
    }
    if (!const {
      'SMB',
      'FTP',
      'FTPS',
      'SFTP',
      'WebDAV',
      'CLOUD',
    }.contains(protocol)) {
      throw StateError('$protocol connections are not supported yet.');
    }
    if (protocol != 'CLOUD' && !await _ensureLocalNetworkAccess()) {
      throw StateError(
        'Local Network access is required to connect to this server.',
      );
    }
    if (protocol == 'SMB' && (config['port'] as num?)?.toInt() != 445) {
      throw StateError('SMB connections currently use port 445.');
    }

    final previousSecretsRaw = await _secureStorage.read(
      key: 'filespace.remote.$id',
    );
    final previousSecrets = previousSecretsRaw == null
        ? <String, dynamic>{}
        : jsonDecode(previousSecretsRaw) as Map<String, dynamic>;
    final savedPassword = password.isNotEmpty
        ? password
        : previousSecrets['password'] as String? ?? '';
    final savedPrivateKey = privateKey.isNotEmpty
        ? privateKey
        : previousSecrets['privateKey'] as String? ?? '';
    final knownHostFingerprint = config['knownHostFingerprint'] as String?;

    final secrets = <String, String>{
      'password': savedPassword,
      'privateKey': savedPrivateKey,
      'tlsCertificatePem': previousSecrets['tlsCertificatePem'] as String? ?? '',
    };
    StorageProvider? newProvider;
    final promptedCertificateFingerprints = <String>{};
    try {
      while (true) {
        newProvider = _makeRemoteProvider(config, secrets);
        try {
          await newProvider.connect();
          break;
        } on TlsCertificateTrustException catch (certificate) {
          await newProvider.disconnect();
          if (!promptedCertificateFingerprints.add(certificate.fingerprint)) {
            throw StateError(
              'The accepted TLS certificate could not be applied by this connection client.',
            );
          }
          if (!await _confirmTlsCertificateTrust(certificate)) {
            throw StateError('TLS certificate was rejected. No connection was made.');
          }
          config['trustedCertificateFingerprint'] = certificate.fingerprint;
          secrets['tlsCertificatePem'] = certificate.pem;
        }
      }
    } catch (_) {
      await newProvider?.disconnect();
      rethrow;
    }

    final connectedProvider = newProvider;
    final oldProvider = _remoteProviders.remove(id);
    _remoteProviders[id] = connectedProvider;
    if (oldProvider != null) await oldProvider.disconnect();
    if (protocol == 'SFTP' &&
        knownHostFingerprint != null &&
        knownHostFingerprint.isNotEmpty) {
      await _secureStorage.write(
        key: 'filespace.sftp-hostkey.$id',
        value: knownHostFingerprint,
      );
    }
    await _secureStorage.write(
      key: 'filespace.remote.$id',
      value: jsonEncode(secrets),
    );
    final space = await connectedProvider.getFreeSpace();
    return {
      'totalBytes': space.totalBytes,
      'freeBytes': space.freeBytes,
      if (config['trustedCertificateFingerprint'] != null)
        'trustedCertificateFingerprint': config['trustedCertificateFingerprint'],
    };
  }

  Future<bool> _confirmTlsCertificateTrust(
    TlsCertificateTrustException certificate,
  ) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => AlertDialog(
            backgroundColor: const Color(0xFF202735),
            title: const Text(
              'Untrusted TLS certificate',
              style: TextStyle(color: Colors.white),
            ),
            content: SingleChildScrollView(
              child: SelectableText(
                'Server: ${certificate.host}:${certificate.port}\n\n'
                'SHA-256 fingerprint:\n${certificate.fingerprint}\n\n'
                'Subject: ${certificate.subject}\n\n'
                'Issuer: ${certificate.issuer}\n\n'
                'Valid: ${certificate.validFrom.toLocal()} – ${certificate.validTo.toLocal()}\n\n'
                'Verify the fingerprint with your server administrator before trusting this certificate.',
                style: const TextStyle(
                  color: Color(0xFFD8DEE9),
                  height: 1.35,
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Reject'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Trust certificate'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<StorageProvider> _providerForEndpoint(
    Map<String, dynamic> config,
  ) async {
    final id = config['id'] as String? ?? '';
    if (id == 'local-internal') return _sharedStorage;
    if (id == 'local-root') return _rootStorage;
    if (id == 'local-vault') {
      final provider = _vaultProvider ??= VaultStorageProvider();
      if (await _secureStorage.read(key: 'filespace.vault.enabled') != 'true') {
        throw StateError('Enable the Secret Storage Vault in Settings first.');
      }
      await provider.connect();
      return provider;
    }

    final existing = _remoteProviders[id];
    if (existing != null) return existing;
    final rawSecrets = await _secureStorage.read(key: 'filespace.remote.$id');
    if (rawSecrets == null) {
      throw StateError(
        'Reconnect to ${config['name'] ?? 'this storage'} first.',
      );
    }
    final secrets = jsonDecode(rawSecrets) as Map<String, dynamic>;
    final fullConfig = Map<String, dynamic>.from(config);
    final protocol = fullConfig['protocol'] as String? ?? '';
    if (fullConfig['protocol'] == 'SFTP' &&
        fullConfig['knownHostFingerprint'] == null) {
      fullConfig['knownHostFingerprint'] = await _secureStorage.read(
        key: 'filespace.sftp-hostkey.$id',
      );
    }
    final provider = _makeRemoteProvider(fullConfig, {
      'password': secrets['password'] as String? ?? '',
      'privateKey': secrets['privateKey'] as String? ?? '',
      'tlsCertificatePem': secrets['tlsCertificatePem'] as String? ?? '',
    });
    if (protocol != 'CLOUD' && !await _ensureLocalNetworkAccess()) {
      throw StateError(
        'Local Network access is required to reconnect to this server.',
      );
    }
    await provider.connect();
    _remoteProviders[id] = provider;
    return provider;
  }

  StorageProvider _makeRemoteProvider(
    Map<String, dynamic> config,
    Map<String, dynamic> secrets,
  ) {
    final id = config['id'] as String;
    final name = config['name'] as String? ?? id;
    final protocol = config['protocol'] as String;
    final host = config['host'] as String;
    final port = (config['port'] as num?)?.toInt();
    final username = config['authMode'] == 'guest'
        ? ''
        : config['username'] as String? ?? '';
    final password = secrets['password'] as String? ?? '';
    final mountPath = config['mountPath'] as String? ?? '/';

    switch (protocol) {
      case 'SMB':
        return SmbStorageProvider(
          id: id,
          label: name,
          host: host,
          share: config['share'] as String? ?? '',
          username: username,
          password: password,
          domain: config['domain'] as String? ?? '',
          encrypt: config['encryption'] == true,
        );
      case 'FTP':
      case 'FTPS':
        return FtpStorageProvider(
          id: id,
          label: name,
          host: host,
          port: port ?? (protocol == 'FTPS' ? 990 : 21),
          username: username,
          password: password,
          rootPath: mountPath,
          explicitTls: protocol == 'FTPS' && config['explicitTls'] == true,
          implicitTls: protocol == 'FTPS' && config['explicitTls'] != true,
          passive: config['passive'] != false,
          trustedCertificateFingerprint:
              config['trustedCertificateFingerprint'] as String?,
          trustedCertificatePem: secrets['tlsCertificatePem'] as String?,
        );
      case 'SFTP':
        return SftpStorageProvider(
          id: id,
          label: name,
          host: host,
          port: port ?? 22,
          username: username,
          password: password,
          privateKeyPem: secrets['privateKey'] as String?,
          privateKeyPassphrase: password,
          knownHostFingerprint: config['knownHostFingerprint'] as String?,
          rootPath: mountPath,
        );
      case 'WebDAV':
        final scheme = config['encryption'] == false ? 'http' : 'https';
        final baseUrl = host.contains('://')
            ? host
            : '$scheme://$host${port == null ? '' : ':$port'}';
        return WebDavProvider(
          id: id,
          label: name,
          url: baseUrl,
          username: username,
          password: password,
          basePath: mountPath,
          trustedCertificateFingerprint:
              config['trustedCertificateFingerprint'] as String?,
        );
      case 'CLOUD':
        return AndroidSafStorageProvider(
          id: id,
          label: name,
          treeUri: config['treeUri'] as String,
          rootDocumentId: config['rootDocumentId'] as String,
        );
      default:
        throw StateError('Unsupported protocol: $protocol');
    }
  }

  Future<bool> _openWithAndroidApp(
    StorageProvider provider,
    String path,
    String fileName,
  ) async {
    final tempDirectory = await getTemporaryDirectory();
    final extension = p.extension(fileName).toLowerCase();
    final file = File(
      p.join(
        tempDirectory.path,
        'filespace-open-${DateTime.now().microsecondsSinceEpoch}$extension',
      ),
    );
    final sink = file.openWrite();
    try {
      await sink.addStream(provider.openRead(path));
      await sink.flush();
    } finally {
      await sink.close();
    }

    final opened = await OpenFilex.open(
      file.path,
      type: _mimeTypeForPath(fileName),
    );
    if (opened.type != ResultType.done) {
      throw StateError(
        opened.type == ResultType.noAppToOpen
            ? 'No installed app can open this file type.'
            : opened.message,
      );
    }
    // Keep the cache copy available while the external viewer is using it.
    return true;
  }

  String _mimeTypeForPath(String path) {
    final extension = p.extension(path).toLowerCase();
    const mimeTypes = <String, String>{
      '.pdf': 'application/pdf',
      '.doc': 'application/msword',
      '.docx':
          'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      '.xls': 'application/vnd.ms-excel',
      '.xlsx':
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      '.ppt': 'application/vnd.ms-powerpoint',
      '.pptx':
          'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      '.odt': 'application/vnd.oasis.opendocument.text',
      '.ods': 'application/vnd.oasis.opendocument.spreadsheet',
      '.odp': 'application/vnd.oasis.opendocument.presentation',
      '.rtf': 'application/rtf',
      '.txt': 'text/plain',
      '.md': 'text/markdown',
      '.csv': 'text/csv',
      '.log': 'text/plain',
      '.json': 'application/json',
      '.xml': 'application/xml',
      '.html': 'text/html',
      '.htm': 'text/html',
      '.mp4': 'video/mp4',
      '.m4v': 'video/x-m4v',
      '.mov': 'video/quicktime',
      '.mkv': 'video/x-matroska',
      '.webm': 'video/webm',
      '.avi': 'video/x-msvideo',
      '.3gp': 'video/3gpp',
      '.mp3': 'audio/mpeg',
      '.m4a': 'audio/mp4',
      '.wav': 'audio/wav',
      '.ogg': 'audio/ogg',
      '.zip': 'application/zip',
    };
    return mimeTypes[extension] ?? 'application/octet-stream';
  }

  String? _mediaKindForExtension(String extension) {
    const imageExtensions = {
      '.jpg',
      '.jpeg',
      '.png',
      '.gif',
      '.webp',
      '.bmp',
      '.heic',
      '.heif',
    };
    const videoExtensions = {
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
    };
    const audioExtensions = {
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
    if (extension == '.pdf') return 'pdf';
    if (imageExtensions.contains(extension)) return 'image';
    if (videoExtensions.contains(extension)) return 'video';
    if (audioExtensions.contains(extension)) return 'audio';
    return null;
  }

  Future<Map<String, dynamic>> _exportFiles(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories,
  ) async {
    if (paths.isEmpty ||
        paths.length != names.length ||
        paths.length != directories.length) {
      throw ArgumentError(
        'Choose at least one valid file or folder to export.',
      );
    }
    if (paths.length == 1 && !directories.single) {
      final uri = await FilePicker.saveFileFromStream(
        fileName: names.single,
        mimeType: _mimeTypeForPath(names.single),
        data: provider.openRead(paths.single).map(Uint8List.fromList),
      );
      return {'saved': uri != null, 'name': names.single};
    }

    final archive = await _createZip(provider, paths, names, directories);
    try {
      final archiveName = paths.length == 1
          ? '${p.basenameWithoutExtension(names.single)}.zip'
          : 'FileSpace-Export.zip';
      final uri = await FilePicker.saveFileFromStream(
        fileName: archiveName,
        mimeType: 'application/zip',
        data: archive.openRead().map(Uint8List.fromList),
      );
      return {'saved': uri != null, 'name': archiveName};
    } finally {
      await archive.parent.delete(recursive: true);
    }
  }

  Future<Map<String, dynamic>> _shareFiles(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories,
  ) async {
    if (paths.isEmpty ||
        paths.length != names.length ||
        paths.length != directories.length) {
      throw ArgumentError('Choose at least one valid file or folder to share.');
    }
    await _cleanOldShareFiles();
    final tempDirectory = await getTemporaryDirectory();
    final shareDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-share-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    final stagedFiles = <File>[];
    File? temporaryArchive;
    try {
      if (directories.any((value) => value)) {
        temporaryArchive = await _createZip(
          provider,
          paths,
          names,
          directories,
        );
        final archiveName = paths.length == 1
            ? '${p.basenameWithoutExtension(names.single)}.zip'
            : 'FileSpace-Shared.zip';
        final sharedArchive = File(p.join(shareDirectory.path, archiveName));
        await temporaryArchive.copy(sharedArchive.path);
        stagedFiles.add(sharedArchive);
      } else {
        for (var index = 0; index < paths.length; index++) {
          final safeName = p
              .basename(names[index])
              .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
          if (safeName.isEmpty || safeName == '.' || safeName == '..') {
            throw StateError('A selected item has an invalid file name.');
          }
          final itemDirectory = await Directory(
            p.join(shareDirectory.path, 'item-$index'),
          ).create(recursive: true);
          final stagedFile = File(p.join(itemDirectory.path, safeName));
          final sink = stagedFile.openWrite();
          try {
            await sink.addStream(provider.openRead(paths[index]));
            await sink.flush();
          } finally {
            await sink.close();
          }
          stagedFiles.add(stagedFile);
        }
      }

      final shareResult = await SharePlus.instance.share(
        ShareParams(
          files: stagedFiles
              .map(
                (file) =>
                    XFile(file.path, mimeType: _mimeTypeForPath(file.path)),
              )
              .toList(),
          title: paths.length == 1
              ? 'Share ${p.basename(names.single)}'
              : 'Share files',
        ),
      );
      if (temporaryArchive != null && await temporaryArchive.exists()) {
        await temporaryArchive.parent.delete(recursive: true);
      }
      if (shareResult.status == ShareResultStatus.dismissed &&
          await shareDirectory.exists()) {
        await shareDirectory.delete(recursive: true);
      }
      return {'status': shareResult.status.name};
    } catch (_) {
      if (temporaryArchive != null && await temporaryArchive.parent.exists()) {
        await temporaryArchive.parent.delete(recursive: true);
      }
      if (await shareDirectory.exists()) {
        await shareDirectory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<void> _cleanOldShareFiles() async {
    final tempDirectory = await getTemporaryDirectory();
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    await for (final entity in tempDirectory.list(followLinks: false)) {
      if (entity is! Directory ||
          !p.basename(entity.path).startsWith('filespace-share-')) {
        continue;
      }
      try {
        final modified = (await entity.stat()).modified;
        if (modified.isBefore(cutoff)) await entity.delete(recursive: true);
      } on FileSystemException {
        // A share target may still be reading a file from the cache.
      }
    }
  }

  Future<String> _compressToProvider(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories,
    String destinationDirectory,
    String archiveName,
  ) async {
    if (paths.isEmpty ||
        paths.length != names.length ||
        paths.length != directories.length) {
      throw ArgumentError(
        'Choose at least one valid file or folder to compress.',
      );
    }
    if (!archiveName.toLowerCase().endsWith('.zip')) {
      archiveName = '$archiveName.zip';
    }
    final archive = await _createZip(provider, paths, names, directories);
    try {
      final existing = (await provider.listDirectory(
        destinationDirectory,
      )).map((entry) => entry.name.toLowerCase()).toSet();
      final originalName = archiveName;
      var suffix = 2;
      while (existing.contains(archiveName.toLowerCase())) {
        archiveName =
            '${p.basenameWithoutExtension(originalName)} ($suffix).zip';
        suffix++;
      }
      final destination = p.posix.join(destinationDirectory, archiveName);
      await provider.writeStream(destination, archive.openRead());
      return destination;
    } finally {
      await archive.parent.delete(recursive: true);
    }
  }

  Future<String> _extractZip(
    StorageProvider provider,
    String zipPath,
    String parentPath,
    String archiveName,
  ) async {
    if (p.extension(archiveName).toLowerCase() != '.zip') {
      throw ArgumentError('Only ZIP archives can be extracted.');
    }
    final archiveStem = p
        .basenameWithoutExtension(archiveName)
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .trim();
    if (archiveStem.isEmpty || archiveStem == '.' || archiveStem == '..') {
      throw ArgumentError('The ZIP archive has an invalid name.');
    }

    final existing = (await provider.listDirectory(
      parentPath,
    )).map((entry) => entry.name.toLowerCase()).toSet();
    var outputName = archiveStem;
    var suffix = 2;
    while (existing.contains(outputName.toLowerCase())) {
      outputName = '$archiveStem ($suffix)';
      suffix++;
    }
    final outputPath = p.posix.join(parentPath, outputName);

    if (provider is LocalStorageProvider && !provider.useRoot) {
      final outputDirectory = Directory(outputPath);
      await outputDirectory.create(recursive: true);
      try {
        await compute(_extractLocalZipOnWorker, [zipPath, outputPath]);
        return outputPath;
      } catch (_) {
        try {
          await outputDirectory.delete(recursive: true);
        } catch (_) {
          // Preserve the extraction error if partial output cannot be removed.
        }
        rethrow;
      }
    }

    final tempDirectory = await getTemporaryDirectory();
    final workDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-extract-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    final cachedZip = File(p.join(workDirectory.path, 'source.zip'));
    try {
      final sink = cachedZip.openWrite();
      try {
        await sink.addStream(provider.openRead(zipPath));
        await sink.flush();
      } finally {
        await sink.close();
      }

      final extractedDirectory = Directory(
        p.join(workDirectory.path, 'contents'),
      );
      await extractedDirectory.create(recursive: true);
      await extractFileToDisk(cachedZip.path, extractedDirectory.path);

      await provider.createDirectory(outputPath);
      Future<void> copyDirectory(Directory source, String targetPath) async {
        final entities = await source.list(followLinks: false).toList();
        for (final entity in entities) {
          final name = p.basename(entity.path);
          if (name.isEmpty || name == '.' || name == '..') continue;
          final childPath = p.posix.join(targetPath, name);
          if (entity is Directory) {
            await provider.createDirectory(childPath);
            await copyDirectory(entity, childPath);
          } else if (entity is File) {
            await provider.writeStream(childPath, entity.openRead());
          }
        }
      }

      await copyDirectory(extractedDirectory, outputPath);
      return outputPath;
    } catch (_) {
      try {
        await provider.delete(outputPath, recursive: true);
      } catch (_) {
        // Preserve the extraction error; a provider may reject deleting partial output.
      }
      rethrow;
    } finally {
      if (await workDirectory.exists()) {
        await workDirectory.delete(recursive: true);
      }
    }
  }

  Future<File> _createZip(
    StorageProvider provider,
    List<String> paths,
    List<String> names,
    List<bool> directories,
  ) async {
    final tempDirectory = await getTemporaryDirectory();
    final workDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-archive-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    final outputDirectory = await Directory(
      p.join(
        tempDirectory.path,
        'filespace-archive-output-${DateTime.now().microsecondsSinceEpoch}',
      ),
    ).create(recursive: true);
    try {
      for (var index = 0; index < paths.length; index++) {
        final itemName = p.basename(names[index].replaceAll('\\', '/'));
        if (itemName.isEmpty || itemName == '.' || itemName == '..') {
          throw StateError('The selected item has an invalid file name.');
        }
        await _stageProviderEntry(
          provider,
          paths[index],
          p.join(workDirectory.path, itemName),
          directories[index],
        );
      }
      final zipFile = File(
        p.join(outputDirectory.path, 'FileSpace-Archive.zip'),
      );
      final encoder = ZipFileEncoder()..create(zipFile.path);
      await encoder.addDirectory(workDirectory, includeDirName: false);
      await encoder.close();
      await workDirectory.delete(recursive: true);
      return zipFile;
    } catch (_) {
      await workDirectory.delete(recursive: true);
      await outputDirectory.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> _stageProviderEntry(
    StorageProvider provider,
    String sourcePath,
    String destinationPath,
    bool isDirectory,
  ) async {
    if (isDirectory) {
      final destination = Directory(destinationPath);
      await destination.create(recursive: true);
      final entries = await provider.listDirectory(sourcePath);
      for (final entry in entries) {
        if (entry.name == '.' || entry.name == '..') continue;
        await _stageProviderEntry(
          provider,
          entry.path,
          p.join(destination.path, entry.name),
          entry.isDirectory,
        );
      }
      return;
    }

    final destination = File(destinationPath);
    await destination.parent.create(recursive: true);
    final sink = destination.openWrite();
    try {
      await sink.addStream(provider.openRead(sourcePath));
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  String _validatedEndpointPath(String? input, Map<String, dynamic> endpoint) {
    final protocol = endpoint['protocol'] as String? ?? '';
    final root = protocol == 'SMB'
        ? ''
        : endpoint['mountPath'] as String? ?? '/';
    var value = input?.trim().isNotEmpty == true ? input!.trim() : root;
    if (protocol == 'SMB') value = value.replaceFirst(RegExp(r'^/+'), '');
    final normalized = p.posix.normalize(value.replaceAll('\\', '/'));
    final normalizedRoot = p.posix.normalize(root.replaceAll('\\', '/'));
    final relative = p.posix.relative(normalized, from: normalizedRoot);
    if (relative == '..' ||
        relative.startsWith('../') ||
        p.posix.isAbsolute(relative)) {
      throw StateError('The requested path is outside this remote location.');
    }
    return normalized;
  }

  Future<void> _transferBetweenProviders(
    StorageProvider sourceProvider,
    String sourcePath,
    StorageProvider targetProvider,
    String targetPath, {
    required bool move,
    void Function(double progress)? onProgress,
  }) async {
    if (sourcePath == targetPath) {
      throw StateError('Choose a different destination.');
    }
    final sourceParent = p.posix.dirname(sourcePath);
    final sourceName = p.posix.basename(sourcePath);
    final sourceEntries = await sourceProvider.listDirectory(sourceParent);
    RemoteEntry? sourceEntry;
    for (final entry in sourceEntries) {
      if (entry.name == sourceName) {
        sourceEntry = entry;
        break;
      }
    }
    final selectedSourceEntry = sourceEntry;
    if (selectedSourceEntry == null) {
      throw FileSystemException('Source item not found.', sourcePath);
    }

    var totalBytes = 0;
    var emptyFiles = 0;
    Future<void> measure(RemoteEntry item) async {
      if (item.isDirectory) {
        for (final child in await sourceProvider.listDirectory(item.path)) {
          await measure(child);
        }
      } else {
        totalBytes += item.sizeBytes;
        if (item.sizeBytes == 0) emptyFiles++;
      }
    }
    await measure(selectedSourceEntry);
    var copiedBytes = 0;
    var copiedEmptyFiles = 0;
    final totalUnits = totalBytes + emptyFiles;
    void reportCopyProgress(double value) =>
        onProgress?.call(move ? value * 0.9 : value);
    reportCopyProgress(0);

    Future<String?> resolveFileDestination(String destination) async {
      final parent = p.posix.dirname(destination);
      final name = p.posix.basename(destination);
      List<RemoteEntry> entries;
      try {
        entries = await targetProvider.listDirectory(parent);
      } catch (_) {
        return destination;
      }
      if (!entries.any((entry) => entry.name == name)) return destination;
      final policy = _appSettings['overwrite'] as String? ?? 'ask';
      if (policy == 'replace') {
        await targetProvider.delete(destination, recursive: true);
        return destination;
      }
      if (policy == 'keep-both') {
        final extension = p.posix.extension(name);
        final stem = extension.isEmpty ? name : name.substring(0, name.length - extension.length);
        var suffix = 1;
        var candidate = destination;
        while (entries.any((entry) => entry.name == p.posix.basename(candidate))) {
          candidate = p.posix.join(parent, '$stem ($suffix)$extension');
          suffix++;
        }
        return candidate;
      }
      if (!mounted) return null;
      final replace = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('File already exists'),
          content: Text('Replace “$name” in ${targetProvider.label}?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Replace')),
          ],
        ),
      );
      if (replace != true) return null;
      await targetProvider.delete(destination, recursive: true);
      return destination;
    }

    Future<void> copyItem(RemoteEntry item, String destination) async {
      if (item.isDirectory) {
        final parent = p.posix.dirname(destination);
        final name = p.posix.basename(destination);
        List<RemoteEntry> existing = const [];
        try { existing = await targetProvider.listDirectory(parent); } catch (_) {}
        final conflict = existing.where((entry) => entry.name == name).firstOrNull;
        if (conflict != null && !conflict.isDirectory) {
          final resolved = await resolveFileDestination(destination);
          if (resolved == null) throw StateError('Transfer cancelled.');
          destination = resolved;
        }
        await targetProvider.createDirectory(destination);
        for (final child in await sourceProvider.listDirectory(item.path)) {
          await copyItem(child, p.posix.join(destination, child.name));
        }
      } else {
        final resolved = await resolveFileDestination(destination);
        if (resolved == null) throw StateError('Transfer cancelled.');
        destination = resolved;
        var itemBytes = 0;
        await targetProvider.writeStream(
          destination,
          sourceProvider.openRead(item.path).transform(
            StreamTransformer<List<int>, List<int>>.fromHandlers(
              handleData: (chunk, sink) {
                itemBytes += chunk.length;
                copiedBytes += chunk.length;
                sink.add(chunk);
                final complete = totalUnits == 0
                    ? 1.0
                    : (copiedBytes + copiedEmptyFiles) / totalUnits;
                reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
              },
            ),
          ),
        );
        if (itemBytes == 0) {
          copiedEmptyFiles++;
          final complete = totalUnits == 0
              ? 1.0
              : (copiedBytes + copiedEmptyFiles) / totalUnits;
          reportCopyProgress(complete.clamp(0.0, 1.0).toDouble());
        }
      }
    }

    await copyItem(selectedSourceEntry, targetPath);
    if (move) {
      await _deleteWithProgress(sourceProvider, sourcePath, recursive: true,
        onProgress: (progress) => onProgress?.call(0.9 + progress * 0.1));
    } else {
      onProgress?.call(1);
    }
  }

  Future<void> _deleteWithProgress(
    StorageProvider provider,
    String path, {
    required bool recursive,
    void Function(double progress)? onProgress,
  }) async {
    final parent = p.posix.dirname(path);
    final name = p.posix.basename(path);
    RemoteEntry? root;
    List<RemoteEntry> siblings;
    try {
      siblings = await provider.listDirectory(parent);
    } catch (_) {
      await provider.delete(path, recursive: recursive);
      onProgress?.call(1);
      return;
    }
    for (final entry in siblings) {
      if (entry.name == name) {
        root = entry;
        break;
      }
    }
    if (root == null || !root.isDirectory || !recursive) {
      await provider.delete(path, recursive: recursive);
      onProgress?.call(1);
      return;
    }
    final paths = <String>[];
    Future<void> collect(RemoteEntry entry) async {
      if (entry.isDirectory) {
        for (final child in await provider.listDirectory(entry.path)) {
          await collect(child);
        }
      }
      paths.add(entry.path);
    }
    await collect(root);
    final count = paths.length;
    for (var index = 0; index < count; index++) {
      await provider.delete(paths[index], recursive: false);
      onProgress?.call((index + 1) / count);
    }
  }

  String _validatedPath(String? input, String basePath) {
    final normalizedBase = p.normalize(basePath);
    final normalized = p.normalize(
      input?.trim().isNotEmpty == true ? input!.trim() : normalizedBase,
    );
    if (normalized != normalizedBase &&
        !p.isWithin(normalizedBase, normalized)) {
      throw StateError('The requested path is outside this storage location.');
    }
    return normalized;
  }

  Future<void> _closeImagePreview() async {
    _previewRequestId++;
    final tempPath = _previewTempPath;
    if (mounted) {
      setState(() {
        _previewPath = null;
        _previewTempPath = null;
        _previewSourcePath = null;
        _previewOriginalSize = null;
        _previewOriginalModified = null;
        _previewTitle = null;
        _previewKind = null;
        _previewEndpointId = null;
        _previewLoading = false;
        _previewTransferProgress = null;
      });
    }
    if (tempPath != null) {
      try {
        await File(tempPath).delete();
      } on FileSystemException {
        // The temporary preview may already have been removed.
      }
    }
  }

  Future<void> _deletePreviewSource() async {
    final sourcePath = _previewSourcePath;
    final endpointId = _previewEndpointId;
    if (sourcePath == null || endpointId == null) return;
    if (endpointId == 'local-internal' && !await _ensureStorageAccess()) {
      throw StateError('Allow FileSpace to manage files in Android settings, then try again.');
    }
    final provider = await _providerForEndpoint(
      _endpointConfigs[endpointId] ?? {'id': endpointId},
    );
    await provider.delete(sourcePath, recursive: false);
    if (mounted) setState(() {});
    await _closeImagePreview();
  }

  @override
  Widget build(BuildContext context) {
    final isLightTheme = _appSettings['theme'] == 'light';
    final accentColor = switch (_appSettings['accent']) {
      'blue' => const Color(0xFF2196F3),
      'purple' => const Color(0xFF9C27B0),
      'green' => const Color(0xFF4CAF50),
      'orange' => const Color(0xFFFF9800),
      _ => _heroCyan,
    };
    final theme = ThemeData(
      useMaterial3: true,
      brightness: isLightTheme ? Brightness.light : Brightness.dark,
      scaffoldBackgroundColor: isLightTheme ? const Color(0xFFF4F6F8) : _appBackground,
      colorScheme: ColorScheme.fromSeed(
        seedColor: accentColor,
        brightness: isLightTheme ? Brightness.light : Brightness.dark,
        surface: isLightTheme ? Colors.white : const Color(0xFF1B2029),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: _appBackground,
        foregroundColor: Colors.white,
        centerTitle: false,
      ),
      textTheme: const TextTheme(
        bodyMedium: TextStyle(fontSize: 16),
        bodyLarge: TextStyle(fontSize: 17),
      ),
    );
    return MaterialApp(
      title: 'FileSpace',
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: AnnotatedRegion<SystemUiOverlayStyle>(
            value: _showLaunchSplash ? _launchSplashUiStyle : _systemUiStyle,
        child: Stack(
          fit: StackFit.expand,
          children: [
            HomeScreen(
              providers: _availableProviders,
              endpointConfigs: _endpointConfigs,
              settings: _appSettings,
              vaultEnabled: _vaultEnabled,
              vaultUnlocked: _vaultProvider?.isUnlocked == true,
              vaultConfigured: _vaultConfigured,
              onOpenFile: _openEntry,
              onEntryAction: _handleNativeEntryAction,
              onTransfer: (source, entry, target, destination, move) =>
                  _runWithProgress(
                    '${move ? 'Moving' : 'Copying'} ${entry.name}',
                    (report) => _transferBetweenProviders(
                      source,
                      entry.path,
                      target,
                      p.posix.join(destination, entry.name),
                      move: move,
                      onProgress: report,
                    ),
                  ),
              onAddRemote: _addRemoteEndpoint,
              onFindSmbShares: _findSmbShares,
              onDiscoverLan: _discoverLanDevices,
              onAddCloudFolder: _addCloudFolder,
              onOpenSearch: _openSearch,
              onSettingsChanged: _saveNativeSettings,
              onRemoveRemote: _removeRemoteEndpoint,
              onVaultToggle: _setVaultEnabled,
              onVaultPasswordAction: _handleVaultPasswordAction,
              onShowPermissions: _showAppPermissions,
            ),
            if (_previewPath case final previewPath?)
              Positioned.fill(
                child: _MediaPreviewScreen(
                  path: previewPath,
                  title: _previewTitle ?? 'Media preview',
                  fileSizeBytes: _previewOriginalSize,
                  modified: _previewOriginalModified,
                  kind: _previewKind ?? 'image',
                  loading: _previewLoading,
                  loadingProgress: _previewTransferProgress,
                  backgroundAudio: _mediaPreferences['backgroundAudio'] != false,
                  rememberPosition: _mediaPreferences['rememberPosition'] != false,
                  onClose: _closeImagePreview,
                  onDelete: _deletePreviewSource,
                ),
              ),
            if (_showLaunchSplash)
              Positioned.fill(
                child: ColoredBox(
                  color: const Color(0xFF0A1520),
                  child: Image.asset(
                    'assets/branding/filespace_splash.png',
                    fit: BoxFit.contain,
                    cacheWidth: 1080,
                    filterQuality: FilterQuality.medium,
                  ),
                ),
              ),
            if (_operationLabel case final label?)
              Positioned(
                top: MediaQuery.paddingOf(context).top + 8,
                left: 12,
                right: 12,
                child: Material(
                  elevation: 8,
                  color: const Color(0xFF232A38),
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 7),
                        LinearProgressIndicator(value: _operationProgress, minHeight: 4, color: accentColor),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Future<void> _extractLocalZipOnWorker(List<String> paths) =>
    extractFileToDisk(paths[0], paths[1], verify: true);

class _MediaPreviewScreen extends StatefulWidget {
  const _MediaPreviewScreen({
    required this.path,
    required this.title,
    required this.fileSizeBytes,
    required this.modified,
    required this.kind,
    required this.loading,
    required this.loadingProgress,
    required this.backgroundAudio,
    required this.rememberPosition,
    required this.onClose,
    required this.onDelete,
  });

  final String path;
  final String title;
  final int? fileSizeBytes;
  final DateTime? modified;
  final String kind;
  final bool loading;
  final double? loadingProgress;
  final bool backgroundAudio;
  final bool rememberPosition;
  final VoidCallback onClose;
  final Future<void> Function() onDelete;

  @override
  State<_MediaPreviewScreen> createState() => _MediaPreviewScreenState();
}

class _MediaPreviewScreenState extends State<_MediaPreviewScreen> with WidgetsBindingObserver {
  mk.Player? _video;
  mkv.VideoController? _videoController;
  StreamSubscription<String>? _videoErrorSubscription;
  AudioPlayer? _audio;
  PdfControllerPinch? _pdfController;
  int _pdfPage = 1;
  int _pdfPageCount = 0;
  String? _error;
  bool _ready = false;
  bool _videoControlsVisible = true;
  bool _videoLandscape = false;
  bool _shuffleEnabled = false;
  bool _audioFavorite = false;
  LoopMode _audioLoopMode = LoopMode.off;
  Timer? _videoControlsTimer;
  Timer? _positionTimer;
  final FlutterSecureStorage _resumeStorage = const FlutterSecureStorage();

  String get _mediaLabel => switch (widget.kind) {
        'pdf' => 'PDF',
        'audio' => 'audio',
        'video' => 'video',
        _ => 'image',
      };

  Future<void> _showMediaInfo() async {
    final stat = await File(widget.path).stat();
    if (!mounted) return;
    final bytes = widget.fileSizeBytes ?? stat.size;
    final size = bytes < 1024
        ? '$bytes B'
        : bytes < 1024 * 1024
            ? '${(bytes / 1024).toStringAsFixed(1)} KB'
            : '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('$_mediaLabel information'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.title),
            const SizedBox(height: 12),
            Text('Size  •  $size'),
            Text('Modified  •  ${(widget.modified ?? stat.modified).toLocal()}'),
          ],
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
      ),
    );
  }

  Future<void> _confirmDeleteMedia() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete $_mediaLabel?'),
        content: Text('“${widget.title}” will be permanently deleted.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton.tonal(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.onDelete();
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  Future<String> _resumeKey() async {
    final digest = await crypto.Sha256().hash(utf8.encode(widget.path));
    return 'filespace.resume.${base64Url.encode(digest.bytes)}';
  }

  Future<void> _restorePosition(Future<void> Function(Duration) seek, Duration duration) async {
    if (!widget.rememberPosition) return;
    final raw = await _resumeStorage.read(key: await _resumeKey());
    final milliseconds = int.tryParse(raw ?? '');
    if (milliseconds == null || milliseconds < 1000 || milliseconds >= duration.inMilliseconds) return;
    await seek(Duration(milliseconds: milliseconds));
  }

  Future<void> _savePlaybackPosition() async {
    if (!widget.rememberPosition) return;
    final position = _video?.state.position ?? _audio?.position;
    if (position == null || position <= Duration.zero) return;
    await _resumeStorage.write(key: await _resumeKey(), value: position.inMilliseconds.toString());
  }

  void _startPositionSaveTimer() {
    _positionTimer?.cancel();
    _positionTimer = Timer.periodic(const Duration(seconds: 4), (_) => unawaited(_savePlaybackPosition()));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !widget.backgroundAudio) {
      unawaited(_audio?.pause());
    }
    if (state == AppLifecycleState.paused) unawaited(_savePlaybackPosition());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.loading) return;
    if (widget.kind == 'video') {
      unawaited(_initializeVideo());
      _scheduleVideoControlsHide();
    } else if (widget.kind == 'audio') {
      unawaited(_initializeAudio());
    } else if (widget.kind == 'pdf') {
      _initializePdf();
    }
  }

  @override
  void didUpdateWidget(covariant _MediaPreviewScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading && !widget.loading) {
      if (widget.kind == 'video') {
        unawaited(_initializeVideo());
        _scheduleVideoControlsHide();
      } else if (widget.kind == 'audio') {
        unawaited(_initializeAudio());
      } else if (widget.kind == 'pdf') {
        _initializePdf();
      }
    }
  }

  void _scheduleVideoControlsHide() {
    _videoControlsTimer?.cancel();
    _videoControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _video?.state.playing == true) {
        setState(() => _videoControlsVisible = false);
      }
    });
  }

  void _toggleVideoControls() {
    setState(() => _videoControlsVisible = !_videoControlsVisible);
    if (_videoControlsVisible) _scheduleVideoControlsHide();
  }

  Future<void> _toggleVideoOrientation() async {
    _videoLandscape = !_videoLandscape;
    await SystemChrome.setPreferredOrientations(_videoLandscape
        ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
        : const [DeviceOrientation.portraitUp]);
    if (mounted) setState(() {});
  }

  Future<void> _initializeVideo() async {
    final player = mk.Player(configuration: mk.PlayerConfiguration(title: widget.title));
    _video = player;
    _videoController = mkv.VideoController(player);
    await _videoErrorSubscription?.cancel();
    _videoErrorSubscription = player.stream.error.listen((message) {
      if (mounted) setState(() => _error = 'This video could not be played: $message');
    });
    try {
      await player.open(mk.Media(widget.path), play: false);
      if (!mounted) return;
      await _restorePosition(player.seek, player.state.duration);
      setState(() => _ready = true);
      _startPositionSaveTimer();
      await player.play();
      _scheduleVideoControlsHide();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = 'This video format could not be played: $error',
        );
      }
    }
  }

  Future<void> _initializeAudio() async {
    final player = AudioPlayer();
    _audio = player;
    try {
      if (Platform.isAndroid && await Permission.notification.isDenied) {
        await Permission.notification.request();
      }
      await player.setAudioSource(AudioSource.file(
        widget.path,
        tag: MediaItem(id: widget.path, title: widget.title, artist: 'FileSpace'),
      ));
      if (!mounted) return;
      await _restorePosition(player.seek, player.duration ?? Duration.zero);
      setState(() => _ready = true);
      _startPositionSaveTimer();
      unawaited(player.play());
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = 'This audio format could not be played: $error',
        );
      }
    }
  }

  void _seekAudioBy(Duration offset) {
    final player = _audio;
    if (player == null) return;
    final requested = player.position + offset;
    final duration = player.duration;
    final target = duration == null
        ? requested
        : Duration(
            milliseconds: requested.inMilliseconds
                .clamp(0, duration.inMilliseconds)
                .toInt(),
          );
    unawaited(player.seek(target));
  }

  void _initializePdf() {
    try {
      _pdfController = PdfControllerPinch(
        document: PdfDocument.openFile(widget.path),
      );
    } catch (error) {
      _error = 'This PDF could not be opened: $error';
    }
  }

  @override
  void dispose() {
    final video = _video;
    final audio = _audio;
    _videoControlsTimer?.cancel();
    _positionTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_savePlaybackPosition());
    if (_videoLandscape) {
      unawaited(SystemChrome.setPreferredOrientations(
        const [DeviceOrientation.portraitUp],
      ));
    }
    unawaited(_videoErrorSubscription?.cancel());
    if (video != null) unawaited(video.dispose());
    if (audio != null) unawaited(audio.dispose());
    _pdfController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) widget.onClose();
      },
      child: ColoredBox(
      color: const Color(0xFF080A0D),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: const SystemUiOverlayStyle(
          statusBarColor: Color(0xFF080A0D),
          statusBarIconBrightness: Brightness.light,
          systemNavigationBarColor: Color(0xFF080A0D),
          systemNavigationBarIconBrightness: Brightness.light,
        ),
        child: Material(
          color: Colors.transparent,
          child: SafeArea(
            child: Column(
          children: [
            if (widget.kind != 'video')
              SizedBox(
                height: 60,
                child: Row(
                children: [
                  IconButton(
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.arrow_back),
                    color: Colors.white,
                  ),
                  if (widget.kind == 'audio') ...[
                    const Spacer(),
                    IconButton(
                      onPressed: () => SharePlus.instance.share(
                        ShareParams(
                          files: [XFile(widget.path)],
                          subject: widget.title,
                        ),
                      ),
                      icon: const Icon(Icons.share_outlined),
                      color: Colors.white,
                    ),
                    IconButton(
                      onPressed: () => setState(() => _audioFavorite = !_audioFavorite),
                      icon: Icon(_audioFavorite ? Icons.star : Icons.star_border),
                      color: Colors.white,
                    ),
                    PopupMenuButton<String>(
                      iconColor: Colors.white,
                      onSelected: (action) async {
                        if (action == 'info') await _showMediaInfo();
                        if (action == 'delete') await _confirmDeleteMedia();
                        if (action.startsWith('speed:')) {
                          await _audio?.setSpeed(double.parse(action.substring(6)));
                        }
                      },
                      itemBuilder: (context) => const [
                        PopupMenuItem(value: 'speed:1', child: Text('Normal speed')),
                        PopupMenuItem(value: 'speed:1.5', child: Text('1.5× speed')),
                        PopupMenuItem(value: 'speed:2', child: Text('2× speed')),
                        PopupMenuDivider(),
                        PopupMenuItem(value: 'info', child: ListTile(
                          leading: Icon(Icons.info_outline), title: Text('Info'))),
                        PopupMenuItem(value: 'delete', child: ListTile(
                          leading: Icon(Icons.delete_outline), title: Text('Delete'))),
                      ],
                    ),
                  ] else ...[
                    Expanded(child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 18,
                        fontWeight: FontWeight.w600),
                    )),
                    if (widget.kind == 'image' || widget.kind == 'pdf') ...[
                      IconButton(
                        tooltip: 'Share',
                        onPressed: () => SharePlus.instance.share(ShareParams(
                          files: [XFile(widget.path)], subject: widget.title,
                        )),
                        icon: const Icon(Icons.share_outlined),
                        color: Colors.white,
                      ),
                      IconButton(
                        tooltip: _audioFavorite ? 'Remove from favorites' : 'Add to favorites',
                        onPressed: () => setState(() => _audioFavorite = !_audioFavorite),
                        icon: Icon(_audioFavorite ? Icons.star_rounded : Icons.star_outline_rounded),
                        color: _audioFavorite ? const Color(0xFFFFD66B) : Colors.white,
                      ),
                      PopupMenuButton<String>(
                        icon: const Icon(Icons.more_vert, color: Colors.white),
                        onSelected: (action) async {
                          if (action == 'share') {
                            await SharePlus.instance.share(ShareParams(
                              files: [XFile(widget.path)], subject: widget.title,
                            ));
                          } else if (action == 'info') {
                            await _showMediaInfo();
                          } else if (action == 'delete') {
                            await _confirmDeleteMedia();
                          }
                        },
                        itemBuilder: (context) => const [
                          PopupMenuItem(value: 'share', child: ListTile(leading: Icon(Icons.share_outlined), title: Text('Share'))),
                          PopupMenuItem(value: 'info', child: ListTile(leading: Icon(Icons.info_outline), title: Text('Info'))),
                          PopupMenuItem(value: 'delete', child: ListTile(leading: Icon(Icons.delete_outline), title: Text('Delete'))),
                        ],
                      ),
                    ]
                    else
                      IconButton(onPressed: widget.onClose,
                        icon: const Icon(Icons.close), color: Colors.white),
                  ],
                ],
                ),
              ),
            Expanded(child: _buildMedia()),
            ],
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildMedia() {
    if (widget.loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 200,
              child: LinearProgressIndicator(
                value: widget.loadingProgress,
                color: _heroCyan,
                backgroundColor: Colors.white12,
                minHeight: 4,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              widget.loadingProgress == null
                  ? (widget.kind == 'video' ? 'Preparing video…' : 'Preparing media…')
                  : '${widget.kind == 'video' ? 'Loading video' : 'Loading media'} · ${(widget.loadingProgress! * 100).round()}%',
              style: const TextStyle(color: Colors.white70),
            ),
          ],
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _error!,
            style: const TextStyle(color: Colors.white70, fontSize: 16),
          ),
        ),
      );
    }
    if (widget.kind == 'pdf') return _buildPdf();
    if (widget.kind == 'image') {
      return Center(
        child: PhotoView(
          imageProvider: FileImage(File(widget.path)),
          backgroundDecoration: const BoxDecoration(color: Color(0xFF080A0D)),
          minScale: PhotoViewComputedScale.contained,
          initialScale: PhotoViewComputedScale.contained,
          maxScale: PhotoViewComputedScale.covered * 3,
          errorBuilder: (context, error, stackTrace) => const Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'This image could not be opened.',
              style: TextStyle(color: Colors.white70, fontSize: 16),
            ),
          ),
        ),
      );
    }
    if (!_ready) {
      return const Center(child: CircularProgressIndicator(color: _heroCyan));
    }
    if (widget.kind == 'video') return _buildVideo();
    return _buildAudio();
  }

  Widget _buildPdf() {
    final controller = _pdfController;
    if (controller == null) {
      return const Center(child: CircularProgressIndicator(color: _heroCyan));
    }
    return Column(children: [
      Expanded(
        child: PdfViewPinch(
          controller: controller,
          backgroundDecoration: const BoxDecoration(color: Color(0xFF080A0D)),
          onPageChanged: (page) => setState(() => _pdfPage = page),
          onDocumentLoaded: (document) => setState(() => _pdfPageCount = document.pagesCount),
          onDocumentError: (error) => setState(() => _error = 'This PDF could not be opened: $error'),
        ),
      ),
      if (_pdfPageCount > 0)
        Padding(
          padding: const EdgeInsets.only(bottom: 12, top: 8),
          child: Text('$_pdfPage / $_pdfPageCount',
            style: const TextStyle(color: Colors.white70, fontSize: 14)),
        ),
    ]);
  }

  Widget _buildVideo() {
    final player = _video!;
    final videoController = _videoController!;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleVideoControls,
      child: StreamBuilder<Duration>(
        stream: player.stream.position,
        initialData: player.state.position,
        builder: (context, positionSnapshot) => StreamBuilder<Duration>(
          stream: player.stream.duration,
          initialData: player.state.duration,
          builder: (context, durationSnapshot) => StreamBuilder<bool>(
            stream: player.stream.playing,
            initialData: player.state.playing,
            builder: (context, playingSnapshot) {
              final position = positionSnapshot.data ?? Duration.zero;
              final duration = durationSnapshot.data ?? Duration.zero;
              final playing = playingSnapshot.data ?? false;
              final maxMilliseconds = duration.inMilliseconds > 0
                  ? duration.inMilliseconds.toDouble() : 1.0;
              return Stack(
          fit: StackFit.expand,
          alignment: Alignment.center,
          children: [
            mkv.Video(controller: videoController, controls: mkv.NoVideoControls),
            AnimatedOpacity(
              opacity: _videoControlsVisible ? 1 : 0,
              duration: const Duration(milliseconds: 250),
              child: IgnorePointer(
                ignoring: !_videoControlsVisible,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Align(
                      alignment: Alignment.topLeft,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(children: [
                          IconButton(onPressed: widget.onClose,
                            icon: const Icon(Icons.arrow_back), color: Colors.white),
                          Expanded(child: Text(widget.title, maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontSize: 16))),
                          PopupMenuButton<String>(
                            tooltip: 'More options',
                            iconColor: Colors.white,
                            onSelected: (action) async {
                              if (action == 'info') await _showMediaInfo();
                              if (action == 'delete') await _confirmDeleteMedia();
                              if (action.startsWith('speed:')) {
                                await player.setRate(double.parse(action.substring(6)));
                              }
                            },
                            itemBuilder: (context) => const [
                              PopupMenuItem(value: 'speed:0.5', child: Text('0.5× speed')),
                              PopupMenuItem(value: 'speed:0.75', child: Text('0.75× speed')),
                              PopupMenuItem(value: 'speed:1', child: Text('Normal speed')),
                              PopupMenuItem(value: 'speed:1.25', child: Text('1.25× speed')),
                              PopupMenuItem(value: 'speed:1.5', child: Text('1.5× speed')),
                              PopupMenuItem(value: 'speed:2', child: Text('2× speed')),
                              PopupMenuDivider(),
                              PopupMenuItem(value: 'info', child: ListTile(
                                leading: Icon(Icons.info_outline), title: Text('Info'))),
                              PopupMenuItem(value: 'delete', child: ListTile(
                                leading: Icon(Icons.delete_outline), title: Text('Delete'))),
                            ],
                          ),
                          IconButton(
                            onPressed: _toggleVideoOrientation,
                            tooltip: _videoLandscape ? 'Portrait' : 'Landscape',
                            icon: const Icon(Icons.screen_rotation_outlined),
                            color: Colors.white,
                          ),
                          IconButton(
                            tooltip: 'Share',
                            onPressed: () => SharePlus.instance.share(ShareParams(
                              files: [XFile(widget.path)], subject: widget.title,
                            )),
                            icon: const Icon(Icons.share_outlined),
                            color: Colors.white,
                          ),
                        ]),
                      ),
                    ),
                    Center(child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(onPressed: () => player.seek(
                          position - const Duration(seconds: 10) < Duration.zero
                            ? Duration.zero : position - const Duration(seconds: 10)),
                          icon: const Icon(Icons.replay_10), color: Colors.white, iconSize: 44),
                        const SizedBox(width: 26),
                        IconButton.filled(onPressed: () {
                          if (playing) { player.pause(); }
                          else { player.play(); _scheduleVideoControlsHide(); }
                        }, icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                          style: IconButton.styleFrom(backgroundColor: Colors.white,
                            foregroundColor: Colors.black), iconSize: 50),
                        const SizedBox(width: 26),
                        IconButton(onPressed: () => player.seek(
                          position + const Duration(seconds: 10) > duration
                            ? duration : position + const Duration(seconds: 10)),
                          icon: const Icon(Icons.forward_10), color: Colors.white, iconSize: 44),
                      ],
                    )),
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(20, 18, 20, 46),
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.transparent, Color(0xCC000000)],
                          ),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 4,
                                activeTrackColor: _heroCyan,
                                inactiveTrackColor: Colors.white24,
                                thumbColor: Colors.white,
                                overlayColor: _heroCyan.withValues(alpha: 0.18),
                              ),
                              child: Slider(
                                value: position.inMilliseconds.clamp(0, maxMilliseconds.toInt()).toDouble(),
                                max: maxMilliseconds,
                                onChanged: duration == Duration.zero
                                    ? null
                                    : (value) => player.seek(Duration(milliseconds: value.round())),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(_formatPlaybackTime(position),
                                  style: const TextStyle(color: Colors.white, fontSize: 13)),
                                Text('-${_formatPlaybackTime(duration - position)}',
                                  style: const TextStyle(color: Colors.white, fontSize: 13)),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildAudio() {
    final player = _audio!;
    final width = MediaQuery.sizeOf(context).width;
    final coverSize = (width - 72).clamp(190.0, 280.0).toDouble();
    return LayoutBuilder(builder: (context, constraints) {
      return SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 28),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(child: SizedBox.square(
                  dimension: coverSize,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0xFFD4F2E6),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: const Icon(Icons.music_note_rounded,
                      color: Color(0xFF285B4B), size: 112),
                  ),
                )),
                const SizedBox(height: 28),
                Text(widget.title, maxLines: 2, textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 22,
                    fontWeight: FontWeight.w600, height: 1.2)),
                const SizedBox(height: 6),
                const Text('Audio file', textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white60, fontSize: 14)),
                const SizedBox(height: 26),
                StreamBuilder<Duration>(
                  stream: player.positionStream,
                  initialData: Duration.zero,
                  builder: (context, snapshot) {
                    final position = snapshot.data ?? Duration.zero;
                    final duration = player.duration ?? Duration.zero;
                    final max = duration.inMilliseconds > 0
                        ? duration.inMilliseconds.toDouble() : 1.0;
                    return Column(children: [
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          activeTrackColor: const Color(0xFFA8DCC8),
                          inactiveTrackColor: Colors.white30,
                          thumbColor: const Color(0xFFA8DCC8),
                          overlayColor: const Color(0x33A8DCC8),
                        ),
                        child: Slider(
                          value: position.inMilliseconds.clamp(0, max.toInt()).toDouble(),
                          max: max,
                          onChanged: duration == Duration.zero ? null : (value) =>
                            player.seek(Duration(milliseconds: value.round())),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(_formatPlaybackTime(position),
                              style: const TextStyle(color: Colors.white70, fontSize: 13)),
                            Text(_formatPlaybackTime(duration),
                              style: const TextStyle(color: Colors.white70, fontSize: 13)),
                          ]),
                      ),
                    ]);
                  },
                ),
                const SizedBox(height: 16),
                StreamBuilder<PlayerState>(
                  stream: player.playerStateStream,
                  initialData: player.playerState,
                  builder: (context, snapshot) {
                    final playing = snapshot.data?.playing ?? false;
                    return Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        IconButton(
                          tooltip: 'Shuffle',
                          onPressed: () async {
                            _shuffleEnabled = !_shuffleEnabled;
                            await player.setShuffleModeEnabled(_shuffleEnabled);
                            if (mounted) setState(() {});
                          },
                          icon: const Icon(Icons.shuffle_rounded),
                          color: _shuffleEnabled ? const Color(0xFFA8DCC8) : Colors.white70,
                        ),
                        IconButton(
                          tooltip: 'Back 10 seconds',
                          onPressed: () => _seekAudioBy(const Duration(seconds: -10)),
                          icon: const Icon(Icons.replay_10_rounded),
                          color: Colors.white,
                          iconSize: 30,
                        ),
                        IconButton.filled(
                          onPressed: () => playing ? player.pause() : player.play(),
                          icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                          style: IconButton.styleFrom(
                            backgroundColor: const Color(0xFFA8DCC8),
                            foregroundColor: const Color(0xFF14251E),
                            shape: const CircleBorder(),
                          ),
                          iconSize: 46,
                        ),
                        IconButton(
                          tooltip: 'Forward 10 seconds',
                          onPressed: () => _seekAudioBy(const Duration(seconds: 10)),
                          icon: const Icon(Icons.forward_10_rounded),
                          color: Colors.white,
                          iconSize: 30,
                        ),
                        IconButton(
                          tooltip: _audioLoopMode == LoopMode.one ? 'Repeat off' : 'Repeat track',
                          onPressed: () async {
                            _audioLoopMode = _audioLoopMode == LoopMode.off ? LoopMode.one : LoopMode.off;
                            await player.setLoopMode(_audioLoopMode);
                            if (mounted) setState(() {});
                          },
                          icon: Icon(_audioLoopMode == LoopMode.one
                            ? Icons.repeat_one_rounded : Icons.repeat_rounded),
                          color: _audioLoopMode == LoopMode.one
                            ? const Color(0xFFA8DCC8) : Colors.white70,
                        ),
                      ]);
                  },
                ),
              ],
            ),
          ),
        ),
      );
    });
  }

  String _formatPlaybackTime(Duration duration) {
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    final hours = duration.inHours;
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}
