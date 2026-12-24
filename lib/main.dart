import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:archive/archive_io.dart';
import 'package:audio_service/audio_service.dart';
import 'package:cryptography/cryptography.dart' as crypto;
import 'package:flutter/foundation.dart' show compute, ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:file_picker/file_picker.dart';
import 'package:just_audio/just_audio.dart';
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
import 'media/remote_media_proxy.dart';
import 'media/temp_media_cleanup.dart';
import 'media/background_audio_session.dart';
import 'media/video_startup_trace.dart';
import 'protocols/vault_storage_provider.dart';
import 'screens/home_screen.dart';
import 'screens/search_screen.dart';
import 'screens/single_storage_screen.dart';
import 'widgets/rename_dialog.dart';
import 'services/safe_file_write.dart';

part 'operations/copy_move_service.dart';
part 'operations/archive_service.dart';
part 'operations/share_service.dart';
part 'operations/delete_service.dart';
part 'operations/rename_service.dart';
part 'screens/media_preview.dart';

const _appBackground = Color(0xFF12151C);
const _heroCyan = Color(0xFF00ACC1);
const _platformInfoChannel = MethodChannel('filespace/platform_info');
const _pdfTextChannel = MethodChannel('filespace/pdf_text');
const _transferServiceChannel = MethodChannel('filespace/transfer_service');
const _shareContentChannel = MethodChannel('filespace/share_content');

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

class _TransferCancellation {
  final Completer<void> _cancelled = Completer<void>();
  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  void throwIfCancelled() {
    if (isCancelled) throw StateError('Transfer cancelled.');
  }

  Stream<List<int>> bind(Stream<List<int>> source) {
    late StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    var finished = false;
    controller = StreamController<List<int>>(
      onListen: () {
        subscription = source.listen(
          (data) {
            if (!finished && !isCancelled) controller.add(data);
          },
          onError: (Object error, StackTrace stackTrace) {
            if (finished) return;
            finished = true;
            controller.addError(error, stackTrace);
            unawaited(controller.close());
          },
          onDone: () {
            if (finished) return;
            finished = true;
            unawaited(controller.close());
          },
        );
        whenCancelled.then((_) async {
          if (finished) return;
          finished = true;
          await subscription?.cancel();
          if (!controller.isClosed) {
            controller.addError(StateError('Transfer cancelled.'));
            await controller.close();
          }
        });
      },
      onCancel: () => subscription?.cancel(),
    );
    return controller.stream;
  }
}

class _PreviewPreparationState {
  const _PreviewPreparationState({
    this.loading = true,
    this.progress,
    this.path,
    this.error,
  });

  final bool loading;
  final double? progress;
  final String? path;
  final String? error;
}

enum _VaultCredentialDialogMode { setup, unlock, change }

class _VaultCredentialDialogResult {
  const _VaultCredentialDialogResult({
    this.currentCredential = '',
    required this.credentialType,
    required this.credential,
    required this.confirmation,
  });

  final String currentCredential;
  final String credentialType;
  final String credential;
  final String confirmation;
}

typedef _VaultCredentialSubmit =
    Future<String?> Function(_VaultCredentialDialogResult values);

class _VaultCredentialDialog extends StatefulWidget {
  const _VaultCredentialDialog({
    required this.mode,
    required this.onSubmit,
    this.currentCredentialType = 'password',
  });

  final _VaultCredentialDialogMode mode;
  final String currentCredentialType;
  final _VaultCredentialSubmit onSubmit;

  @override
  State<_VaultCredentialDialog> createState() => _VaultCredentialDialogState();
}

class _VaultCredentialDialogState extends State<_VaultCredentialDialog> {
  final _current = TextEditingController();
  final _credential = TextEditingController();
  final _confirmation = TextEditingController();
  late String _credentialType;
  String? _error;
  bool _busy = false;

  bool get _isSetup => widget.mode == _VaultCredentialDialogMode.setup;
  bool get _isUnlock => widget.mode == _VaultCredentialDialogMode.unlock;

  @override
  void initState() {
    super.initState();
    _credentialType = widget.currentCredentialType;
  }

  @override
  void dispose() {
    _current.dispose();
    _credential.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final error = await widget.onSubmit(
        _VaultCredentialDialogResult(
          currentCredential: _current.text,
          credentialType: _credentialType,
          credential: _credential.text,
          confirmation: _confirmation.text,
        ),
      );
      if (!mounted) return;
      if (error == null) {
        Navigator.of(context).pop(true);
      } else {
        setState(() => _error = error);
      }
    } catch (error) {
      if (mounted) setState(() => _error = _cleanVaultError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(
      _isSetup
          ? 'Set Vault Storage unlock method'
          : _isUnlock
          ? 'Unlock Vault Storage'
          : 'Change vault PIN or password',
    ),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.mode == _VaultCredentialDialogMode.change) ...[
          _credentialField(
            controller: _current,
            type: widget.currentCredentialType,
            label: 'Current ${_credentialLabel(widget.currentCredentialType)}',
            autofocus: true,
          ),
          const SizedBox(height: 12),
        ],
        if (!_isUnlock) ...[
          const Text('Choose how you want to unlock the vault.'),
          const SizedBox(height: 8),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'password', label: Text('Password')),
              ButtonSegment(value: 'pin', label: Text('PIN')),
            ],
            selected: {_credentialType},
            onSelectionChanged: (selection) =>
                setState(() => _credentialType = selection.first),
          ),
          const SizedBox(height: 8),
        ],
        _credentialField(
          controller: _credential,
          type: _credentialType,
          label: _isUnlock
              ? _credentialLabel(_credentialType)
              : 'New ${_credentialLabel(_credentialType)}',
          autofocus: _isUnlock,
        ),
        if (!_isUnlock) ...[
          _credentialField(
            controller: _confirmation,
            type: _credentialType,
            label: 'Confirm ${_credentialLabel(_credentialType).toLowerCase()}',
          ),
        ],
        const SizedBox(height: 12),
        const Text(
          'Vault files are not encrypted. Your PIN or password gates access within FileSpace.',
        ),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(
          _busy
              ? 'Please wait…'
              : _isSetup
              ? 'Create vault'
              : _isUnlock
              ? 'Unlock'
              : 'Change method',
        ),
      ),
    ],
  );

  String _credentialLabel(String type) => type == 'pin' ? 'PIN' : 'Password';

  Widget _credentialField({
    required TextEditingController controller,
    required String type,
    required String label,
    bool autofocus = false,
  }) => TextField(
    controller: controller,
    autofocus: autofocus,
    obscureText: true,
    keyboardType: type == 'pin'
        ? TextInputType.number
        : TextInputType.visiblePassword,
    inputFormatters: type == 'pin'
        ? [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(12),
          ]
        : const [],
    decoration: InputDecoration(
      labelText: label,
      helperText: type == 'pin' ? '6–12 digits' : 'At least 8 characters',
    ),
  );
}

String _cleanVaultError(Object error) => error.toString().replaceFirst(
  RegExp(r'^(Bad state|Invalid argument\(s\)):\s*'),
  '',
);

class _PdfSearchHit {
  const _PdfSearchHit({required this.page, required this.rectangles});

  final int page;
  final List<_PdfSearchRect> rectangles;
}

class _PdfSearchRect {
  const _PdfSearchRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.visualRotation = 0,
  });

  final double left;
  final double top;
  final double width;
  final double height;
  final int visualRotation;
}

_PdfSearchRect? _normalizePdfSearchRect(_PdfSearchRect rect) {
  if (!rect.left.isFinite ||
      !rect.top.isFinite ||
      !rect.width.isFinite ||
      !rect.height.isFinite ||
      rect.width <= 0 ||
      rect.height <= 0) {
    return null;
  }
  final left = rect.left.clamp(0.0, 1.0).toDouble();
  final top = rect.top.clamp(0.0, 1.0).toDouble();
  final right = (rect.left + rect.width).clamp(0.0, 1.0).toDouble();
  final bottom = (rect.top + rect.height).clamp(0.0, 1.0).toDouble();
  if (right <= left || bottom <= top) return null;
  return _PdfSearchRect(
    left: left,
    top: top,
    width: right - left,
    height: bottom - top,
    visualRotation: rect.visualRotation,
  );
}

class _RemoteShareHandle {
  _RemoteShareHandle(this.proxy);

  final RemoteMediaProxy proxy;
  Timer? expiry;
  int openReaders = 0;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await cleanupStaleMediaFiles();
  } catch (error) {
    debugPrint('FileSpace temporary media cleanup failed: $error');
  }
  mk.MediaKit.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(_systemUiStyle);
  await BackgroundAudioSession.instance.initialize();
  runApp(const FileSpaceApp());
}

class FileSpaceApp extends StatefulWidget {
  const FileSpaceApp({super.key});

  @override
  State<FileSpaceApp> createState() => _FileSpaceAppState();
}

class _FileSpaceAppState extends State<FileSpaceApp> {
  final GlobalKey<NavigatorState> _rootNavigatorKey =
      GlobalKey<NavigatorState>();
  final GlobalKey<ScaffoldMessengerState> _scaffoldMessengerKey =
      GlobalKey<ScaffoldMessengerState>();
  static const _sharedStorageRoot = '/storage/emulated/0';
  static const _savedEndpointsKey = 'filespace.native.remote-endpoints';
  static const _settingsKey = 'filespace.native.preferences';

  late final LocalStorageProvider _sharedStorage;
  late final LocalStorageProvider _rootStorage;
  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();
  final Map<String, StorageProvider> _remoteProviders = {};
  VaultStorageProvider? _vaultProvider;
  final Map<String, Map<String, dynamic>> _endpointConfigs = {};
  String? _previewTempPath;
  String? _previewSourcePath;
  String? _previewEndpointId;
  Map<String, dynamic> _mediaPreferences = const {
    'backgroundAudio': true,
    'rememberPosition': true,
  };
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
  String _vaultCredentialType = 'password';
  bool _vaultCredentialFlowActive = false;
  String? _operationLabel;
  String? _activeLongOperationKind;
  double? _operationProgress;
  OverlayEntry? _operationOverlayEntry;
  DateTime _lastProgressPaint = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _uiLagProbe;
  DateTime? _lastFgsUpdateAt;
  final ValueNotifier<PasteTransferStatus> _pasteTransferStatus =
      ValueNotifier<PasteTransferStatus>(const PasteTransferStatus());
  _TransferCancellation? _activePasteCancellation;
  _TransferCancellation? _activeTransferCancellation;
  Future<void> _longOperationTail = Future<void>.value();
  Completer<void>? _activePasteDone;
  bool _foregroundTransferServiceRunning = false;
  DateTime _lastForegroundTransferUpdate = DateTime.fromMillisecondsSinceEpoch(
    0,
  );
  StorageProvider? _clipboardSourceProvider;
  List<RemoteEntry> _clipboardEntries = const [];
  bool _clipboardMove = false;
  final ValueNotifier<int> _browserRefreshSignal = ValueNotifier<int>(0);
  final Map<String, _RemoteShareHandle> _remoteShareHandles = {};
  VoidCallback? _operationCancelAction;

  BuildContext get _uiContext =>
      _rootNavigatorKey.currentState?.overlay?.context ?? context;

  Future<void> _stageNativeTransfer(
    StorageProvider provider,
    List<RemoteEntry> entries,
    bool move,
  ) async {
    if (entries.isEmpty) return;
    final activeKind = _activeLongOperationKind;
    if (activeKind != null) {
      _scaffoldMessengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(
            '${_operationKindLabel(activeKind)} is in progress. Try again when it finishes.',
          ),
        ),
      );
      return;
    }
    setState(() {
      _clipboardSourceProvider = provider;
      _clipboardEntries = List<RemoteEntry>.unmodifiable(entries);
      _clipboardMove = move;
    });
    if (mounted) {
      _scaffoldMessengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(
            '${move ? 'Ready to move' : 'Copied'} ${entries.length} item${entries.length == 1 ? '' : 's'}. Open a destination and tap Paste.',
          ),
        ),
      );
    }
  }

  Future<bool> _pasteNativeClipboard(
    StorageProvider target,
    String destinationPath,
  ) {
    final activeCancellation = _activePasteCancellation;
    if (activeCancellation != null) {
      return _confirmActivePasteCancellation(
        activeCancellation,
      ).then((_) => false);
    }
    return _runExclusiveLongOperation(
      () => _pasteNativeClipboardActive(target, destinationPath),
    );
  }

  String _operationKindLabel(String kind) => switch (kind) {
    'move' => 'Move',
    'compression' => 'Compression',
    _ => 'Copy',
  };

  Future<bool> _pasteNativeClipboardActive(
    StorageProvider target,
    String destinationPath,
  ) async {
    final activeCancellation = _activePasteCancellation;
    if (activeCancellation != null) {
      await _confirmActivePasteCancellation(activeCancellation);
      return false;
    }
    final source = _clipboardSourceProvider;
    final entries = _clipboardEntries;
    if (source == null || entries.isEmpty) return false;
    if (target.id == 'local-internal' && !await _ensureStorageAccess()) {
      throw StateError(
        'Allow FileSpace to manage files in Android settings, then try again.',
      );
    }
    if (source.id == 'local-internal' && !await _ensureStorageAccess()) {
      throw StateError(
        'Allow FileSpace to manage files in Android settings, then try again.',
      );
    }
    final moving = _clipboardMove;
    _activeLongOperationKind = moving ? 'move' : 'copy';
    final cancellation = _TransferCancellation();
    final done = Completer<void>();
    _activePasteCancellation = cancellation;
    _activeTransferCancellation = cancellation;
    _activePasteDone = done;
    _pasteTransferStatus.value = PasteTransferStatus(
      active: true,
      isMove: moving,
    );
    final stopwatch = Stopwatch()..start();
    try {
      debugPrint('[PERF] Paste: starting _startForegroundTransferService');
      await _startForegroundTransferService(
        isMove: moving,
        fileName: entries.first.name,
        itemCount: entries.length,
      );
      debugPrint('[PERF] Paste: _startForegroundTransferService took ${stopwatch.elapsedMilliseconds}ms');

      debugPrint('[PERF] Paste: starting source.connect()');
      await source.connect();
      debugPrint('[PERF] Paste: source.connect() took ${stopwatch.elapsedMilliseconds}ms');

      debugPrint('[PERF] Paste: starting target.connect()');
      await target.connect();
      debugPrint('[PERF] Paste: target.connect() took ${stopwatch.elapsedMilliseconds}ms');

      cancellation.throwIfCancelled();
      await _runWithProgress(
        '${moving ? 'Moving' : 'Copying'} ${entries.length} item${entries.length == 1 ? '' : 's'}',
        (report) async {
          for (var index = 0; index < entries.length; index++) {
            cancellation.throwIfCancelled();
            final entry = entries[index];
            final normalizedSource = p.posix.normalize(entry.path);
            final normalizedDestination = p.posix.normalize(destinationPath);
            if (source.id == target.id &&
                entry.isDirectory &&
                (normalizedDestination == normalizedSource ||
                    p.posix.isWithin(
                      normalizedSource,
                      normalizedDestination,
                    ))) {
              throw StateError('A folder cannot be pasted inside itself.');
            }
            _updateForegroundTransferService(
              fileName: entry.name,
              progress: index / entries.length,
              itemIndex: index + 1,
              itemCount: entries.length,
              force: true,
            );
            await _transferBetweenProviders(
              source,
              entry.path,
              target,
              p.posix.join(destinationPath, entry.name),
              move: moving,
              cancellation: cancellation,
              onProgress: (value) {
                final overall = (index + value) / entries.length;
                report(overall);
                final now = DateTime.now();
                if (_lastFgsUpdateAt == null || now.difference(_lastFgsUpdateAt!).inMilliseconds >= 500) {
                  _lastFgsUpdateAt = now;
                  _updateForegroundTransferService(
                    fileName: entry.name,
                    progress: overall,
                    itemIndex: index + 1,
                    itemCount: entries.length,
                  );
                }
              },
            );
            cancellation.throwIfCancelled();
            if (moving && mounted) {
              setState(() {
                _clipboardEntries = _clipboardEntries
                    .where((pending) => pending.path != entry.path)
                    .toList(growable: false);
              });
            }
          }
        },
        showOverlay: false,
      );
      if (mounted) {
        setState(() {
          _clipboardSourceProvider = null;
          _clipboardEntries = const [];
          _clipboardMove = false;
        });
      }
      if (mounted) {
        _scaffoldMessengerKey.currentState?.showSnackBar(
          SnackBar(
            content: Text(
              '${moving ? 'Moved' : 'Pasted'} ${entries.length} item${entries.length == 1 ? '' : 's'}.',
            ),
          ),
        );
      }
      return false;
    } catch (error) {
      final cancelled =
          cancellation.isCancelled ||
          error.toString().toLowerCase().contains('transfer cancelled');
      if (mounted) {
        setState(() {
          _clipboardSourceProvider = null;
          _clipboardEntries = const [];
          _clipboardMove = false;
        });
        if (!cancelled) {
          _scaffoldMessengerKey.currentState?.showSnackBar(
            SnackBar(content: Text('Paste failed: $error')),
          );
        }
      }
      return false;
    } finally {
      await _stopForegroundTransferService();
      _pasteTransferStatus.value = const PasteTransferStatus();
      if (identical(_activeTransferCancellation, cancellation)) {
        _activeTransferCancellation = null;
      }
      if (identical(_activePasteCancellation, cancellation)) {
        _activePasteCancellation = null;
        _activePasteDone = null;
      }
      if (!done.isCompleted) done.complete();
      if (_activePasteCancellation == null) _activeLongOperationKind = null;
    }
  }

  Future<void> _confirmActivePasteCancellation(
    _TransferCancellation cancellation,
  ) async {
    final isMove = _pasteTransferStatus.value.isMove;
    final done = _activePasteDone;
    if (done == null || cancellation.isCancelled) return;
    BuildContext? dialogContext;
    var dialogAnswered = false;
    final dialogReady = Completer<void>();
    final dialogFuture = showDialog<bool>(
      context: _uiContext,
      barrierDismissible: false,
      builder: (context) {
        dialogContext = context;
        if (!dialogReady.isCompleted) dialogReady.complete();
        return AlertDialog(
          title: Text(isMove ? 'Cancel move?' : 'Cancel copy?'),
          content: Text(
            isMove
                ? 'Partial copied files will be cleaned up. Items not yet moved will stay in the source.'
                : 'Any partially copied files will be cleaned up.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(isMove ? 'Keep Moving' : 'Keep Copying'),
            ),
            FilledButton.tonal(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(isMove ? 'Cancel Move' : 'Cancel Copy'),
            ),
          ],
        );
      },
    );
    dialogFuture.then((_) => dialogAnswered = true);
    final transferFinished = done.future.then<bool?>((_) async {
      await dialogReady.future;
      final context = dialogContext;
      if (!dialogAnswered && context != null && context.mounted) {
        Navigator.of(context).pop(false);
      }
      return null;
    });
    final confirmed = await Future.any<bool?>([dialogFuture, transferFinished]);
    if (confirmed == true &&
        identical(_activePasteCancellation, cancellation) &&
        !cancellation.isCancelled) {
      cancellation.cancel();
      await done.future;
    }
  }

  @override
  void initState() {
    super.initState();
    assert(() {
      final clock = Stopwatch()..start();
      var previous = clock.elapsedMilliseconds;
      _uiLagProbe = Timer.periodic(const Duration(milliseconds: 250), (_) {
        final now = clock.elapsedMilliseconds;
        final delay = now - previous - 250;
        previous = now;
        if (_activeTransferCancellation != null && delay >= 500) {
          debugPrint('[PERF] UI event-loop delay ${delay}ms during transfer');
        }
      });
      return true;
    }());
    _transferServiceChannel.setMethodCallHandler(_handleTransferServiceCall);
    _shareContentChannel.setMethodCallHandler(_handleShareContentCall);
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

  Future<Object?> _handleTransferServiceCall(MethodCall call) async {
    if (call.method == 'cancelTransfer') {
      (_activeTransferCancellation ?? _activePasteCancellation)?.cancel();
      return true;
    }
    return null;
  }

  Future<Object?> _handleShareContentCall(MethodCall call) async {
    final token = (call.arguments as Map?)?['token']?.toString();
    if (token == null) return false;
    final handle = _remoteShareHandles[token];
    if (handle == null) return false;
    switch (call.method) {
      case 'remoteShareOpened':
        handle.expiry?.cancel();
        handle.openReaders++;
        return true;
      case 'remoteShareClosed':
        handle.openReaders = math.max(0, handle.openReaders - 1).toInt();
        if (handle.openReaders == 0) {
          _scheduleRemoteShareExpiry(token, const Duration(minutes: 2));
        }
        return true;
      default:
        return false;
    }
  }

  void _scheduleRemoteShareExpiry(String token, Duration delay) {
    final handle = _remoteShareHandles[token];
    if (handle == null) return;
    handle.expiry?.cancel();
    handle.expiry = Timer(delay, () => unawaited(_closeRemoteShare(token)));
  }

  Future<void> _closeRemoteShare(String token) async {
    final handle = _remoteShareHandles.remove(token);
    if (handle == null) return;
    handle.expiry?.cancel();
    try {
      await _shareContentChannel.invokeMethod<void>('releaseRemote', {
        'tokens': [token],
      });
    } catch (_) {
      // The provider process may already have been reclaimed by Android.
    }
    await handle.proxy.close();
  }

  Future<void> _startForegroundTransferService({
    required bool isMove,
    required String fileName,
    required int itemCount,
  }) async {
    await _startForegroundOperationService(
      operation: isMove ? 'Moving' : 'Copying',
      fileName: fileName,
      itemCount: itemCount,
    );
  }

  Future<void> _startForegroundOperationService({
    required String operation,
    required String fileName,
    required int itemCount,
  }) async {
    if (!Platform.isAndroid) return;
    unawaited(() async {
      try {
        final notificationStatus = await Permission.notification.status;
        if (!notificationStatus.isGranted &&
            !notificationStatus.isPermanentlyDenied) {
          await Permission.notification.request();
        }
      } catch (_) {
        // Denied or unavailable notification permission must not block a transfer.
      }
    }());
    try {
      final started =
          await _transferServiceChannel.invokeMethod<bool>('start', {
            'operation': operation,
            'fileName': fileName,
            'itemCount': itemCount,
          }) ??
          false;
      _foregroundTransferServiceRunning = started;
    } catch (error) {
      _foregroundTransferServiceRunning = false;
      debugPrint('FileSpace transfer service could not start: $error');
    }
  }

  void _updateForegroundTransferService({
    required String fileName,
    required double progress,
    required int itemIndex,
    required int itemCount,
    bool force = false,
  }) {
    if (!_foregroundTransferServiceRunning) return;
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastForegroundTransferUpdate).inMilliseconds < 250) {
      return;
    }
    _lastForegroundTransferUpdate = now;
    unawaited(
      _transferServiceChannel
          .invokeMethod<void>('update', {
            'fileName': fileName,
            'progress': progress.clamp(0.0, 1.0),
            'itemIndex': itemIndex,
            'itemCount': itemCount,
          })
          .catchError((Object error) {
            debugPrint('FileSpace transfer progress update failed: $error');
          }),
    );
  }

  Future<void> _stopForegroundTransferService() async {
    if (!_foregroundTransferServiceRunning || !Platform.isAndroid) return;
    _foregroundTransferServiceRunning = false;
    try {
      await _transferServiceChannel.invokeMethod<void>('stop');
    } catch (error) {
      debugPrint('FileSpace transfer service could not stop cleanly: $error');
    }
  }

  Future<T> _runForegroundTransfer<T>({
    required bool isMove,
    required String fileName,
    required int itemCount,
    required Future<T> Function(
      _TransferCancellation cancellation,
      void Function(String fileName, double progress, int itemIndex) update,
    )
    action,
  }) => _runExclusiveLongOperation(() async {
    final cancellation = _TransferCancellation();
    _activeTransferCancellation = cancellation;
    await _startForegroundTransferService(
      isMove: isMove,
      fileName: fileName,
      itemCount: itemCount,
    );
    try {
      return await action(cancellation, (name, progress, itemIndex) {
        cancellation.throwIfCancelled();
        _updateForegroundTransferService(
          fileName: name,
          progress: progress,
          itemIndex: itemIndex,
          itemCount: itemCount,
        );
      });
    } finally {
      await _stopForegroundTransferService();
      if (identical(_activeTransferCancellation, cancellation)) {
        _activeTransferCancellation = null;
      }
    }
  });

  Future<T> _runExclusiveLongOperation<T>(
    Future<T> Function() operation,
  ) async {
    final previous = _longOperationTail;
    final finished = Completer<void>();
    _longOperationTail = finished.future;
    await previous;
    try {
      return await operation();
    } finally {
      if (!finished.isCompleted) finished.complete();
    }
  }

  @override
  void dispose() {
    _uiLagProbe?.cancel();
    _browserRefreshSignal.dispose();
    _pasteTransferStatus.dispose();
    for (final token in _remoteShareHandles.keys.toList()) {
      unawaited(_closeRemoteShare(token));
    }
    _operationOverlayEntry?.remove();
    _operationOverlayEntry?.dispose();
    _operationOverlayEntry = null;
    super.dispose();
  }

  List<StorageProvider> get _availableProviders => [
    _sharedStorage,
    _rootStorage,
    ..._remoteProviders.values,
    if (_vaultEnabled) (_vaultProvider ??= VaultStorageProvider()),
  ];

  Future<void> _loadNativeState() async {
    try {
      final savedSettings = await _secureStorage.read(key: _settingsKey);
      if (savedSettings != null) {
        _appSettings = {
          ..._appSettings,
          ...Map<String, dynamic>.from(jsonDecode(savedSettings) as Map),
          'theme': 'dark',
        };
        _mediaPreferences = {
          'backgroundAudio': _appSettings['backgroundAudio'] != false,
          'rememberPosition': _appSettings['rememberPosition'] != false,
        };
      }
      _vaultEnabled =
          await _secureStorage.read(key: 'filespace.vault.enabled') == 'true';
      final vault = _vaultProvider ??= VaultStorageProvider();
      _vaultConfigured = await vault.isConfigured;
      if (_vaultConfigured) {
        try {
          _vaultCredentialType = await vault.credentialType;
        } catch (_) {
          _vaultCredentialType = 'password';
        }
      }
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
    _appSettings['theme'] = 'dark';
    _mediaPreferences = {
      'backgroundAudio': _appSettings['backgroundAudio'] != false,
      'rememberPosition': _appSettings['rememberPosition'] != false,
    };
    await _secureStorage.write(
      key: _settingsKey,
      value: jsonEncode(_appSettings),
    );
    if (mounted) setState(() {});
  }

  Future<void> _setVaultEnabled(bool enabled) async {
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (enabled) {
      if (!await vault.isConfigured) {
        await _handleVaultPasswordAction();
        return;
      }
      await _secureStorage.write(key: 'filespace.vault.enabled', value: 'true');
      _vaultEnabled = true;
      _vaultConfigured = true;
      if (mounted) setState(() {});
      return;
    }

    if (_vaultCredentialFlowActive) return;
    _vaultCredentialFlowActive = true;
    try {
      final authenticated = await _authenticateVaultForDisable(vault);
      if (!authenticated) return;
      if (_previewEndpointId == 'local-vault') {
        await _closeImagePreview();
      }
      await _secureStorage.write(
        key: 'filespace.vault.enabled',
        value: 'false',
      );
      vault.lock();
      _vaultEnabled = false;
      _vaultConfigured = await vault.isConfigured;
      if (mounted) setState(() {});
    } finally {
      _vaultCredentialFlowActive = false;
    }
  }

  Future<bool> _authenticateVaultForDisable(VaultStorageProvider vault) async {
    if (!mounted) return false;
    final credentialType = await vault.credentialType;
    if (!mounted) return false;
    return await showDialog<bool>(
          context: _uiContext,
          builder: (_) => _VaultCredentialDialog(
            mode: _VaultCredentialDialogMode.unlock,
            currentCredentialType: credentialType,
            onSubmit: (values) async {
              try {
                await vault.unlock(
                  values.credential,
                  credentialType: values.credentialType,
                );
                _vaultCredentialType = await vault.credentialType;
                if (mounted) setState(() {});
                return null;
              } catch (error) {
                return _cleanVaultError(error);
              }
            },
          ),
        ) ??
        false;
  }

  Future<void> _deleteVaultContents() async {
    if (_vaultCredentialFlowActive) return;
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (!vault.isUnlocked || !mounted) return;
    final confirmed = await showDialog<bool>(
      context: _uiContext,
      builder: (context) => AlertDialog(
        title: const Text('Delete all vault contents?'),
        content: const Text(
          'This permanently deletes every file and folder in Vault Storage. This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _vaultCredentialFlowActive = true;
    try {
      final authenticated = await _authenticateVaultForDisable(vault);
      if (!authenticated) return;
      await vault.deleteAllContents();
      if (mounted) setState(() {});
    } finally {
      _vaultCredentialFlowActive = false;
    }
  }

  Future<bool> _unlockVaultFromExplorer() async {
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (vault.isUnlocked) return true;
    await _handleVaultPasswordAction();
    return vault.isUnlocked;
  }

  Future<void> _handleVaultPasswordAction() async {
    if (_vaultCredentialFlowActive) return;
    _vaultCredentialFlowActive = true;
    try {
      await _handleVaultPasswordActionImpl();
    } finally {
      _vaultCredentialFlowActive = false;
    }
  }

  Future<void> _handleVaultPasswordActionImpl() async {
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (vault.isUnlocked) {
      if (_previewEndpointId == 'local-vault') await _closeImagePreview();
      vault.lock();
      if (mounted) setState(() {});
      return;
    }
    final configured = await vault.isConfigured;
    final creating = !configured;
    if (!mounted) return;
    await showDialog<bool>(
      context: _uiContext,
      builder: (_) => _VaultCredentialDialog(
        mode: creating
            ? _VaultCredentialDialogMode.setup
            : _VaultCredentialDialogMode.unlock,
        currentCredentialType: _vaultCredentialType,
        onSubmit: (values) async {
          try {
            if (creating) {
              _validateVaultCredential(
                values.credential,
                values.confirmation,
                values.credentialType,
              );
              await vault.create(
                values.credential,
                credentialType: values.credentialType,
              );
              await _secureStorage.write(
                key: 'filespace.vault.enabled',
                value: 'true',
              );
              _vaultEnabled = true;
            } else {
              await vault.unlock(
                values.credential,
                credentialType: values.credentialType,
              );
            }
            _vaultConfigured = await vault.isConfigured;
            _vaultCredentialType = await vault.credentialType;
            if (mounted) setState(() {});
            return null;
          } catch (error) {
            return _cleanVaultError(error);
          }
        },
      ),
    );
  }

  void _validateVaultCredential(
    String credential,
    String confirmation,
    String type,
  ) {
    final valid = type == 'pin'
        ? RegExp(r'^\d{6,12}$').hasMatch(credential)
        : credential.length >= 8;
    if (!valid) {
      throw StateError(
        type == 'pin'
            ? 'Use a PIN with 6 to 12 digits.'
            : 'Use a password with at least 8 characters.',
      );
    }
    if (credential != confirmation) {
      throw StateError(
        type == 'pin'
            ? 'The PINs do not match.'
            : 'The passwords do not match.',
      );
    }
  }

  Future<void> _changeVaultCredential() async {
    if (_vaultCredentialFlowActive) return;
    _vaultCredentialFlowActive = true;
    try {
      await _changeVaultCredentialImpl();
    } finally {
      _vaultCredentialFlowActive = false;
    }
  }

  Future<void> _changeVaultCredentialImpl() async {
    final vault = _vaultProvider ??= VaultStorageProvider();
    if (!vault.isUnlocked || !mounted) return;
    final credentialType = await vault.credentialType;
    if (!mounted) return;
    await showDialog<bool>(
      context: _uiContext,
      builder: (_) => _VaultCredentialDialog(
        mode: _VaultCredentialDialogMode.change,
        currentCredentialType: credentialType,
        onSubmit: (values) async {
          try {
            _validateVaultCredential(
              values.credential,
              values.confirmation,
              values.credentialType,
            );
            await vault.changeCredential(
              currentCredential: values.currentCredential,
              newCredential: values.credential,
              newCredentialType: values.credentialType,
            );
            _vaultCredentialType = await vault.credentialType;
            if (mounted) setState(() {});
            return null;
          } catch (error) {
            return _cleanVaultError(error);
          }
        },
      ),
    );
  }

  Future<void> _showAppPermissions() async {
    final storage = await Permission.manageExternalStorage.status;
    final network = await Permission.accessLocalNetwork.status;
    if (!mounted) return;
    await showDialog<void>(
      context: _uiContext,
      builder: (dialogContext) => AlertDialog(
        title: const Text('FileSpace permissions'),
        content: Text(
          'File access: ${storage.isGranted ? 'Granted' : 'Not granted'}\nLocal network: ${network.isGranted ? 'Granted' : 'System managed'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              openAppSettings();
            },
            child: const Text('Open settings'),
          ),
        ],
      ),
    );
  }

  Future<Map<String, dynamic>> _searchFiles(
    String query,
    String category,
    Set<String> storageIds,
    void Function(Map<String, dynamic> event) onEvent,
  ) async {
    final endpoints = <Map<String, dynamic>>[];
    for (final provider in _availableProviders) {
      if (storageIds.isNotEmpty && !storageIds.contains(provider.id)) continue;
      if (provider.id == 'local-root') {
        endpoints.add({'root': true});
      } else if (provider.id == 'local-internal') {
        endpoints.add({'root': false});
      } else {
        endpoints.add({
          'endpoint':
              _endpointConfigs[provider.id] ??
              {
                'id': provider.id,
                'name': provider.label,
                'protocol': provider.id == 'local-vault'
                    ? 'VAULT'
                    : provider.id.split('-').first.toUpperCase(),
                'mountPath': '/',
              },
        });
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
    final navigator = _rootNavigatorKey.currentState;
    if (navigator == null) {
      _scaffoldMessengerKey.currentState?.showSnackBar(
        const SnackBar(
          content: Text('Search is not ready yet. Please try again.'),
        ),
      );
      return;
    }
    navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => SearchScreen(
          initialCategory: category,
          storages: {
            for (final provider in _availableProviders) provider.id: provider.label,
          },
          onSearch: _searchFiles,
          onOpenResult: _openSearchResult,
        ),
      ),
    );
  }

  Future<void> _openSearchResult(Map<String, dynamic> result) async {
    final id = result['endpointId']?.toString() ?? 'local-internal';
    final provider = _availableProviders
        .where((item) => item.id == id)
        .firstOrNull;
    if (provider == null) return;
    final isDirectory = result['type'] == 'folder';
    final entry = RemoteEntry(
      name:
          result['name']?.toString() ??
          p.posix.basename(result['path']?.toString() ?? ''),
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
    _rootNavigatorKey.currentState?.push(
      MaterialPageRoute<void>(
        builder: (_) => SingleStorageScreen(
          provider: provider,
          initialPath: entry.path,
          endpointConfig: _endpointConfigs[id],
          showHiddenFiles: _appSettings['showHidden'] == true,
          sortBy: _appSettings['sortBy'] as String? ?? 'name',
          listLayout: _appSettings['layout'] as String? ?? 'list',
          onOpenFile: _openEntry,
          onEntryAction: _handleNativeEntryAction,
          canPaste: _clipboardEntries.isNotEmpty,
          pasteTransferStatus: _pasteTransferStatus,
          onStageTransfer: _stageNativeTransfer,
          onPaste: _pasteNativeClipboard,
          onBatchAction: _handleBatchNativeEntryAction,
          refreshSignal: _browserRefreshSignal,
        ),
      ),
    );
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
    Future<void> Function(void Function(double progress) report) operation, {
    bool showOverlay = true,
    VoidCallback? onCancel,
  }) async {
    final stopwatch = Stopwatch()..start();
    if (mounted && showOverlay) {
      _operationLabel = label;
      _operationProgress = null;
      _operationCancelAction = onCancel;
      _showOperationOverlay();
    }
    try {
      await operation((progress) {
        final now = DateTime.now();
        final normalized = progress.clamp(0.0, 1.0).toDouble();
        if (mounted &&
            (normalized >= 1 ||
                now.difference(_lastProgressPaint).inMilliseconds >= 200)) {
          _lastProgressPaint = now;
          if (showOverlay) {
            _operationProgress = normalized;
            _operationOverlayEntry?.markNeedsBuild();
          } else if (_activePasteCancellation != null) {
            _pasteTransferStatus.value = PasteTransferStatus(
              active: true,
              isMove: _clipboardMove,
              progress: normalized,
            );
          }
        }
      });
    } finally {
      // Keep fast local operations visible long enough to register, rather
      // than inserting and removing the indicator in the same rendered frame.
      const minimumVisible = Duration(milliseconds: 220);
      final remaining = minimumVisible - stopwatch.elapsed;
      if (remaining > Duration.zero) await Future<void>.delayed(remaining);
      if (mounted && showOverlay) {
        _operationLabel = null;
        _operationProgress = null;
        _operationCancelAction = null;
      }
      if (showOverlay) {
        _operationOverlayEntry?.remove();
        _operationOverlayEntry?.dispose();
        _operationOverlayEntry = null;
      }
    }
  }

  void _showOperationOverlay() {
    final overlay = _rootNavigatorKey.currentState?.overlay;
    if (overlay == null) return;
    _operationOverlayEntry?.remove();
    _operationOverlayEntry?.dispose();
    _operationOverlayEntry = OverlayEntry(
      builder: (overlayContext) {
        final label = _operationLabel;
        final cancelAction = _operationCancelAction;
        if (label == null) return const SizedBox.shrink();
        final topInset = MediaQuery.maybeOf(overlayContext)?.padding.top ?? 0;
        final accentColor = switch (_appSettings['accent']) {
          'blue' => const Color(0xFF2196F3),
          'purple' => const Color(0xFF9C27B0),
          'green' => const Color(0xFF4CAF50),
          'orange' => const Color(0xFFFF9800),
          _ => _heroCyan,
        };
        return Positioned(
          top: topInset + 8,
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
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (cancelAction != null)
                        TextButton(
                          onPressed: cancelAction,
                          style: TextButton.styleFrom(
                            foregroundColor: const Color(0xFF67E8F9),
                            minimumSize: Size.zero,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('Cancel'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  LinearProgressIndicator(
                    value: _operationProgress,
                    minHeight: 4,
                    color: accentColor,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
    overlay.insert(_operationOverlayEntry!);
  }

  Future<void> _addCloudFolder() async {
    final selected = await AndroidSafStorageProvider.pickFolder();
    if (selected == null) return;
    final id = 'cloud-${DateTime.now().microsecondsSinceEpoch}';
    await _addRemoteEndpoint(
      {
        'id': id,
        'name': selected['name'] ?? 'Cloud Folder',
        'protocol': 'CLOUD',
        'host': selected['authority'] ?? 'document-provider',
        'port': 0,
        'treeUri': selected['treeUri'],
        'rootDocumentId': selected['rootDocumentId'],
        'mountPath': '/',
      },
      '',
      '',
    );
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
    _endpointConfigs[config['id'] as String] = Map<String, dynamic>.from(
      config,
    );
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
                  context: _uiContext,
                  builder: (dialogContext) => AlertDialog(
                    title: const Text('Delete item?'),
                    content: Text(
                      'Delete “${entry.name}”${entry.isDirectory ? ' and its contents' : ''}?',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogContext, false),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(dialogContext, true),
                        child: const Text('Delete'),
                      ),
                    ],
                  ),
                );
          if (confirmed == true) {
            if (provider.id == 'local-internal' &&
                !await _ensureStorageAccess()) {
              throw StateError(
                'Allow FileSpace to manage files in Android settings, then try again.',
              );
            }
            await _runWithProgress(
              'Deleting ${entry.name}',
              (report) => _deleteWithProgress(
                provider,
                entry.path,
                recursive: true,
                onProgress: report,
              ),
            );
          }
        case 'rename':
          final name = await showDialog<String>(
            context: _uiContext,
            builder: (_) => RenameDialog(initialName: entry.name),
          );
          if (name != null && name.isNotEmpty && name != entry.name) {
            if (provider.id == 'local-internal' &&
                !await _ensureStorageAccess()) {
              throw StateError(
                'Allow FileSpace to manage files in Android settings, then try again.',
              );
            }
            await _renameStorageEntry(provider,
              entry.path,
              p.posix.join(p.posix.dirname(entry.path), name),
            );
          }
        case 'share':
          await _shareFiles(
            provider,
            [entry.path],
            [entry.name],
            [entry.isDirectory],
            knownSizes: [entry.sizeBytes],
          );
        case 'export':
          await _exportFiles(provider, [entry.path], [entry.name], [
            entry.isDirectory,
          ]);
        case 'compress':
          await _compressToProvider(
            provider,
            [entry.path],
            [entry.name],
            [entry.isDirectory],
            p.posix.dirname(entry.path),
            '${p.basenameWithoutExtension(entry.name)}.zip',
          );
        case 'extract':
          await _extractZip(
            provider,
            entry.path,
            p.posix.dirname(entry.path),
            entry.name,
          );
        case 'info':
          await _showNativeEntryInfo(provider, entry);
        case 'copy' || 'move':
          await _stageNativeTransfer(provider, [entry], action == 'move');
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) {
        _scaffoldMessengerKey.currentState?.showSnackBar(
          SnackBar(content: Text('Could not $action ${entry.name}: $error')),
        );
      }
    }
  }

  Future<void> _handleBatchNativeEntryAction(
    StorageProvider provider,
    List<RemoteEntry> entries,
    String action,
  ) async {
    if (entries.isEmpty) return;
    if (action != 'delete') return;
    try {
      final confirmed = _appSettings['confirmDelete'] == false
          ? true
          : await showDialog<bool>(
              context: _uiContext,
              builder: (dialogContext) => AlertDialog(
                title: Text('Delete ${entries.length} selected items?'),
                content: const Text('This action cannot be undone.'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(dialogContext, true),
                    child: const Text('Delete'),
                  ),
                ],
              ),
            );
      if (confirmed != true) return;
      if (provider.id == 'local-internal' && !await _ensureStorageAccess()) {
        throw StateError(
          'Allow FileSpace to manage files in Android settings, then try again.',
        );
      }
      await _runWithProgress(
        'Deleting ${entries.length} selected item${entries.length == 1 ? '' : 's'}',
        (report) async {
          for (var index = 0; index < entries.length; index++) {
            final entry = entries[index];
            await _deleteWithProgress(
              provider,
              entry.path,
              recursive: true,
              onProgress: (value) => report((index + value) / entries.length),
            );
          }
        },
      );
    } catch (error) {
      if (mounted) {
        _scaffoldMessengerKey.currentState?.showSnackBar(
          SnackBar(content: Text('Could not delete selected items: $error')),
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
    final endpoint = _endpointConfigs[provider.id] ?? const <String, dynamic>{};
    final protocol =
        (endpoint['protocol']?.toString() ?? provider.id.split('-').first)
            .toLowerCase();
    final host = endpoint['host']?.toString() ?? '';
    final port = (endpoint['port'] as num?)?.toInt() ?? 0;
    final uri = host.isEmpty
        ? '$protocol://${entry.path}'
        : '$protocol://$host${port == 0 ? '' : ':$port'}${entry.path}';
    final folderSizeFuture = entry.isDirectory
        ? Future<int>.delayed(
            Duration.zero,
            () => calculateStorageFolderSize(provider, entry.path),
          )
        : null;
    await showDialog<void>(
      context: _uiContext,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF1B202B),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: Color(0xFF344052)),
        ),
        title: const Text('Properties & Protocol Metadata'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                entry.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                entry.isDirectory
                    ? 'Directory Container'
                    : 'Data / Binary File',
                style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
              ),
              const Divider(height: 20, color: Color(0xFF344052)),
              if (folderSizeFuture == null)
                _nativeInfoRow('Size', formatSize(entry.sizeBytes))
              else
                FutureBuilder<int>(
                  future: folderSizeFuture,
                  builder: (context, snapshot) => _nativeInfoRow(
                    'Size',
                    snapshot.hasError
                        ? 'Could not calculate'
                        : snapshot.hasData
                        ? formatSize(snapshot.data!)
                        : 'Calculating…',
                  ),
                ),
              _nativeInfoRow(
                'Storage Node',
                '${provider.label} (${endpoint['dialect'] ?? endpoint['protocol'] ?? 'LOCAL'})',
              ),
              _nativeInfoRow('Path', uri, valueColor: const Color(0xFF67E8F9)),
              _nativeInfoRow(
                'Modified',
                entry.modified?.toLocal().toString() ?? 'Unavailable',
              ),
              _nativeInfoRow(
                'Permissions',
                entry.permissions?.toString() ?? 'Not provided',
                valueColor: const Color(0xFF34D399),
              ),
              _nativeInfoRow(
                'Transport',
                provider.id.startsWith('local-')
                    ? 'On device'
                    : (endpoint['encryption'] == true
                          ? 'Encrypted connection'
                          : 'Connection security unknown'),
              ),
              _nativeInfoRow(
                'SHA-256',
                'Not calculated',
                valueColor: const Color(0xFF64748B),
              ),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: uri));
              if (!mounted) return;
              _scaffoldMessengerKey.currentState?.showSnackBar(
                const SnackBar(content: Text('Protocol URI copied')),
              );
            },
            icon: const Icon(Icons.copy_rounded, size: 18),
            label: const Text('Copy Protocol URI'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _nativeInfoRow(String label, String value, {Color? valueColor}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 105,
              child: Text(
                label,
                style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
              ),
            ),
            Expanded(
              child: SelectableText(
                value,
                style: TextStyle(
                  color: valueColor ?? Colors.white,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
      );

  Future<StorageProvider> _bridgeProvider(Map<String, dynamic> request) async {
    final id = request['root'] == true
        ? 'local-root'
        : ((request['endpoint'] as Map?)?['id']?.toString() ??
              'local-internal');
    if (id == 'local-internal' && !await _ensureStorageAccess()) {
      throw StateError(
        'Allow FileSpace to manage files in Android settings, then try again.',
      );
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
      'id': entry.path,
      'name': entry.name,
      'path': entry.path,
      'type': entry.isDirectory ? 'folder' : 'file',
      'size': entry.sizeBytes,
      'modified': entry.modified?.toIso8601String(),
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
          'enabled':
              await _secureStorage.read(key: 'filespace.vault.enabled') ==
              'true',
          'configured': await provider.isConfigured,
          'unlocked': provider.isUnlocked,
          'credentialType': await provider.credentialType,
        };
      case 'getVaultUsage':
        final provider = _vaultProvider ??= VaultStorageProvider();
        return {'usedBytes': await provider.getUsedBytes()};
      case 'setVaultEnabled':
        final enabled = request['enabled'] == true;
        if (enabled) {
          final provider = _vaultProvider ??= VaultStorageProvider();
          if (!await provider.isConfigured) {
            throw StateError(
              'Set a vault PIN or password before enabling the vault.',
            );
          }
        }
        await _secureStorage.write(
          key: 'filespace.vault.enabled',
          value: enabled ? 'true' : 'false',
        );
        if (!enabled) {
          if (_previewEndpointId == 'local-vault') await _closeImagePreview();
          _vaultProvider?.lock();
        }
        return {'enabled': enabled};
      case 'setVaultPassword':
        final provider = _vaultProvider ??= VaultStorageProvider();
        if (await provider.isConfigured) {
          throw StateError(
            'A vault credential is already set. Enter it to unlock the vault.',
          );
        }
        await provider.create(
          request['credential']?.toString() ??
              request['password']?.toString() ??
              '',
          credentialType: request['credentialType']?.toString() ?? 'password',
        );
        await _secureStorage.write(
          key: 'filespace.vault.enabled',
          value: 'true',
        );
        return {'enabled': true, 'configured': true};
      case 'unlockVault':
        final provider = _vaultProvider ??= VaultStorageProvider();
        await provider.unlock(
          request['credential']?.toString() ??
              request['password']?.toString() ??
              '',
          credentialType: request['credentialType']?.toString(),
        );
        return {'unlocked': true};
      case 'lockVault':
        if (_previewEndpointId == 'local-vault') await _closeImagePreview();
        _vaultProvider?.lock();
        return {'unlocked': false};
      case 'listDirectory':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(
          provider,
          request['path']?.toString() ?? '/',
        );
        return (await provider.listDirectory(path)).map(jsonEntry).toList();
      case 'getSpace':
        final provider = await _bridgeProvider(request);
        final space = await provider.getFreeSpace();
        return {'totalBytes': space.totalBytes, 'freeBytes': space.freeBytes};
      case 'connectEndpoint':
        final config = Map<String, dynamic>.from(request['config'] as Map);
        final space = await _connectRemoteEndpoint(
          config,
          password: request['password']?.toString() ?? '',
          privateKey: request['privateKey']?.toString() ?? '',
        );
        if (mounted) {
          setState(() => _endpointConfigs[config['id'] as String] = config);
        }
        await _saveEndpointConfigs();
        return space;
      case 'removeEndpoint':
        final id = request['endpointId']?.toString() ?? '';
        if (id.isEmpty || id.startsWith('local-')) {
          throw ArgumentError(
            'Only added network storage connections can be removed.',
          );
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
      case 'discoverLan':
        return _discoverLanDevices();
      case 'searchFiles':
        final query = (request['query'] as String? ?? '').trim().toLowerCase();
        final category = request['category'] as String? ?? '';
        final includeHidden = request['includeHidden'] == true;
        const extensions = <String, Set<String>>{
          'photos': {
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
          },
          'videos': {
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
          },
          'music': {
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
          },
          'apps': {'.apk', '.apks', '.xapk', '.aab'},
          'docs': {
            '.pdf',
            '.doc',
            '.docx',
            '.docm',
            '.txt',
            '.md',
            '.rtf',
            '.odt',
            '.xls',
            '.xlsx',
            '.xlsm',
            '.ppt',
            '.pptx',
            '.pptm',
            '.csv',
            '.epub',
            '.log',
            '.json',
            '.xml',
            '.yaml',
            '.yml',
            '.pages',
            '.numbers',
            '.key',
          },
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
          if (!flush &&
              pendingSearchBatch.length < 20 &&
              now.difference(lastSearchEvent) <
                  const Duration(milliseconds: 350)) {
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
        await _deleteWithProgress(
          provider,
          path,
          recursive: request['recursive'] != false,
          onProgress: onProgress,
        );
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
            onProgress: (progress) =>
                onProgress?.call((itemIndex + progress) / paths.length),
          );
        }
        onProgress?.call(1);
        return true;
      case 'rename':
        final provider = await _bridgeProvider(request);
        await _renameStorageEntry(provider,
          _validatedBridgePath(provider, request['oldPath'] as String),
          _validatedBridgePath(provider, request['newPath'] as String),
        );
        return true;
      case 'transfer':
        final sourcePath = request['sourcePath'] as String;
        final move = request['move'] == true;
        await _runForegroundTransfer<void>(
          isMove: move,
          fileName: p.posix.basename(sourcePath),
          itemCount: 1,
          action: (cancellation, update) async {
            final sourceConfig = request['sourceEndpoint'];
            final targetConfig = request['targetEndpoint'];
            final source = sourceConfig is Map
                ? await _bridgeProvider({
                    'endpoint': Map<String, dynamic>.from(sourceConfig),
                  })
                : _sharedStorage;
            final target = targetConfig is Map
                ? await _bridgeProvider({
                    'endpoint': Map<String, dynamic>.from(targetConfig),
                  })
                : _sharedStorage;
            await _transferBetweenProviders(
              source,
              _validatedBridgePath(source, sourcePath),
              target,
              _validatedBridgePath(target, request['targetPath'] as String),
              move: move,
              cancellation: cancellation,
              onProgress: (progress) {
                onProgress?.call(progress);
                update(p.posix.basename(sourcePath), progress, 1);
              },
            );
          },
        );
        return true;
      case 'transferBatch':
        final items = (request['items'] as List)
            .cast<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList();
        if (items.isEmpty) return true;
        final move = request['move'] == true;
        final firstName = p.posix.basename(items.first['sourcePath'] as String);
        await _runForegroundTransfer<void>(
          isMove: move,
          fileName: firstName,
          itemCount: items.length,
          action: (cancellation, update) async {
            final sourceConfig = request['sourceEndpoint'];
            final targetConfig = request['targetEndpoint'];
            final source = sourceConfig is Map
                ? await _bridgeProvider({
                    'endpoint': Map<String, dynamic>.from(sourceConfig),
                  })
                : _sharedStorage;
            final target = targetConfig is Map
                ? await _bridgeProvider({
                    'endpoint': Map<String, dynamic>.from(targetConfig),
                  })
                : _sharedStorage;
            for (var index = 0; index < items.length; index++) {
              cancellation.throwIfCancelled();
              final item = items[index];
              final sourcePath = item['sourcePath'] as String;
              await _transferBetweenProviders(
                source,
                _validatedBridgePath(source, sourcePath),
                target,
                _validatedBridgePath(target, item['targetPath'] as String),
                move: move,
                cancellation: cancellation,
                onProgress: (progress) {
                  final overall = (index + progress) / items.length;
                  onProgress?.call(overall);
                  update(p.posix.basename(sourcePath), overall, index + 1);
                },
              );
            }
            onProgress?.call(1);
          },
        );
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
        return await _compressToProvider(
          provider,
          paths,
          (request['names'] as List).cast<String>(),
          (request['directories'] as List).cast<bool>(),
          request['destinationDirectory'] as String,
          request['archiveName'] as String,
        );
      case 'exportFiles':
      case 'shareFiles':
        final provider = await _bridgeProvider(request);
        final paths = (request['paths'] as List)
            .cast<String>()
            .map((path) => _validatedBridgePath(provider, path))
            .toList();
        final names = (request['names'] as List).cast<String>();
        final directories = (request['directories'] as List).cast<bool>();
        final sizes = (request['sizes'] as List?)
            ?.map((size) => (size as num?)?.toInt())
            .toList();
        return method == 'exportFiles'
            ? _exportFiles(provider, paths, names, directories)
            : _shareFiles(
                provider,
                paths,
                names,
                directories,
                knownSizes: sizes,
              );
      case 'openMediaPreview':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path'] as String);
        final name = request['name'] as String;
        final entries = await provider.listDirectory(p.posix.dirname(path));
        final entry = entries.firstWhere(
          (item) => item.path == path || item.name == name,
          orElse: () =>
              RemoteEntry(name: name, path: path, kind: EntryKind.file),
        );
        await _openEntry(
          provider,
          entry,
          mediaPreferences: request['preferences'] is Map
              ? Map<String, dynamic>.from(request['preferences'] as Map)
              : null,
        );
        return true;
      case 'openFile':
        final provider = await _bridgeProvider(request);
        final path = _validatedBridgePath(provider, request['path'] as String);
        final name = request['name'] as String;
        final entries = await provider.listDirectory(p.posix.dirname(path));
        final entry = entries.firstWhere(
          (item) => item.path == path || item.name == name,
          orElse: () =>
              RemoteEntry(name: name, path: path, kind: EntryKind.file),
        );
        await _openEntry(provider, entry);
        return true;
      case 'pickCloudFolder':
        return AndroidSafStorageProvider.pickFolder();
      default:
        throw UnsupportedError('Unknown native operation: $method');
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
      bool? isDisk;
      bool? isHidden;
      if (share is String) {
        name = share;
      } else if (share is Map) {
        name = (share['name'] ?? share['shareName'] ?? share['share'])
            ?.toString();
        isDisk = share['isDisk'] as bool?;
        isHidden = share['isHidden'] as bool?;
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
        try {
          isDisk = share.isDisk as bool?;
        } catch (_) {
          // Some dart_smb2 share response types do not expose this property.
        }
        try {
          isHidden = share.isHidden as bool?;
        } catch (_) {
          // Some dart_smb2 share response types do not expose this property.
        }
      }
      // SMB also advertises printers, IPC, and hidden administrative shares.
      // Only offer disk shares; metadata-less values remain supported for
      // compatible SMB library implementations.
      if (name != null &&
          name.trim().isNotEmpty &&
          isDisk != false &&
          isHidden != true) {
        names.add(name.trim());
      }
    }
    return names.toSet().toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  Future<List<RemoteEntry>> _imageGalleryEntries(
    StorageProvider provider,
    RemoteEntry current,
  ) async {
    try {
      await provider.connect();
      final items = await provider.listDirectory(p.dirname(current.path));
      final images = items
          .where(
            (item) =>
                !item.isDirectory &&
                _mediaKindForExtension(p.extension(item.name).toLowerCase()) ==
                    'image',
          )
          .toList();
      if (!images.any((item) => item.path == current.path)) images.add(current);
      images.sort((a, b) {
        final aIsCurrent = a.path == current.path;
        final bIsCurrent = b.path == current.path;
        if (aIsCurrent != bIsCurrent) return aIsCurrent ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return images;
    } catch (_) {
      return [current];
    }
  }

  Future<String> _stageImageEntry(
    StorageProvider provider,
    RemoteEntry entry,
  ) async {
    if (provider is LocalStorageProvider && !provider.useRoot) {
      return entry.path;
    }
    await provider.connect();
    final directory = await getTemporaryDirectory();
    final file = File(
      p.join(
        directory.path,
        'filespace-preview-${DateTime.now().microsecondsSinceEpoch}${p.extension(entry.name)}',
      ),
    );
    try {
      final sink = file.openWrite();
      try {
        await sink.addStream(provider.openRead(entry.path));
        await sink.flush();
      } finally {
        await sink.close();
      }
      return file.path;
    } catch (_) {
      try {
        await file.delete();
      } on FileSystemException {
        // Remove a partially staged image if its remote stream failed.
      }
      rethrow;
    }
  }

  Future<void> _deletePreviewEntry(
    StorageProvider provider,
    RemoteEntry entry,
  ) async {
    if (provider.id == 'local-internal' && !await _ensureStorageAccess()) {
      throw StateError(
        'Allow FileSpace to manage files in Android settings, then try again.',
      );
    }
    await provider.connect();
    await provider.deleteResilient(entry.path, recursive: false);
    _browserRefreshSignal.value++;
    if (mounted) setState(() {});
  }

  Future<void> _openEntry(
    StorageProvider provider,
    RemoteEntry entry, {
    Map<String, dynamic>? mediaPreferences,
  }) async {
    if (entry.isDirectory) {
      return;
    }
    final extension = p.extension(entry.name).toLowerCase();
    final mediaKind = _mediaKindForExtension(extension);
    final videoTrace = mediaKind == 'video'
        ? VideoStartupTrace(
            fileSizeBytes: entry.sizeBytes,
            endpointId: provider.id,
          )
        : null;
    if (mediaPreferences != null) _mediaPreferences = mediaPreferences;
    final requestId = mediaKind == null ? null : ++_previewRequestId;
    try {
      if (_endpointConfigs.containsKey(provider.id)) {
        provider = await _providerForEndpoint(_endpointConfigs[provider.id]!);
      }
      videoTrace?.log('provider lookup complete type=${provider.runtimeType}');
      if (provider.id == 'local-internal' && !await _ensureStorageAccess()) {
        throw StateError(
          'Allow FileSpace to manage files in Android settings, then try again.',
        );
      }
      if (mediaKind == 'image') {
        await _openImagePreview(
          provider: provider,
          entry: entry,
          requestId: requestId!,
        );
        return;
      }
      if (mediaKind == 'pdf' &&
          (provider is! LocalStorageProvider || provider.useRoot)) {
        await _openStagedPreview(
          provider: provider,
          entry: entry,
          mediaKind: 'pdf',
          requestId: requestId!,
          videoTrace: videoTrace,
        );
        return;
      }
      if (mediaKind != null) {
        var previewPath = entry.path;
        String? tempPath;
        RemoteMediaProxy? proxy;
        final shouldStream =
            (mediaKind == 'video' || mediaKind == 'audio') &&
            provider is! LocalStorageProvider &&
            (provider.supportsRangeRead || provider.supportsProgressiveRead) &&
            entry.sizeBytes > 0;
        if (shouldStream) {
          if (provider is SmbStorageProvider) {
            videoTrace?.log('SMB pool reused=${provider.isConnected}');
          }
          videoTrace?.log('provider.connect start');
          await provider.connect();
          videoTrace?.log('provider.connect complete');
          proxy = await RemoteMediaProxy.start(
            provider: provider,
            path: entry.path,
            sizeBytes: entry.sizeBytes,
            fileName: entry.name,
            videoTrace: videoTrace,
          );
          videoTrace?.log('T1 loopback proxy ready port=${proxy.uri.port}');
          previewPath = proxy.uri.toString();
        } else if (provider is! LocalStorageProvider || provider.useRoot) {
          await provider.connect();
          if (!mounted) return;
          final directory = await getTemporaryDirectory();
          final file = File(
            p.join(
              directory.path,
              'filespace-preview-${DateTime.now().microsecondsSinceEpoch}${p.extension(entry.name)}',
            ),
          );
          final sink = file.openWrite();
          var stagedSuccessfully = false;
          try {
            await for (final chunk in provider.openRead(entry.path)) {
              sink.add(chunk);
            }
            await sink.flush();
            stagedSuccessfully = true;
          } finally {
            await sink.close();
            if (!stagedSuccessfully) {
              try {
                await file.delete();
              } on FileSystemException {
                // Remove a partial staging file if the source stream failed.
              }
            }
          }
          previewPath = file.path;
          tempPath = file.path;
        }
        if (requestId != _previewRequestId) {
          if (tempPath != null) {
            try {
              await File(tempPath).delete();
            } on FileSystemException {
              // Startup cleanup handles a staging file that is already gone.
            }
          }
          await proxy?.close();
          return;
        }
        if (!mounted) {
          await proxy?.close();
          if (tempPath != null) {
            try {
              await File(tempPath).delete();
            } on FileSystemException {
              // The temp file may already have been removed by cleanup.
            }
          }
          return;
        }
        setState(() {
          _previewTempPath = tempPath;
          _previewSourcePath = entry.path;
          _previewEndpointId = provider.id;
        });
        final backgroundAudio = _mediaPreferences['backgroundAudio'] != false;
        final navigator = _rootNavigatorKey.currentState;
        if (navigator == null) {
          await proxy?.close();
          if (tempPath != null) {
            try {
              await File(tempPath).delete();
            } on FileSystemException {
              // The preview file may already have been cleared.
            }
          }
          return;
        }
        final sourceEntry = entry;
        final routeFuture = navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (routeContext) => _MediaPreviewScreen(
              path: previewPath,
              title: entry.name,
              audioAlbum: p.basename(p.dirname(entry.path)),
              fileSizeBytes: entry.sizeBytes,
              modified: entry.modified,
              kind: mediaKind,
              loading: false,
              loadingProgress: null,
              backgroundAudio: backgroundAudio,
              rememberPosition: _mediaPreferences['rememberPosition'] != false,
              mediaIdentity: '${provider.id}:${entry.path}',
              remoteStream: proxy != null,
              audioProxy: mediaKind == 'audio' ? proxy : null,
              videoTrace: videoTrace,
              onDeleteEntry: (target) => _deletePreviewEntry(provider, target),
              onClose: () => Navigator.of(routeContext).pop(),
              onDelete: _deletePreviewSource,
              onShare: provider is LocalStorageProvider && !provider.useRoot
                  ? null
                  : ({String? path, RemoteEntry? entry}) => _shareRemoteEntry(
                      provider,
                      entry ?? sourceEntry,
                      path: path,
                    ),
            ),
          ),
        );
        unawaited(
          routeFuture.whenComplete(() async {
            if (mediaKind != 'audio' || !backgroundAudio) {
              await proxy?.close();
            }
            if (mounted && requestId == _previewRequestId) {
              await _closeImagePreview();
            } else if (tempPath != null) {
              try {
                await File(tempPath).delete();
              } on FileSystemException {
                // The temp file may already have been removed by cleanup.
              }
            }
          }),
        );
      } else {
        await provider.connect();
        await _openWithAndroidApp(provider, entry.path, entry.name);
      }
    } catch (error) {
      if (mounted && mediaKind != null && requestId == _previewRequestId) {
        setState(() {
          _previewTempPath = null;
          _previewEndpointId = null;
        });
      }
      if (!mounted) return;
      _scaffoldMessengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('Could not open ${entry.name}: $error')),
      );
    }
  }

  Future<void> _openImagePreview({
    required StorageProvider provider,
    required RemoteEntry entry,
    required int requestId,
  }) async {
    final entries = ValueNotifier<List<RemoteEntry>>([entry]);
    final navigator = _rootNavigatorKey.currentState;
    if (navigator == null || !mounted) {
      entries.dispose();
      return;
    }

    setState(() {
      _previewTempPath = null;
      _previewSourcePath = entry.path;
      _previewEndpointId = provider.id;
    });

    var routeFinished = false;
    var listingFinished = false;
    void disposeEntriesWhenFinished() {
      if (routeFinished && listingFinished) entries.dispose();
    }

    final sourceEntry = entry;
    final routeFuture = navigator.push<void>(
      MaterialPageRoute<void>(
        builder: (routeContext) => _MediaPreviewScreen(
          path: entry.path,
          title: entry.name,
          audioAlbum: p.basename(p.dirname(entry.path)),
          fileSizeBytes: entry.sizeBytes,
          modified: entry.modified,
          kind: 'image',
          loading: false,
          loadingProgress: null,
          backgroundAudio: _mediaPreferences['backgroundAudio'] != false,
          rememberPosition: _mediaPreferences['rememberPosition'] != false,
          mediaIdentity: '${provider.id}:${entry.path}',
          remoteStream: false,
          imageEntries: [entry],
          imageEntriesNotifier: entries,
          stageImage: (imageEntry) => _stageImageEntry(provider, imageEntry),
          onShare: provider is LocalStorageProvider && !provider.useRoot
              ? null
              : ({String? path, RemoteEntry? entry}) => _shareRemoteEntry(
                  provider,
                  entry ?? sourceEntry,
                  path: path,
                ),
          onDeleteEntry: (target) => _deletePreviewEntry(provider, target),
          onClose: () => Navigator.of(routeContext).pop(),
          onDelete: _deletePreviewSource,
        ),
      ),
    );
    unawaited(
      routeFuture.whenComplete(() async {
        routeFinished = true;
        if (mounted && requestId == _previewRequestId) {
          await _closeImagePreview();
        }
        disposeEntriesWhenFinished();
      }),
    );

    unawaited(() async {
      var listingProvider = provider;
      var ownsListingProvider = false;
      try {
        final config = _endpointConfigs[provider.id];
        if (config != null) {
          listingProvider = await _providerForEndpoint(config);
          ownsListingProvider = !identical(listingProvider, provider);
        }
        final items = await _imageGalleryEntries(listingProvider, entry);
        if (mounted && requestId == _previewRequestId && items.isNotEmpty) {
          entries.value = items;
        }
      } catch (_) {
        // Keep the tapped image available if the folder listing fails.
      } finally {
        if (ownsListingProvider) {
          try {
            await listingProvider.disconnect();
          } catch (_) {
            // Listing-session cleanup must not interrupt the viewer.
          }
        }
        listingFinished = true;
        disposeEntriesWhenFinished();
      }
    }());
  }

  Future<void> _openStagedPreview({
    required StorageProvider provider,
    required RemoteEntry entry,
    required String mediaKind,
    required int requestId,
    required VideoStartupTrace? videoTrace,
  }) async {
    final preparation = ValueNotifier<_PreviewPreparationState>(
      const _PreviewPreparationState(),
    );
    final navigator = _rootNavigatorKey.currentState;
    if (navigator == null) {
      preparation.dispose();
      return;
    }
    String? stagedPath;
    var stageFinished = false;
    var routeFinished = false;
    void disposeWhenFinished() {
      if (stageFinished && routeFinished) preparation.dispose();
    }

    final sourceEntry = entry;
    final routeFuture = navigator.push<void>(
      MaterialPageRoute<void>(
        builder: (routeContext) => _MediaPreviewScreen(
          path: entry.path,
          title: entry.name,
          audioAlbum: p.basename(p.dirname(entry.path)),
          fileSizeBytes: entry.sizeBytes,
          modified: entry.modified,
          kind: mediaKind,
          loading: true,
          loadingProgress: null,
          preparation: preparation,
          backgroundAudio: _mediaPreferences['backgroundAudio'] != false,
          rememberPosition: _mediaPreferences['rememberPosition'] != false,
          mediaIdentity: '${provider.id}:${entry.path}',
          remoteStream: false,
          videoTrace: videoTrace,
          onShare: provider is LocalStorageProvider && !provider.useRoot
              ? null
              : ({String? path, RemoteEntry? entry}) => _shareRemoteEntry(
                  provider,
                  entry ?? sourceEntry,
                  path: path,
                ),
          onDeleteEntry: (target) => _deletePreviewEntry(provider, target),
          onClose: () => Navigator.of(routeContext).pop(),
          onDelete: _deletePreviewSource,
        ),
      ),
    );
    unawaited(
      routeFuture.whenComplete(() async {
        routeFinished = true;
        if (mounted && requestId == _previewRequestId) {
          await _closeImagePreview();
        }
        if (stagedPath != null) {
          try {
            await File(stagedPath).delete();
          } on FileSystemException {
            // It may already have been removed by route cleanup.
          }
        }
        disposeWhenFinished();
      }),
    );

    try {
      await provider.connect();
      final directory = await getTemporaryDirectory();
      final file = File(
        p.join(
          directory.path,
          'filespace-preview-${DateTime.now().microsecondsSinceEpoch}${p.extension(entry.name)}',
        ),
      );
      final sink = file.openWrite();
      var copiedBytes = 0;
      var succeeded = false;
      try {
        await for (final chunk in provider.openRead(entry.path)) {
          if (!mounted || requestId != _previewRequestId) {
            throw StateError('Preview was closed while preparing the file.');
          }
          sink.add(chunk);
          copiedBytes += chunk.length;
          final expected = entry.sizeBytes;
          preparation.value = _PreviewPreparationState(
            loading: true,
            progress: expected > 0
                ? (copiedBytes / expected).clamp(0.0, 1.0).toDouble()
                : null,
          );
        }
        await sink.flush();
        succeeded = true;
      } finally {
        await sink.close();
        if (!succeeded) {
          try {
            await file.delete();
          } on FileSystemException {
            // Ignore an already removed partial file.
          }
        }
      }
      stagedPath = file.path;
      if (!mounted || requestId != _previewRequestId) {
        await file.delete();
        return;
      }
      setState(() {
        _previewTempPath = file.path;
        _previewSourcePath = entry.path;
        _previewEndpointId = provider.id;
      });
      preparation.value = _PreviewPreparationState(
        loading: false,
        progress: 1,
        path: file.path,
      );
    } catch (error) {
      if (mounted && requestId == _previewRequestId) {
        preparation.value = _PreviewPreparationState(
          loading: false,
          error: 'Could not prepare ${entry.name}: $error',
        );
      }
    } finally {
      stageFinished = true;
      disposeWhenFinished();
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
      'tlsCertificatePem':
          previousSecrets['tlsCertificatePem'] as String? ?? '',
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
            throw StateError(
              'TLS certificate was rejected. No connection was made.',
            );
          }
          config['trustedCertificateFingerprint'] = certificate.fingerprint;
          secrets['tlsCertificatePem'] = certificate.pem;
        } on SftpHostKeyException catch (hostKey) {
          await newProvider.disconnect();
          if (!await _confirmSftpHostKeyTrust(host, hostKey)) {
            throw StateError(
              'SFTP host key was rejected. No connection was made.',
            );
          }
          config['knownHostFingerprint'] = hostKey.receivedFingerprint;
        }
      }
    } catch (_) {
      await newProvider?.disconnect();
      rethrow;
    }

    if (protocol == 'SMB') {
      try {
        // A successful session setup doesn't guarantee that the selected share
        // or mount path exists. Validate the path that SingleStorageScreen will
        // open before replacing a working endpoint or persisting the selection.
        final mountPath = config['mountPath']?.toString() ?? '/';
        await newProvider.listDirectory(mountPath);
      } catch (error) {
        await newProvider.disconnect();
        final share = config['share']?.toString() ?? '';
        final mountPath = config['mountPath']?.toString() ?? '/';
        throw StateError(
          'Could not open SMB share "$share" at "$mountPath" on $host: $error',
        );
      }
    }

    final connectedProvider = newProvider;
    final oldProvider = _remoteProviders.remove(id);
    _remoteProviders[id] = connectedProvider;
    if (oldProvider != null) await oldProvider.disconnect();
    final acceptedHostFingerprint =
        config['knownHostFingerprint'] as String? ?? knownHostFingerprint;
    if (protocol == 'SFTP' &&
        acceptedHostFingerprint != null &&
        acceptedHostFingerprint.isNotEmpty) {
      await _secureStorage.write(
        key: 'filespace.sftp-hostkey.$id',
        value: acceptedHostFingerprint,
      );
    }
    await _secureStorage.write(
      key: 'filespace.remote.$id',
      value: jsonEncode(secrets),
    );
    StorageSpace space;
    try {
      space = await connectedProvider.getFreeSpace();
    } catch (error, stackTrace) {
      debugPrint(
        'FileSpace: capacity unavailable for ${connectedProvider.label}: $error',
      );
      debugPrintStack(stackTrace: stackTrace);
      // Many FTP/SFTP/WebDAV servers do not expose storage quota statistics.
      // A successful connection and mount should not fail because capacity is
      // unavailable.
      space = const StorageSpace(totalBytes: 0, freeBytes: 0);
    }
    return {
      'totalBytes': space.totalBytes,
      'freeBytes': space.freeBytes,
      if (config['trustedCertificateFingerprint'] != null)
        'trustedCertificateFingerprint':
            config['trustedCertificateFingerprint'],
    };
  }

  Future<bool> _confirmTlsCertificateTrust(
    TlsCertificateTrustException certificate,
  ) async {
    return _showFingerprintTrustDialog(
      title: 'Verify TLS certificate',
      subject: 'An untrusted TLS certificate was presented by',
      host: '${certificate.host}:${certificate.port}',
      fingerprintLabel: 'SHA-256 certificate fingerprint',
      fingerprint: certificate.fingerprint,
      acceptLabel: 'Trust certificate',
    );
  }

  Future<bool> _confirmSftpHostKeyTrust(
    String host,
    SftpHostKeyException hostKey,
  ) async {
    return _showFingerprintTrustDialog(
      title: 'Verify SFTP host key',
      subject: 'An unknown host key was presented by',
      host: host,
      fingerprintLabel: 'SHA-256 host fingerprint',
      fingerprint: hostKey.receivedFingerprint,
      acceptLabel: 'Trust host key',
    );
  }

  Future<bool> _showFingerprintTrustDialog({
    required String title,
    required String subject,
    required String host,
    required String fingerprintLabel,
    required String fingerprint,
    required String acceptLabel,
  }) async {
    if (!mounted || _rootNavigatorKey.currentState?.overlay == null) {
      return false;
    }
    return await showDialog<bool>(
          context: _uiContext,
          barrierDismissible: false,
          barrierColor: const Color(0xC2000000),
          builder: (dialogContext) => Dialog(
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.all(16),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 430),
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: const Color(0xFF1B202B),
                  border: Border.all(color: const Color(0xFF3D485E)),
                  borderRadius: BorderRadius.circular(18),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0xA6000000),
                      blurRadius: 50,
                      offset: Offset(0, 20),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 14,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFF00ACC1), Color(0xFF00838F)],
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Material(
                            color: Colors.white.withValues(alpha: .14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(11),
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: .24),
                              ),
                            ),
                            child: IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.all(7),
                              constraints: const BoxConstraints(),
                              tooltip: 'Reject',
                              onPressed: () =>
                                  Navigator.pop(dialogContext, false),
                              icon: const Icon(Icons.close_rounded, size: 18),
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight:
                            MediaQuery.sizeOf(dialogContext).height * .78,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 42,
                                  height: 42,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: const Color(0x1FFBBF24),
                                    border: Border.all(
                                      color: const Color(0x61FBBF24),
                                    ),
                                    borderRadius: BorderRadius.circular(13),
                                  ),
                                  child: const Text(
                                    '!',
                                    style: TextStyle(
                                      color: Color(0xFFFBBF24),
                                      fontSize: 22,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text.rich(
                                    TextSpan(
                                      text: '$subject ',
                                      children: [
                                        TextSpan(
                                          text: host,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const TextSpan(text: '.'),
                                      ],
                                    ),
                                    style: const TextStyle(
                                      color: Color(0xFFF1F5F9),
                                      fontSize: 14,
                                      height: 1.45,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Text(
                              fingerprintLabel.toUpperCase(),
                              style: const TextStyle(
                                color: Color(0xFF94A3B8),
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                letterSpacing: .5,
                              ),
                            ),
                            const SizedBox(height: 5),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: const Color(0xFF232A38),
                                border: Border.all(
                                  color: const Color(0xFF3D485E),
                                ),
                                borderRadius: BorderRadius.circular(11),
                              ),
                              child: SelectableText(
                                fingerprint,
                                textDirection: TextDirection.ltr,
                                style: const TextStyle(
                                  color: Color(0xFF67E8F9),
                                  fontFamily: 'monospace',
                                  fontSize: 13,
                                  height: 1.5,
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            const Text(
                              'Verify this fingerprint with your server administrator through a trusted channel. Trust only if it matches.',
                              style: TextStyle(
                                color: Color(0xFF94A3B8),
                                fontSize: 12,
                                height: 1.45,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                      decoration: const BoxDecoration(
                        color: Color(0xBF232A38),
                        border: Border(
                          top: BorderSide(color: Color(0xFF2E3646)),
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton(
                            onPressed: () =>
                                Navigator.pop(dialogContext, false),
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xFFF1F5F9),
                              backgroundColor: const Color(0xFF232A38),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                                side: const BorderSide(
                                  color: Color(0xFF2E3646),
                                ),
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 11,
                                vertical: 6,
                              ),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: const Text(
                              'Reject',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: () => Navigator.pop(dialogContext, true),
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFF0284C7),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                                side: const BorderSide(
                                  color: Color(0xFF0369A1),
                                ),
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 11,
                                vertical: 6,
                              ),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: Text(
                              acceptLabel,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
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
        throw StateError('Enable Vault Storage in Settings first.');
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
  ) => _runExclusiveLongOperation(
    () => _exportFilesActive(provider, paths, names, directories),
  );

  Future<Map<String, dynamic>> _exportFilesActive(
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

    final archive = await _createZip(
      provider,
      paths,
      names,
      directories,
      operationLabel: 'Preparing export ZIP',
      serializeOperation: false,
    );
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
        _previewTempPath = null;
        _previewSourcePath = null;
        _previewEndpointId = null;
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
      throw StateError(
        'Allow FileSpace to manage files in Android settings, then try again.',
      );
    }
    final provider = await _providerForEndpoint(
      _endpointConfigs[endpointId] ?? {'id': endpointId},
    );
    await provider.connect();
    await provider.deleteResilient(sourcePath, recursive: false);
    _browserRefreshSignal.value++;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final accentColor = switch (_appSettings['accent']) {
      'blue' => const Color(0xFF2196F3),
      'purple' => const Color(0xFF9C27B0),
      'green' => const Color(0xFF4CAF50),
      'orange' => const Color(0xFFFF9800),
      _ => _heroCyan,
    };
    final theme = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: _appBackground,
      colorScheme: ColorScheme.fromSeed(
        seedColor: accentColor,
        brightness: Brightness.dark,
        surface: const Color(0xFF1B2029),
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
      navigatorKey: _rootNavigatorKey,
      scaffoldMessengerKey: _scaffoldMessengerKey,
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
              vaultCredentialType: _vaultCredentialType,
              onOpenFile: _openEntry,
              onEntryAction: _handleNativeEntryAction,
              canPaste: _clipboardEntries.isNotEmpty,
              pasteTransferStatus: _pasteTransferStatus,
              onStageTransfer: _stageNativeTransfer,
              onPaste: _pasteNativeClipboard,
              onBatchAction: _handleBatchNativeEntryAction,
              refreshSignal: _browserRefreshSignal,
              onTransfer: (source, entry, target, destination, move) =>
                  _runForegroundTransfer<void>(
                    isMove: move,
                    fileName: entry.name,
                    itemCount: 1,
                    action: (cancellation, update) => _runWithProgress(
                      '${move ? 'Moving' : 'Copying'} ${entry.name}',
                      (report) => _transferBetweenProviders(
                        source,
                        entry.path,
                        target,
                        p.posix.join(destination, entry.name),
                        move: move,
                        cancellation: cancellation,
                        onProgress: (progress) {
                          report(progress);
                          update(entry.name, progress, 1);
                        },
                      ),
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
              onVaultUnlock: _unlockVaultFromExplorer,
              onVaultLock: _handleVaultPasswordAction,
              onVaultCredentialChange: _changeVaultCredential,
              onVaultDeleteContents: _deleteVaultContents,
              onShowPermissions: _showAppPermissions,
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
          ],
        ),
      ),
    );
  }
}

Future<void> _extractLocalZipOnWorker(List<String> paths) =>
    extractFileToDisk(paths[0], paths[1], verify: true);

Future<void> _encodeZipDirectoryWorker(List<Object?> arguments) async {
  final sendPort = arguments[0] as SendPort;
  try {
    final sourceDirectory = Directory(arguments[1] as String);
    final outputFile = File(arguments[2] as String);
    final encoder = ZipFileEncoder()..create(outputFile.path);
    await encoder.addDirectory(sourceDirectory, includeDirName: false);
    await encoder.close();
    sendPort.send(true);
  } catch (error) {
    sendPort.send({'error': error.toString()});
  }
}

