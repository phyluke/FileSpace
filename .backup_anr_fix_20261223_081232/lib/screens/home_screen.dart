import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';
import '../protocols/local_storage_provider.dart';
import '../services/file_space_cache.dart';
import '../services/storage_breakdown.dart';
import '../widgets/storage_ring.dart';
import 'dual_pane_screen.dart';
import 'single_storage_screen.dart';

const _appBg = Color(0xFF12151C);
const _surface = Color(0xFF1B202B);
const _card = Color(0xFF232A38);
const _subtleBorder = Color(0xFF2E3646);
const _cyan = Color(0xFF1DA8CE);

String _formatByteCount(int bytes) {
  const kb = 1024;
  const mb = kb * 1024;
  const gb = mb * 1024;
  return bytes >= gb
      ? '${(bytes / gb).toStringAsFixed(2)} GB'
      : bytes >= mb
      ? '${(bytes / mb).toStringAsFixed(1)} MB'
      : bytes >= kb
      ? '${(bytes / kb).toStringAsFixed(1)} KB'
      : '$bytes B';
}

class _UnfocusWhenKeyboardDismissed extends StatefulWidget {
  const _UnfocusWhenKeyboardDismissed({required this.child});

  final Widget child;

  @override
  State<_UnfocusWhenKeyboardDismissed> createState() =>
      _UnfocusWhenKeyboardDismissedState();
}

class _UnfocusWhenKeyboardDismissedState
    extends State<_UnfocusWhenKeyboardDismissed>
    with WidgetsBindingObserver {
  bool _keyboardWasVisible = false;

  bool get _keyboardIsVisible => WidgetsBinding
      .instance
      .platformDispatcher
      .views
      .any((view) => view.viewInsets.bottom > 0);

  @override
  void initState() {
    super.initState();
    _keyboardWasVisible = _keyboardIsVisible;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeMetrics() {
    final keyboardIsVisible = _keyboardIsVisible;
    if (_keyboardWasVisible && !keyboardIsVisible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) FocusManager.instance.primaryFocus?.unfocus();
      });
    }
    _keyboardWasVisible = keyboardIsVisible;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class HomeScreen extends StatefulWidget {
  final List<StorageProvider> providers;
  final Map<String, Map<String, dynamic>> endpointConfigs;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry)?
  onOpenFile;
  final Future<void> Function(
    StorageProvider provider,
    RemoteEntry entry,
    String action,
  )?
  onEntryAction;
  final bool canPaste;
  final ValueListenable<int>? refreshSignal;
  final Future<void> Function(
    StorageProvider provider,
    List<RemoteEntry> entries,
    bool move,
  )?
  onStageTransfer;
  final Future<bool> Function(StorageProvider provider, String destinationPath)?
  onPaste;
  final ValueListenable<PasteTransferStatus>? pasteTransferStatus;
  final Future<void> Function(
    StorageProvider provider,
    List<RemoteEntry> entries,
    String action,
  )?
  onBatchAction;
  final Future<void> Function(
    StorageProvider source,
    RemoteEntry entry,
    StorageProvider target,
    String destination,
    bool move,
  )?
  onTransfer;
  final Future<void> Function(
    Map<String, dynamic> config,
    String password,
    String privateKey,
  )?
  onAddRemote;
  final Future<List<String>> Function(
    String host,
    String username,
    String password,
    String domain,
  )?
  onFindSmbShares;
  final Future<List<Map<String, dynamic>>> Function()? onDiscoverLan;
  final Future<void> Function()? onAddCloudFolder;
  final ValueChanged<String>? onOpenSearch;
  final Map<String, dynamic> settings;
  final ValueChanged<Map<String, dynamic>>? onSettingsChanged;
  final Future<void> Function(String endpointId)? onRemoveRemote;
  final bool vaultEnabled;
  final bool vaultUnlocked;
  final bool vaultConfigured;
  final String vaultCredentialType;
  final Future<void> Function(bool enabled)? onVaultToggle;
  final Future<bool> Function()? onVaultUnlock;
  final Future<void> Function()? onVaultLock;
  final Future<void> Function()? onVaultCredentialChange;
  final Future<void> Function()? onVaultDeleteContents;
  final Future<void> Function()? onShowPermissions;

  const HomeScreen({
    super.key,
    required this.providers,
    this.endpointConfigs = const {},
    this.onOpenFile,
    this.onEntryAction,
    this.canPaste = false,
    this.refreshSignal,
    this.onStageTransfer,
    this.onPaste,
    this.pasteTransferStatus,
    this.onBatchAction,
    this.onTransfer,
    this.onAddRemote,
    this.onFindSmbShares,
    this.onDiscoverLan,
    this.onAddCloudFolder,
    this.onOpenSearch,
    this.settings = const {},
    this.onSettingsChanged,
    this.onRemoveRemote,
    this.vaultEnabled = false,
    this.vaultUnlocked = false,
    this.vaultConfigured = false,
    this.vaultCredentialType = 'password',
    this.onVaultToggle,
    this.onVaultUnlock,
    this.onVaultLock,
    this.onVaultCredentialChange,
    this.onVaultDeleteContents,
    this.onShowPermissions,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  DateTime? _lastInvalidCapacityLog;
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final Map<String, StorageSpace> _spaces = {};
  final Map<String, int> _usedBytes = {};
  final Map<String, String> _spaceIssues = {};
  final Set<String> _checkingSpace = {};
  int _spaceRefreshId = 0;
  final Map<String, StorageBreakdown> _breakdowns = {};
  int? _cacheBytes;
  bool _cacheLoading = true;
  int _cacheRequest = 0;
  bool _breakdownRunning = false;
  bool _cacheBusy = false;
  int _breakdownRequest = 0;
  bool _loading = true;
  int _tab = 0;
  final Set<int> _visitedTabs = {0};
  String _scope = 'all';
  String _filter = 'ALL';
  String? _selectedTopologyId;
  List<Map<String, dynamic>> _discoveredLanDevices = [];
  bool _lanScanPerformed = false;
  bool _lanScanInProgress = false;
  String? _lanScanError;
  String? _leftPaneProviderId;
  String? _rightPaneProviderId;

  @override
  void initState() {
    super.initState();
    for (final provider in widget.providers) {
      provider.operationState.addListener(_onOperationStateChanged);
    }
    _refreshSpace();
    _refreshCacheSize();
  }

  void _onOperationStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final provider in widget.providers) {
      provider.operationState.removeListener(_onOperationStateChanged);
    }
    super.dispose();
  }

  Future<void> _refreshCacheSize() async {
    final request = ++_cacheRequest;
    try {
      final cache = await FileSpaceCache.open();
      final bytes = await cache.size();
      if (mounted && request == _cacheRequest) {
        setState(() {
          _cacheBytes = bytes;
          _cacheLoading = false;
        });
      }
    } catch (_) {
      if (mounted && request == _cacheRequest) {
        setState(() {
          _cacheBytes = null;
          _cacheLoading = false;
        });
      }
    }
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final providersChanged =
        oldWidget.providers.length != widget.providers.length ||
        List.generate(
          oldWidget.providers.length,
          (index) =>
              !identical(oldWidget.providers[index], widget.providers[index]),
        ).any((changed) => changed);
    if (providersChanged) {
      for (final provider in oldWidget.providers) {
        provider.operationState.removeListener(_onOperationStateChanged);
      }
      for (final provider in widget.providers) {
        provider.operationState.addListener(_onOperationStateChanged);
      }
      _breakdownRequest++;
      _breakdowns.clear();
      _breakdownRunning = false;
      _refreshSpace();
    }
  }

  Future<void> _calculateBreakdown() async {
    final request = ++_breakdownRequest;
    final providers = List<StorageProvider>.of(_scopeProviders);
    setState(() {
      _breakdownRunning = true;
      for (final provider in providers) {
        _breakdowns.remove(provider.id);
      }
    });
    await _refreshCacheSize();
    for (final provider in providers) {
      if (!mounted || request != _breakdownRequest) return;
      final config = widget.endpointConfigs[provider.id];
      final root = provider is LocalStorageProvider
          ? provider.rootPath
          : config?['protocol'] == 'SMB'
          ? ''
          : config?['mountPath'] as String? ?? '/';
      StorageBreakdown result;
      try {
        result = await calculateStorageBreakdown(
          provider,
          root,
          cancelled: () => !mounted || request != _breakdownRequest,
        );
      } catch (_) {
        result = const StorageBreakdown(complete: false);
      }
      if (mounted && request == _breakdownRequest) {
        setState(() => _breakdowns[provider.id] = result);
      }
    }
    if (mounted && request == _breakdownRequest) {
      setState(() => _breakdownRunning = false);
    }
  }

  Future<void> _clearCache() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clear temporary files?'),
        content: const Text(
          'Remove FileSpace staging files older than 24 hours? '
          'Recent files are kept. Your storage files are left untouched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Clear cache'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    _cacheRequest++;
    setState(() => _cacheBusy = true);
    try {
      final cache = await FileSpaceCache.open();
      final result = await cache.clearStale();
      final bytes = await cache.size();
      if (!mounted) return;
      setState(() {
        _cacheBytes = bytes;
        _cacheLoading = false;
      });
      final message = result.removedItems == 0
          ? 'No old temporary files removed. '
                '${result.recentItems} recent items kept, '
                '${result.failedItems} could not be removed.'
          : 'Freed ${_formatByteCount(result.freedBytes)} from '
                '${result.removedItems} temporary items. '
                '${result.recentItems} recent items kept, '
                '${result.failedItems} could not be removed.';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    } catch (error) {
      if (mounted) {
        setState(() {
          _cacheBytes = null;
          _cacheLoading = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not clear cache: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _cacheBusy = false);
    }
  }

  Future<void> _refreshSpace() async {
    final refreshId = ++_spaceRefreshId;
    if (mounted) {
      setState(() {
        _loading = true;
        _spaces.clear();
        _usedBytes.clear();
        _spaceIssues.clear();
        _checkingSpace
          ..clear()
          ..addAll(
            widget.providers
                .where((provider) => provider.id != 'local-root')
                .map((provider) => provider.id),
          );
      });
    }
    final spaces = <String, StorageSpace>{};
    final usedBytes = <String, int>{};
    final issues = <String, String>{};
    await Future.wait(
      widget.providers.where((p) => p.id != 'local-root').map((provider) async {
        var connected = false;
        try {
          if (provider.id != 'local-vault' || widget.vaultUnlocked) {
            await provider.connect();
          }
          connected = true;
          final space = await provider.getFreeSpace();
          usedBytes[provider.id] = provider.id == 'local-vault'
              ? await (provider as dynamic).getUsedBytes() as int
              : space.usedBytes;
          if (space.totalBytes > 0 &&
              space.freeBytes >= 0 &&
              space.freeBytes <= space.totalBytes) {
            spaces[provider.id] = space;
          } else {
            issues[provider.id] = 'Capacity unavailable';
            debugPrint(
              'FileSpace: ${provider.label} returned invalid capacity (throttled) '
              '(total=${space.totalBytes}, free=${space.freeBytes}).',
            );
          }
        } catch (error, stackTrace) {
          issues[provider.id] = connected
              ? 'Capacity unavailable'
              : 'Connection unavailable';
          debugPrint(
            'FileSpace: capacity unavailable for ${provider.label}: $error',
          );
          debugPrintStack(stackTrace: stackTrace);
        } finally {
          if (mounted && refreshId == _spaceRefreshId) {
            setState(() {
              _checkingSpace.remove(provider.id);
              final space = spaces[provider.id];
              final used = usedBytes[provider.id];
              final issue = issues[provider.id];
              if (space != null) _spaces[provider.id] = space;
              if (used != null) _usedBytes[provider.id] = used;
              if (issue != null) _spaceIssues[provider.id] = issue;
            });
          }
        }
      }),
    );
    if (!mounted || refreshId != _spaceRefreshId) return;
    setState(() {
      _spaces
        ..clear()
        ..addAll(spaces);
      _usedBytes
        ..clear()
        ..addAll(usedBytes);
      _spaceIssues
        ..clear()
        ..addAll(issues);
      _loading = false;
    });
  }

  List<StorageProvider> get _networkProviders => widget.providers
      .where(
        (p) =>
            p.id != 'local-internal' &&
            p.id != 'local-root' &&
            p.id != 'local-vault',
      )
      .toList();

  List<String> get _ringScopes => [
    'all',
    if (_networkProviders.isNotEmpty) 'network',
    ..._networkProviders.map((provider) => provider.id),
    if (widget.providers.any((provider) => provider.id == 'local-internal'))
      'local',
  ];

  void _nextRingScope() {
    final scopes = _ringScopes;
    final index = scopes.indexOf(_scope);
    setState(() => _scope = scopes[(index + 1) % scopes.length]);
  }

  void _selectTab(int index) {
    setState(() {
      _tab = index;
      _visitedTabs.add(index);
    });
  }

  List<StorageProvider> get _scopeProviders => _providersForScope(_scope);

  List<StorageProvider> _providersForScope(String scope) {
    if (scope == 'local') {
      return widget.providers.where((p) => p.id == 'local-internal').toList();
    }
    if (scope == 'network') return _networkProviders;
    final selected = widget.providers.where((p) => p.id == scope).toList();
    if (selected.isNotEmpty) return selected;
    return widget.providers
        .where((p) => p.id == 'local-internal' || _networkProviders.contains(p))
        .toList();
  }

  StorageSpace get _scopeSpace {
    var total = 0;
    var free = 0;
    for (final provider in _scopeProviders) {
      final space = _spaces[provider.id];
      if (space == null || space.totalBytes <= 0) continue;
      total += space.totalBytes;
      free += space.freeBytes;
    }
    return StorageSpace(
      totalBytes: total,
      freeBytes: math.min(total, free).toInt(),
    );
  }

  String _bytes(int bytes, {bool compact = false}) {
    if (bytes <= 0) return compact ? '0 GB' : '—';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
    return '${(bytes / mb).toStringAsFixed(0)} MB';
  }

  String _gigabytes(int bytes, {int decimals = 1}) =>
      (bytes / (1024 * 1024 * 1024)).toStringAsFixed(decimals);

  Widget _remoteField(
    String label,
    TextEditingController controller, {
    bool obscure = false,
    Widget? suffixIcon,
    TextInputType? keyboardType,
    String? hint,
    int maxLines = 1,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        label.toUpperCase(),
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: .5,
          color: Color(0xFF94A3B8),
        ),
      ),
      const SizedBox(height: 5),
      TextField(
        controller: controller,
        obscureText: obscure,
        keyboardType: keyboardType,
        maxLines: obscure ? 1 : maxLines,
        style: const TextStyle(fontSize: 13, color: Colors.white),
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: _card,
          hintText: hint,
          hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
          suffixIcon: suffixIcon,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 11,
            vertical: 10,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: Color(0xFF3D485E)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: _cyan, width: 1.4),
          ),
        ),
      ),
    ],
  );

  Widget _remotePicker<T>({
    required T value,
    required Map<T, String> options,
    required ValueChanged<T> onSelected,
    String? hint,
  }) => PopupMenuButton<T>(
    initialValue: value,
    tooltip: hint ?? 'Choose an option',
    color: const Color(0xFF2C3446),
    elevation: 14,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: const BorderSide(color: Color(0xFF3D485E)),
    ),
    constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
    onSelected: onSelected,
    itemBuilder: (context) => [
      for (final option in options.entries)
        PopupMenuItem<T>(
          value: option.key,
          height: 44,
          child: Row(
            children: [
              Expanded(
                child: Text(
                  option.value,
                  style: const TextStyle(fontSize: 14, color: Colors.white),
                ),
              ),
              if (option.key == value)
                const Icon(
                  Icons.check_rounded,
                  size: 18,
                  color: Color(0xFF67E8F9),
                ),
            ],
          ),
        ),
    ],
    child: Container(
      constraints: const BoxConstraints(minHeight: 38),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
      decoration: BoxDecoration(
        color: _card,
        border: Border.all(color: const Color(0xFF3D485E)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              options[value] ?? hint ?? '$value',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, color: Colors.white),
            ),
          ),
          const SizedBox(width: 10),
          const Icon(
            Icons.keyboard_arrow_down_rounded,
            size: 18,
            color: Color(0xFF94A3B8),
          ),
        ],
      ),
    ),
  );

  Color _protocolColor(String protocol) => switch (protocol) {
    'SMB' => const Color(0xFFFFB300),
    'FTP' || 'FTPS' => const Color(0xFFFF7043),
    'SFTP' => const Color(0xFF00BFA5),
    'WebDAV' => const Color(0xFFAB47BC),
    _ => const Color(0xFF10B981),
  };

  Future<void> _showAddRemote({Map<String, dynamic>? initial}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final name = TextEditingController(text: initial?['name'] as String? ?? '');
    final host = TextEditingController(text: initial?['host'] as String? ?? '');
    final share = TextEditingController(
      text: initial?['share'] as String? ?? '',
    );
    final username = TextEditingController(
      text: initial?['username'] as String? ?? '',
    );
    final password = TextEditingController();
    final privateKey = TextEditingController();
    final domain = TextEditingController(
      text: initial?['domain'] as String? ?? '',
    );
    final fingerprint = TextEditingController(
      text: initial?['knownHostFingerprint'] as String? ?? '',
    );
    final mountPath = TextEditingController(
      text: initial?['mountPath'] as String? ?? '/',
    );
    final port = TextEditingController(text: '${initial?['port'] ?? 445}');
    var protocol = initial?['protocol'] as String? ?? 'SMB';
    var dialect =
        initial?['dialect'] as String? ?? 'Auto (SMB 3.1.1 preferred)';
    var authMode = initial?['authMode'] as String? ?? 'password';
    var route = initial?['route'] as String? ?? 'LAN';
    if (!const {'password', 'guest', 'ssh_key'}.contains(authMode) ||
        (protocol != 'SFTP' && authMode == 'ssh_key')) {
      authMode = 'password';
    }
    if (!const {'LAN', 'VPN', 'WAN'}.contains(route)) route = 'LAN';
    var encryption = initial?['encryption'] as bool? ?? protocol == 'WebDAV';
    var passive = initial?['passive'] != false;
    var explicitTls = initial?['explicitTls'] == true;
    var advancedOpen = false;
    var passwordVisible = false;
    var isConnecting = false;
    String? connectionError;
    final findingShares = ValueNotifier(false);
    final availableShares = ValueNotifier<List<String>>([]);
    final navigator = Navigator.of(context, rootNavigator: true);
    final dialogRoute = DialogRoute<bool>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      requestFocus: false,
      barrierDismissible: false,
      builder: (dialogContext) => _UnfocusWhenKeyboardDismissed(
        child: StatefulBuilder(
          builder: (dialogContext, setDialogState) => PopScope(
            canPop: !isConnecting,
            child: Dialog(
              backgroundColor: _surface,
              insetPadding: const EdgeInsets.all(16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: const BorderSide(color: Color(0xFF3D485E)),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 500,
                  maxHeight: MediaQuery.sizeOf(dialogContext).height * .78,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.fromLTRB(18, 14, 12, 14),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFF00ACC1), Color(0xFF00838F)],
                        ),
                        borderRadius: BorderRadius.vertical(
                          top: Radius.circular(18),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  initial == null
                                      ? 'Add NAS / Remote Storage'
                                      : 'Edit ${initial['name'] ?? 'Storage'}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                const Text(
                                  'Authentication & Advanced Protocol Parameters',
                                  style: TextStyle(
                                    color: Colors.white70,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: isConnecting
                                ? null
                                : () => Navigator.pop(dialogContext),
                            tooltip: 'Close',
                            icon: const Icon(
                              Icons.close,
                              color: Colors.white,
                              size: 20,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            LayoutBuilder(
                              builder: (context, constraints) {
                                final protocolField = Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    const Text(
                                      'PROTOCOL',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: .5,
                                        color: Color(0xFF94A3B8),
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    SizedBox(
                                      width: double.infinity,
                                      child: _remotePicker<String>(
                                        value: protocol,
                                        options: const {
                                          'SMB': 'SMB / CIFS (NAS Share)',
                                          'FTP': 'FTP',
                                          'FTPS': 'FTPS (Explicit TLS FTP)',
                                          'SFTP': 'SFTP (SSH-2 File Transfer)',
                                          'WebDAV':
                                              'WebDAV (HTTPS / Nextcloud)',
                                        },
                                        onSelected: (value) => setDialogState(
                                          () {
                                            protocol = value;
                                            port.text = switch (protocol) {
                                              'SMB' => '445',
                                              'FTP' => '21',
                                              'FTPS' => '990',
                                              'SFTP' => '22',
                                              _ => '443',
                                            };
                                            if (initial?['encryption'] ==
                                                null) {
                                              encryption = protocol == 'WebDAV';
                                            }
                                            if (protocol == 'SFTP' &&
                                                authMode == 'guest') {
                                              authMode = 'password';
                                            }
                                            if (protocol != 'SFTP' &&
                                                authMode == 'ssh_key') {
                                              authMode = 'password';
                                            }
                                          },
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                                final routeField = Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    const Text(
                                      'NETWORK ROUTE',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: .5,
                                        color: Color(0xFF94A3B8),
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    SizedBox(
                                      width: double.infinity,
                                      child: _remotePicker<String>(
                                        value: route,
                                        options: const {
                                          'LAN': 'Direct LAN (192.168.x.x)',
                                          'VPN': 'WireGuard / Tailscale VPN',
                                          'WAN': 'External WAN / Cloud TLS',
                                        },
                                        onSelected: (value) =>
                                            setDialogState(() => route = value),
                                      ),
                                    ),
                                  ],
                                );
                                if (constraints.maxWidth >= 420) {
                                  return Row(
                                    children: [
                                      Expanded(child: protocolField),
                                      const SizedBox(width: 10),
                                      Expanded(child: routeField),
                                    ],
                                  );
                                }
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    protocolField,
                                    const SizedBox(height: 12),
                                    routeField,
                                  ],
                                );
                              },
                            ),
                            const SizedBox(height: 12),
                            _remoteField('Display Name', name),
                            const SizedBox(height: 12),
                            LayoutBuilder(
                              builder: (context, constraints) {
                                final hostField = _remoteField(
                                  'Host / IP Address',
                                  host,
                                );
                                final portField = _remoteField(
                                  'Port',
                                  port,
                                  keyboardType: TextInputType.number,
                                );
                                return constraints.maxWidth >= 420
                                    ? Row(
                                        children: [
                                          Expanded(child: hostField),
                                          const SizedBox(width: 10),
                                          Expanded(child: portField),
                                        ],
                                      )
                                    : Column(
                                        children: [
                                          hostField,
                                          const SizedBox(height: 12),
                                          portField,
                                        ],
                                      );
                              },
                            ),
                            const SizedBox(height: 12),
                            Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: const Color(0xA612151C),
                                border: Border.all(color: _subtleBorder),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    children: [
                                      const Expanded(
                                        child: Text(
                                          'AUTHENTICATION',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF38BDF8),
                                          ),
                                        ),
                                      ),
                                      _remotePicker<String>(
                                        value: authMode,
                                        options: {
                                          'password': 'Username & Password',
                                          if (protocol == 'SFTP')
                                            'ssh_key': 'SSH Private Key',
                                          'guest': 'Guest / Anonymous',
                                        },
                                        onSelected: (value) => setDialogState(
                                          () => authMode = value,
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (authMode != 'guest') ...[
                                    const SizedBox(height: 10),
                                    LayoutBuilder(
                                      builder: (context, constraints) {
                                        final usernameField = _remoteField(
                                          'Username',
                                          username,
                                          hint: 'admin',
                                        );
                                        final passwordField = _remoteField(
                                          authMode == 'ssh_key'
                                              ? 'Key Passphrase'
                                              : 'Password',
                                          password,
                                          obscure: !passwordVisible,
                                          suffixIcon: IconButton(
                                            tooltip: passwordVisible
                                                ? 'Hide password'
                                                : 'Show password',
                                            onPressed: () => setDialogState(
                                              () => passwordVisible =
                                                  !passwordVisible,
                                            ),
                                            icon: Icon(
                                              passwordVisible
                                                  ? Icons.visibility_off_rounded
                                                  : Icons.visibility_rounded,
                                              color: const Color(0xFF94A3B8),
                                              size: 19,
                                            ),
                                          ),
                                          hint: initial == null
                                              ? null
                                              : 'Leave blank to keep the saved credential',
                                        );
                                        return constraints.maxWidth >= 420
                                            ? Row(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Expanded(
                                                    child: usernameField,
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Expanded(
                                                    child: passwordField,
                                                  ),
                                                ],
                                              )
                                            : Column(
                                                children: [
                                                  usernameField,
                                                  const SizedBox(height: 10),
                                                  passwordField,
                                                ],
                                              );
                                      },
                                    ),
                                  ],
                                  if (protocol == 'SMB') ...[
                                    const SizedBox(height: 10),
                                    _remoteField(
                                      'Windows Domain / Workgroup (Optional)',
                                      domain,
                                      hint: 'WORKGROUP',
                                    ),
                                    const SizedBox(height: 10),
                                    const Align(
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        'SMB SHARE',
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: .5,
                                          color: Color(0xFF94A3B8),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: ValueListenableBuilder<List<String>>(
                                            valueListenable: availableShares,
                                            builder: (context, shares, _) =>
                                                shares.isEmpty
                                                ? TextField(
                                                    controller: share,
                                                    style: const TextStyle(
                                                      fontSize: 13,
                                                      color: Colors.white,
                                                    ),
                                                    decoration: InputDecoration(
                                                      isDense: true,
                                                      hintText:
                                                          'Find shares on this server',
                                                      filled: true,
                                                      fillColor: _card,
                                                      contentPadding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 11,
                                                            vertical: 10,
                                                          ),
                                                      enabledBorder:
                                                          OutlineInputBorder(
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  10,
                                                                ),
                                                            borderSide:
                                                                const BorderSide(
                                                                  color: Color(
                                                                    0xFF3D485E,
                                                                  ),
                                                                ),
                                                          ),
                                                      focusedBorder:
                                                          OutlineInputBorder(
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  10,
                                                                ),
                                                            borderSide:
                                                                const BorderSide(
                                                                  color: _cyan,
                                                                  width: 1.4,
                                                                ),
                                                          ),
                                                    ),
                                                  )
                                                : _remotePicker<String>(
                                                    value:
                                                        shares.contains(
                                                          share.text,
                                                        )
                                                        ? share.text
                                                        : shares.first,
                                                    options: {
                                                      for (final item in shares)
                                                        item: item,
                                                    },
                                                    onSelected: (value) =>
                                                        setDialogState(() {
                                                          share.text = value;
                                                        }),
                                                    hint: 'Select a share',
                                                  ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        ValueListenableBuilder<bool>(
                                          valueListenable: findingShares,
                                          builder: (context, isFinding, _) => OutlinedButton(
                                            onPressed:
                                                isFinding ||
                                                    widget.onFindSmbShares ==
                                                        null
                                                ? null
                                                : () async {
                                                    findingShares.value = true;
                                                    try {
                                                      final found = await widget
                                                          .onFindSmbShares!
                                                          .call(
                                                            host.text.trim(),
                                                            authMode == 'guest'
                                                                ? ''
                                                                : username.text
                                                                      .trim(),
                                                            password.text,
                                                            domain.text.trim(),
                                                          );
                                                      if (dialogContext
                                                          .mounted) {
                                                        availableShares.value =
                                                            found;
                                                        if (found.isNotEmpty &&
                                                            !found.contains(
                                                              share.text,
                                                            )) {
                                                          // The picker displays the first share as its fallback value. Keep
                                                          // the submitted connection config in sync with that visible choice.
                                                          share.text =
                                                              found.first;
                                                        }
                                                        if (found.isEmpty) {
                                                          ScaffoldMessenger.of(
                                                            dialogContext,
                                                          ).showSnackBar(
                                                            const SnackBar(
                                                              content: Text(
                                                                'No SMB shares were found on this server.',
                                                              ),
                                                            ),
                                                          );
                                                        }
                                                      }
                                                    } catch (error) {
                                                      if (context.mounted) {
                                                        ScaffoldMessenger.of(
                                                          context,
                                                        ).showSnackBar(
                                                          SnackBar(
                                                            content: Text(
                                                              'Could not find SMB shares: $error',
                                                            ),
                                                          ),
                                                        );
                                                      }
                                                    } finally {
                                                      if (dialogContext
                                                          .mounted) {
                                                        findingShares.value =
                                                            false;
                                                      }
                                                    }
                                                  },
                                            style: OutlinedButton.styleFrom(
                                              foregroundColor: const Color(
                                                0xFFCBD5E1,
                                              ),
                                              side: const BorderSide(
                                                color: Color(0xFF3D485E),
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 11,
                                                    vertical: 10,
                                                  ),
                                              shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                              ),
                                              textStyle: const TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            child: Text(
                                              isFinding
                                                  ? 'Finding…'
                                                  : 'Find Shares',
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                  if (protocol == 'SFTP') ...[
                                    const SizedBox(height: 10),
                                    _remoteField(
                                      'Trusted SFTP Host Fingerprint',
                                      fingerprint,
                                      hint: 'SHA256 fingerprint',
                                    ),
                                    if (authMode == 'ssh_key') ...[
                                      const SizedBox(height: 10),
                                      _remoteField(
                                        'SSH Private Key (PEM / OpenSSH)',
                                        privateKey,
                                        hint: initial == null
                                            ? 'Paste the private key; stored securely on this device'
                                            : 'Leave blank to keep the saved key',
                                        maxLines: 5,
                                        keyboardType: TextInputType.multiline,
                                      ),
                                    ],
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(height: 12),
                            StatefulBuilder(
                              builder: (context, setOptionsState) => Container(
                                decoration: BoxDecoration(
                                  color: _card,
                                  border: Border.all(color: _subtleBorder),
                                  borderRadius: BorderRadius.circular(11),
                                ),
                                child: Column(
                                  children: [
                                    ListTile(
                                      dense: true,
                                      title: const Text(
                                        'Advanced Options (SMB Dialect, Root Path, Encryption)',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      trailing: Icon(
                                        advancedOpen ? Icons.remove : Icons.add,
                                        color: const Color(0xFF38BDF8),
                                      ),
                                      onTap: () => setOptionsState(
                                        () => advancedOpen = !advancedOpen,
                                      ),
                                    ),
                                    if (advancedOpen)
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                          12,
                                          0,
                                          12,
                                          12,
                                        ),
                                        child: Column(
                                          children: [
                                            _remoteField(
                                              'Remote Root / Mount Path',
                                              mountPath,
                                            ),
                                            if (protocol == 'SMB') ...[
                                              const SizedBox(height: 10),
                                              Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.stretch,
                                                children: [
                                                  const Text(
                                                    'SMB DIALECT / PROTOCOL VERSION',
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      letterSpacing: .5,
                                                      color: Color(0xFF94A3B8),
                                                    ),
                                                  ),
                                                  const SizedBox(height: 5),
                                                  SizedBox(
                                                    width: double.infinity,
                                                    child: _remotePicker<String>(
                                                      value: dialect,
                                                      options: const {
                                                        'Auto (SMB 3.1.1 preferred)':
                                                            'Auto (SMB 3.1.1 preferred)',
                                                        'SMB 3.1.1':
                                                            'SMB 3.1.1',
                                                        'SMB 3.0': 'SMB 3.0',
                                                        'SMB 2.1': 'SMB 2.1',
                                                        'SMB 1.0': 'SMB 1.0',
                                                      },
                                                      onSelected: (value) =>
                                                          setOptionsState(
                                                            () =>
                                                                dialect = value,
                                                          ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                            if (protocol == 'SMB' ||
                                                protocol == 'WebDAV')
                                              SwitchListTile(
                                                contentPadding: EdgeInsets.zero,
                                                dense: true,
                                                title: const Text(
                                                  'Encryption / TLS',
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                  ),
                                                ),
                                                value: encryption,
                                                onChanged: (value) =>
                                                    setOptionsState(
                                                      () => encryption = value,
                                                    ),
                                              ),
                                            if (protocol == 'FTPS')
                                              SwitchListTile(
                                                contentPadding: EdgeInsets.zero,
                                                dense: true,
                                                title: const Text(
                                                  'Explicit TLS',
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                  ),
                                                ),
                                                value: explicitTls,
                                                onChanged: (value) =>
                                                    setOptionsState(
                                                      () => explicitTls = value,
                                                    ),
                                              ),
                                            if (protocol == 'FTP' ||
                                                protocol == 'FTPS')
                                              SwitchListTile(
                                                contentPadding: EdgeInsets.zero,
                                                dense: true,
                                                title: const Text(
                                                  'Passive FTP',
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                  ),
                                                ),
                                                value: passive,
                                                onChanged: (value) =>
                                                    setOptionsState(
                                                      () => passive = value,
                                                    ),
                                              ),
                                          ],
                                        ),
                                      ),
                                  ],
                                ),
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
                        border: Border(top: BorderSide(color: _subtleBorder)),
                        borderRadius: BorderRadius.vertical(
                          bottom: Radius.circular(18),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (connectionError != null) ...[
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Text(
                                connectionError!,
                                style: const TextStyle(
                                  color: Color(0xFFFF8A80),
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton(
                                onPressed: isConnecting
                                    ? null
                                    : () => Navigator.pop(dialogContext),
                                child: const Text('Cancel'),
                              ),
                              const SizedBox(width: 8),
                              FilledButton(
                                onPressed: isConnecting
                                    ? null
                                    : () async {
                                        final config = <String, dynamic>{
                                          'name': name.text.trim(),
                                          'host': host.text.trim(),
                                          'share': share.text.trim(),
                                          'username': authMode == 'guest'
                                              ? ''
                                              : username.text.trim(),
                                          'mountPath': mountPath.text.trim(),
                                          'domain': domain.text.trim(),
                                          'authMode': authMode,
                                          'encryption': encryption,
                                          'passive': passive,
                                          'explicitTls': explicitTls,
                                          'knownHostFingerprint': fingerprint
                                              .text
                                              .trim(),
                                          'port': int.tryParse(port.text) ?? 0,
                                          'protocol': protocol,
                                          'route': route,
                                          'dialect': dialect,
                                          if (initial?['id'] != null)
                                            'id': initial!['id'],
                                        };
                                        if (config['name'] == '' ||
                                            config['host'] == '') {
                                          setDialogState(() {
                                            connectionError =
                                                'Enter a connection name and host.';
                                          });
                                          return;
                                        }
                                        config['id'] ??=
                                            'remote-${DateTime.now().microsecondsSinceEpoch}';
                                        setDialogState(() {
                                          isConnecting = true;
                                          connectionError = null;
                                        });
                                        try {
                                          await widget.onAddRemote?.call(
                                            config,
                                            authMode == 'guest'
                                                ? ''
                                                : password.text,
                                            authMode == 'ssh_key'
                                                ? privateKey.text
                                                : '',
                                          );
                                          if (dialogContext.mounted) {
                                            FocusManager.instance.primaryFocus
                                                ?.unfocus();
                                            await WidgetsBinding
                                                .instance
                                                .endOfFrame;
                                          }
                                          if (dialogContext.mounted) {
                                            Navigator.pop(dialogContext, true);
                                          }
                                        } catch (error) {
                                          if (dialogContext.mounted) {
                                            setDialogState(() {
                                              isConnecting = false;
                                              connectionError =
                                                  'Could not connect: $error';
                                            });
                                          }
                                        }
                                      },
                                child: isConnecting
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : Text(
                                        initial == null
                                            ? 'Connect & Mount'
                                            : 'Save connection',
                                      ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final result = await navigator.push(dialogRoute);
    // A popped dialog completes its result future before its reverse
    // transition removes the route's inherited widgets. Keep the form state
    // alive until the route is fully detached to avoid rebuilding underneath
    // a still-deactivating dialog subtree.
    await dialogRoute.completed;
    name.dispose();
    findingShares.dispose();
    availableShares.dispose();
    host.dispose();
    share.dispose();
    username.dispose();
    password.dispose();
    privateKey.dispose();
    domain.dispose();
    fingerprint.dispose();
    mountPath.dispose();
    port.dispose();
    if (result == true) await _refreshSpace();
  }

  Future<void> _showLanDevices() async {
    if (_lanScanInProgress) return;
    setState(() {
      _lanScanInProgress = true;
      _lanScanError = null;
    });
    try {
      final devices = await widget.onDiscoverLan?.call() ?? [];
      if (!mounted) return;
      setState(() {
        _discoveredLanDevices = devices;
        _lanScanPerformed = true;
      });
    } catch (error) {
      if (mounted) {
        setState(() => _lanScanError = '$error');
      }
    } finally {
      if (mounted) setState(() => _lanScanInProgress = false);
    }
  }

  Future<void> _openStorage(StorageProvider provider) async {
    if (provider.id == 'local-vault') {
      final unlocked = await widget.onVaultUnlock?.call() ?? false;
      if (!unlocked || !mounted) return;
    }
    Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SingleStorageScreen(
          provider: provider,
          initialPath:
              widget.endpointConfigs[provider.id]?['mountPath'] as String? ??
              (provider.id == 'local-internal'
                  ? '/storage/emulated/0'
                  : provider.id == 'local-root'
                  ? '/'
                  : ''),
          endpointConfig: widget.endpointConfigs[provider.id],
          showHiddenFiles: widget.settings['showHidden'] == true,
          sortBy: widget.settings['sortBy'] as String? ?? 'name',
          listLayout: widget.settings['layout'] as String? ?? 'list',
          onOpenFile: widget.onOpenFile,
          onEntryAction: widget.onEntryAction,
          canPaste: widget.canPaste,
          onStageTransfer: widget.onStageTransfer,
          onPaste: widget.onPaste,
          pasteTransferStatus: widget.pasteTransferStatus,
          onBatchAction: widget.onBatchAction,
          refreshSignal: widget.refreshSignal,
          onEditEndpoint:
              widget.endpointConfigs[provider.id] == null ||
                  widget.endpointConfigs[provider.id]!['protocol'] == 'CLOUD'
              ? null
              : () => _editEndpointFromStorage(
                  provider,
                  widget.endpointConfigs[provider.id]!,
                ),
          onLockVault: provider.id == 'local-vault' ? widget.onVaultLock : null,
        ),
      ),
    ).then((_) {
      if (mounted) _refreshSpace();
    });
  }

  Future<void> _editEndpointFromStorage(
    StorageProvider provider,
    Map<String, dynamic> config,
  ) async {
    await _showAddRemote(initial: config);
    if (!mounted) return;
    final updated = widget.providers
        .where((candidate) => candidate.id == provider.id)
        .firstOrNull;
    if (updated == null || identical(updated, provider)) return;
    Navigator.of(context).pop();
    _openStorage(updated);
  }

  void _mountTopologyProvider(StorageProvider provider, int pane) {
    setState(() {
      if (pane == 0) {
        _leftPaneProviderId = provider.id;
      } else {
        _rightPaneProviderId = provider.id;
      }
      _tab = 1;
      _visitedTabs.add(1);
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_tab != 0) {
          _selectTab(0);
        } else {
          SystemNavigator.pop();
        }
      },
      child: Scaffold(
        key: _scaffoldKey,
        backgroundColor: _appBg,
        drawer: _buildDrawer(),
        body: SafeArea(
          top: false,
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1180),
              child: Column(
                children: [
                  _buildTopBar(),
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        for (var index = 0; index < 5; index++)
                          if (_visitedTabs.contains(index))
                            Offstage(
                              offstage: _tab != index,
                              child: TickerMode(
                                enabled: _tab == index,
                                child: _tabContent(index),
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
        bottomNavigationBar: _buildBottomNavigation(),
      ),
    );
  }

  Widget _buildBottomNavigation() => SafeArea(
    top: false,
    minimum: const EdgeInsets.fromLTRB(12, 4, 12, 8),
    child: Container(
      padding: const EdgeInsets.all(5),
      decoration: BoxDecoration(
        color: const Color(0xF51B202B),
        borderRadius: BorderRadius.circular(32),
        border: Border.all(color: const Color(0xFF3D485E)),
        boxShadow: const [
          BoxShadow(
            color: Colors.black45,
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        children: [
          _navigationItem(0, Icons.grid_view_rounded, 'Overview'),
          _navigationItem(1, Icons.storage_rounded, 'Explorer'),
          _navigationItem(2, Icons.view_week_rounded, 'Dual Pane'),
          _navigationItem(3, Icons.hub_rounded, 'Mount'),
          _navigationItem(4, Icons.settings_rounded, 'Settings'),
        ],
      ),
    ),
  );

  Widget _navigationItem(int index, IconData icon, String label) {
    final selected = _tab == index;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: InkWell(
          borderRadius: BorderRadius.circular(28),
          onTap: () => _selectTab(index),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(vertical: 7),
            decoration: BoxDecoration(
              color: selected ? const Color(0xFF173E4A) : Colors.transparent,
              borderRadius: BorderRadius.circular(28),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 22,
                  color: selected
                      ? const Color(0xFF67E8F9)
                      : const Color(0xFF94A3B8),
                ),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 10,
                      color: selected
                          ? const Color(0xFF67E8F9)
                          : const Color(0xFF94A3B8),
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar() => Container(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF00ACC1), Color(0xFF0097A7), Color(0xFF00838F)],
      ),
      boxShadow: [
        BoxShadow(color: Colors.black38, blurRadius: 16, offset: Offset(0, 5)),
      ],
    ),
    padding: EdgeInsets.fromLTRB(
      MediaQuery.sizeOf(context).width >= 680 ? 24 : 14,
      MediaQuery.paddingOf(context).top + 10,
      MediaQuery.sizeOf(context).width >= 680 ? 24 : 14,
      10,
    ),
    child: Row(
      children: [
        _glassButton(Icons.menu, 'Open navigation', onPressed: _showNavigation),
        const Spacer(),
        const Text(
          'FileSpace',
          style: TextStyle(
            fontSize: 22,
            letterSpacing: -.2,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
        const Spacer(),
        FilledButton(
          onPressed: _showAddRemote,
          style: FilledButton.styleFrom(
            backgroundColor: Colors.white,
            foregroundColor: const Color(0xFF006064),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            minimumSize: const Size(0, 0),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
            ),
            textStyle: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          child: const Text('+ Add NAS'),
        ),
      ],
    ),
  );

  Widget _glassButton(
    IconData icon,
    String tooltip, {
    VoidCallback? onPressed,
  }) => IconButton(
    onPressed: onPressed,
    tooltip: tooltip,
    icon: Icon(icon, color: Colors.white, size: 20),
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 36, height: 36),
    style: IconButton.styleFrom(
      backgroundColor: Colors.white.withValues(alpha: .14),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: const BorderSide(color: Colors.white38),
      ),
    ),
  );

  bool _isConnectedWithoutCapacity(StorageProvider provider) {
    final protocol = widget.endpointConfigs[provider.id]?['protocol']
        ?.toString()
        .toUpperCase();
    return const {'SFTP', 'FTP', 'FTPS'}.contains(protocol) &&
        _spaceIssues[provider.id] == 'Capacity unavailable';
  }

  String? _operationIssue(StorageProvider provider) =>
      switch (provider.operationState.value) {
        StorageOperationState.reconnecting => 'Reconnecting',
        StorageOperationState.error => 'Operation failed',
        _ => null,
      };

  Widget _scopePill(String id, String label) {
    final active = _scope == id;
    final providers = _providersForScope(id);
    final checking = providers.any((p) => _checkingSpace.contains(p.id));
    final unavailable = providers
        .where(
          (p) =>
              _operationIssue(p) != null ||
              (_spaceIssues.containsKey(p.id) &&
                  !_isConnectedWithoutCapacity(p)),
        )
        .length;
    final status = providers.isEmpty || checking
        ? 'Checking'
        : providers.length == 1 && _operationIssue(providers.first) != null
        ? _operationIssue(providers.first)!
        : unavailable == providers.length
        ? 'Unavailable'
        : unavailable > 0
        ? 'Partially available'
        : 'Available';
    final color = switch (status) {
      'Available' => const Color(0xFF278A49),
      'Unavailable' => const Color(0xFFD43A40),
      _ => const Color(0xFFD96B16),
    };
    return Tooltip(
      message: '$label · $status',
      child: Semantics(
        selected: active,
        child: TextButton(
          onPressed: () => setState(() => _scope = id),
          style: TextButton.styleFrom(
            foregroundColor: Colors.white,
            backgroundColor: color,
            side: BorderSide(
              color: active ? Colors.white : const Color(0x660F172A),
              width: active ? 1.8 : 1,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: const StadiumBorder(),
          ),
          child: Text(
            label,
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }

  Widget _buildBreakdown(StorageSpace space) {
    final capacityAvailable = space.totalBytes > 0;
    final measured = _scopeProviders
        .map((provider) => _breakdowns[provider.id])
        .whereType<StorageBreakdown>()
        .toList();
    final partial =
        measured.length != _scopeProviders.length ||
        measured.any((result) => !result.complete);
    String sizeLabel(int bytes, {bool isPartial = false}) {
      final value = _formatByteCount(bytes);
      return isPartial ? '$value (partial)' : value;
    }

    String categoryLabel(bool media) {
      if (measured.isEmpty) {
        return _breakdownRunning ? 'Calculating…' : 'Not calculated';
      }
      final bytes = measured.fold<int>(
        0,
        (total, result) =>
            total + (media ? result.mediaBytes : result.archiveBytes),
      );
      return sizeLabel(bytes, isPartial: partial);
    }

    final unavailable = _scopeProviders
        .where((provider) => _spaceIssues.containsKey(provider.id))
        .toList();
    final checking = _scopeProviders
        .where((provider) => _checkingSpace.contains(provider.id))
        .toList();
    final networkScope =
        _scope == 'network' || _networkProviders.any((p) => p.id == _scope);
    final heading = _scope == 'network'
        ? 'Pooled Network Storage Breakdown'
        : _scope == 'local'
        ? 'Local Storage Free Space'
        : _networkProviders.any((p) => p.id == _scope)
        ? '${_networkProviders.firstWhere((p) => p.id == _scope).label} Breakdown'
        : 'All Combined Free Space (Network + Local)';
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 390),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  heading.toUpperCase(),
                  style: const TextStyle(
                    fontSize: 13,
                    letterSpacing: .5,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFE0F7FA),
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                onPressed: _nextRingScope,
                style: TextButton.styleFrom(
                  minimumSize: Size.zero,
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text(
                  'Next Slide →',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ],
          ),
          Container(
            height: 1,
            margin: const EdgeInsets.only(top: 6, bottom: 2),
            color: Colors.white.withValues(alpha: .22),
          ),
          _statRow(
            'Available Free Space',
            capacityAvailable
                ? '${_gigabytes(space.freeBytes)} GB'
                : 'Capacity unavailable',
            const Color(0xFF6EE7B7),
            bold: true,
          ),
          for (final provider in checking)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Row(
                children: [
                  const SizedBox.square(
                    dimension: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '${provider.label} · Checking connection and capacity…',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white70,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (unavailable.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              capacityAvailable
                  ? 'Totals include available storage only.'
                  : 'No capacity data is available for this view.',
              style: const TextStyle(fontSize: 12, color: Colors.white70),
            ),
            for (final provider in unavailable)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(
                  '${provider.label} · ${_isConnectedWithoutCapacity(provider) ? 'Connected but Capacity unavailable' : _spaceIssues[provider.id]}',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFFFFE0A3),
                  ),
                ),
              ),
          ],
          _statRow(
            'Media & ISOs',
            categoryLabel(true),
            const Color(0xFFFCD34D),
          ),
          _statRow(
            'Backups & Archives',
            categoryLabel(false),
            const Color(0xFFD8B4FE),
          ),
          _statRow(
            'App temporary files',
            _cacheLoading
                ? 'Calculating…'
                : _cacheBytes == null
                ? 'Unavailable'
                : sizeLabel(_cacheBytes!),
            const Color(0xFFFDA4AF),
          ),
          TextButton.icon(
            style: TextButton.styleFrom(
              foregroundColor: Colors.white,
              backgroundColor: const Color(0xFF00666B),
              side: const BorderSide(color: Colors.white70),
            ),
            onPressed: _breakdownRunning
                ? () => setState(() {
                    _breakdownRequest++;
                    _breakdownRunning = false;
                  })
                : _calculateBreakdown,
            icon: _breakdownRunning
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.calculate_outlined, size: 18),
            label: Text(
              _breakdownRunning ? 'Cancel calculation' : 'Calculate sizes',
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _cacheBusy ? null : _clearCache,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.white.withValues(alpha: .12),
                    side: const BorderSide(color: Colors.white70),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text(
                    'CLEAR CACHE',
                    style: TextStyle(
                      fontSize: 12,
                      letterSpacing: .72,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                onPressed: () => _openStorage(
                  _scopeProviders.firstOrNull ?? widget.providers.first,
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: const Color(0xFF006064),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  elevation: 2,
                ),
                child: const Text(
                  'Browse Files',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          if (networkScope && _loading)
            const LinearProgressIndicator(minHeight: 2, color: Colors.white),
        ],
      ),
    );
  }

  String _scopeLabel() {
    if (_scope == 'local') return 'Local Free';
    if (_scope == 'network') return 'Network Free';
    for (final provider in _networkProviders) {
      if (provider.id == _scope) return '${provider.label} Free';
    }
    return 'All Combined Free';
  }

  Widget _statRow(
    String label,
    String value,
    Color color, {
    bool bold = false,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              color: Colors.white,
              fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
        ),
        Text(
          value,
          style: TextStyle(
            fontSize: 13,
            color: bold ? const Color(0xFFD1FAE5) : Colors.white,
            fontFamily: 'monospace',
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );

  void _showNavigation() => _scaffoldKey.currentState?.openDrawer();

  Widget _buildDrawer() => Drawer(
    width: math.min(290.0, MediaQuery.sizeOf(context).width * .85).toDouble(),
    backgroundColor: _surface,
    child: SafeArea(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                colors: [Color(0xFF00ACC1), Color(0xFF00838F)],
              ),
            ),
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0x2EFFFFFF),
                    borderRadius: BorderRadius.all(Radius.circular(12)),
                  ),
                  child: SizedBox(
                    width: 42,
                    height: 42,
                    child: Icon(
                      Icons.dns_outlined,
                      color: Colors.white,
                      size: 24,
                    ),
                  ),
                ),
                SizedBox(height: 12),
                Text(
                  'FileSpace',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                SizedBox(height: 2),
                Text(
                  'FileSpace VFS',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 16,
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(22, 14, 22, 6),
            child: Text(
              'DEVICE STORAGE',
              style: TextStyle(
                color: Color(0xFF64748B),
                fontSize: 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.12,
              ),
            ),
          ),
          for (final provider in widget.providers.where(
            (p) => p.id == 'local-internal' || p.id == 'local-root',
          ))
            ListTile(
              dense: true,
              minTileHeight: 48,
              minLeadingWidth: 30,
              horizontalTitleGap: 10,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 22,
                vertical: 2,
              ),
              leading: Container(
                width: 30,
                height: 30,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: provider.id == 'local-root'
                      ? const Color(0x29EF5350)
                      : const Color(0x2929B6F6),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Text(
                  provider.id == 'local-root' ? '/' : 'SD',
                  style: TextStyle(
                    color: provider.id == 'local-root'
                        ? const Color(0xFFF87171)
                        : const Color(0xFF38BDF8),
                    fontSize: provider.id == 'local-root' ? 15 : 14,
                    fontWeight: FontWeight.w700,
                    fontFamily: provider.id == 'local-root'
                        ? 'monospace'
                        : null,
                  ),
                ),
              ),
              title: Text(
                provider.label,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                provider.id == 'local-root'
                    ? '/system • /data • /mnt'
                    : '/storage/emulated/0',
                style: const TextStyle(fontSize: 13, color: Color(0xFF64748B)),
              ),
              trailing: provider.id == 'local-root'
                  ? const Text(
                      'SU',
                      style: TextStyle(
                        color: Color(0xFFFCA5A5),
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    )
                  : Text(
                      _bytes(_spaces[provider.id]?.freeBytes ?? 0),
                      style: const TextStyle(
                        color: Color(0xFF34D399),
                        fontSize: 13,
                      ),
                    ),
              onTap: () {
                Navigator.pop(context);
                _openStorage(provider);
              },
            ),
          const Divider(color: _subtleBorder),
          const Padding(
            padding: EdgeInsets.fromLTRB(22, 6, 22, 6),
            child: Text(
              'NETWORK & CLOUD MOUNTS',
              style: TextStyle(
                color: Color(0xFF64748B),
                fontSize: 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.12,
              ),
            ),
          ),
          for (final provider in _networkProviders)
            ListTile(
              dense: true,
              minTileHeight: 48,
              minLeadingWidth: 10,
              horizontalTitleGap: 10,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 22,
                vertical: 2,
              ),
              leading: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: _protocolColor(_topologyProtocol(provider)),
                  shape: BoxShape.circle,
                ),
              ),
              title: Text(provider.label, style: const TextStyle(fontSize: 16)),
              subtitle: Text(
                '${_topologyProtocol(provider)} • ${_topologyHost(provider)}:${_topologyPort(provider)}',
                style: const TextStyle(fontSize: 13, color: Color(0xFF64748B)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Text(
                _bytes(_spaces[provider.id]?.freeBytes ?? 0),
                style: const TextStyle(fontSize: 13, color: Color(0xFF34D399)),
                maxLines: 1,
              ),
              onTap: () {
                Navigator.pop(context);
                _openStorage(provider);
              },
            ),
          const Divider(color: _subtleBorder),
          const Padding(
            padding: EdgeInsets.fromLTRB(22, 6, 22, 6),
            child: Text(
              'WORKSPACES',
              style: TextStyle(
                color: Color(0xFF64748B),
                fontSize: 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.12,
              ),
            ),
          ),
          for (var i = 0; i < 5; i++)
            ListTile(
              dense: true,
              minTileHeight: 36,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 22,
                vertical: 0,
              ),
              title: Text(
                ['Overview', 'Explorer', 'Dual Pane', 'Mount', 'Settings'][i],
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              onTap: () {
                Navigator.pop(context);
                _selectTab(i);
              },
            ),
          ListTile(
            dense: true,
            minTileHeight: 36,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 22,
              vertical: 0,
            ),
            title: const Text(
              '+ Add NAS / Remote Storage',
              style: TextStyle(
                color: Color(0xFF38BDF8),
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            onTap: () {
              Navigator.pop(context);
              _showAddRemote();
            },
          ),
        ],
      ),
    ),
  );

  Widget _tabContent(int index) => switch (index) {
    0 => _buildOverview(),
    1 => _buildExplorer(),
    2 => _buildDualPane(),
    3 => _buildTopology(),
    _ => _buildSettings(),
  };

  Widget _buildOverview() {
    final space = _scopeSpace;
    final percent = space.totalBytes > 0
        ? (100 * space.freeFraction).round()
        : 0;
    return ListView(
      padding: EdgeInsets.fromLTRB(
        MediaQuery.sizeOf(context).width >= 680 ? 24 : 14,
        16,
        MediaQuery.sizeOf(context).width >= 680 ? 24 : 14,
        22,
      ),
      children: [
        Semantics(
          button: true,
          label: 'Search files across all storages',
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => widget.onOpenSearch?.call(''),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
              decoration: BoxDecoration(
                color: _surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: _subtleBorder),
              ),
              child: const Row(
                children: [
                  Icon(Icons.search, color: Color(0xFF94A3B8), size: 24),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Search all storages',
                      style: TextStyle(fontSize: 15, color: Color(0xFF94A3B8)),
                    ),
                  ),
                  Icon(Icons.tune_rounded, color: Color(0xFF64748B), size: 20),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
        _buildRingCard(space, percent),
        const SizedBox(height: 18),
        const Text(
          'Browse by category',
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 10),
        LayoutBuilder(
          builder: (context, constraints) {
            final columns = constraints.maxWidth >= 720 ? 5 : 2;
            final categories = <(String, IconData, Color)>[
              ('Photos', Icons.photo_library_rounded, const Color(0xFFF472B6)),
              ('Videos', Icons.video_library_rounded, const Color(0xFFFB923C)),
              ('Music', Icons.library_music_rounded, const Color(0xFFA78BFA)),
              ('Apps', Icons.apps_rounded, const Color(0xFF38BDF8)),
              ('Docs', Icons.description_rounded, const Color(0xFF34D399)),
            ];
            return GridView.builder(
              itemCount: categories.length,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                mainAxisExtent: 82,
              ),
              itemBuilder: (context, index) {
                final category = categories[index];
                return Material(
                  color: _surface,
                  borderRadius: BorderRadius.circular(16),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () =>
                        widget.onOpenSearch?.call(category.$1.toLowerCase()),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: _subtleBorder),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              color: category.$3.withValues(alpha: .14),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Icon(
                              category.$2,
                              size: 27,
                              color: category.$3,
                            ),
                          ),
                          const SizedBox(width: 13),
                          Expanded(
                            child: Text(
                              category.$1,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          const Icon(
                            Icons.chevron_right,
                            color: Color(0xFF64748B),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          },
        ),
      ],
    );
  }

  Widget _buildRingCard(StorageSpace space, int percent) {
    final capacityAvailable = space.totalBytes > 0;
    final free = space.freeFraction * 100;
    final ringColor = !capacityAvailable
        ? const Color(0xFF94A3B8)
        : free >= 71
        ? const Color(0xFF34D399)
        : free >= 51
        ? const Color(0xFFFACC15)
        : free >= 26
        ? const Color(0xFFFB923C)
        : const Color(0xFFEF4444);
    final ring = StorageRing(
      freeFraction: space.freeFraction,
      centerTitle: capacityAvailable ? '$percent' : '—',
      centerSuffix: capacityAvailable ? '%' : '',
      centerSubtitle: capacityAvailable
          ? '${_gigabytes(space.freeBytes, decimals: 2)} Gb\n/ ${_gigabytes(space.totalBytes, decimals: 2)} Gb'
          : 'Capacity\nunavailable',
      centerLabel: _scopeLabel(),
      activeColor: ringColor,
      trackColor: Colors.white.withValues(alpha: .25),
      size: MediaQuery.sizeOf(context).width >= 680 ? 204 : 176,
      strokeWidth: 11,
      centerTitleSize: 38,
      centerSuffixSize: 17,
    );
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF00ACC1), Color(0xFF0097A7), Color(0xFF00838F)],
        ),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: Color(0x29FFFFFF)),
        boxShadow: const [
          BoxShadow(
            color: Colors.black26,
            blurRadius: 16,
            offset: Offset(0, 5),
          ),
        ],
      ),
      child: Column(
        children: [
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final scope in _ringScopes)
                _scopePill(scope, _scopeName(scope)),
            ],
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) => constraints.maxWidth >= 680
                ? Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      ring,
                      Flexible(child: _buildBreakdown(space)),
                    ],
                  )
                : Column(
                    children: [
                      ring,
                      const SizedBox(height: 12),
                      _buildBreakdown(space),
                    ],
                  ),
          ),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 7,
            children: [
              for (final scope in _ringScopes)
                Semantics(
                  button: true,
                  selected: scope == _scope,
                  label: _scopeName(scope),
                  child: GestureDetector(
                    onTap: () => setState(() => _scope = scope),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      width: scope == _scope ? 22 : 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: scope == _scope
                            ? Colors.white
                            : Colors.white.withValues(alpha: .36),
                        borderRadius: BorderRadius.circular(99),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  String _scopeName(String id) {
    if (id == 'all') return 'All Combined';
    if (id == 'network') return 'Network';
    if (id == 'local') return 'Local';
    return widget.providers
            .where((provider) => provider.id == id)
            .firstOrNull
            ?.label ??
        id;
  }

  Widget _buildExplorer() {
    final entries = widget.providers
        .where(
          (p) => switch (_filter) {
            'NETWORK' =>
              p.id != 'local-internal' &&
                  p.id != 'local-root' &&
                  p.id != 'local-vault',
            'DEVICE' => p.id == 'local-internal' || p.id == 'local-vault',
            _ => p.id != 'local-root',
          },
        )
        .toList();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          runSpacing: 12,
          children: [
            const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'CONFIGURED STORAGE NODES',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    letterSpacing: .84,
                    color: Color(0xFFCBD5E1),
                  ),
                ),
                SizedBox(height: 3),
                Text(
                  'Select a node to browse files and folders.',
                  style: TextStyle(fontSize: 14, color: Color(0xFF94A3B8)),
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              children: [
                for (final filter in ['ALL', 'NETWORK', 'DEVICE'])
                  _filterPill(filter),
              ],
            ),
          ],
        ),
        const SizedBox(height: 16),
        LayoutBuilder(
          builder: (context, constraints) {
            final crossAxisCount = constraints.maxWidth >= 960
                ? 3
                : constraints.maxWidth >= 640
                ? 2
                : 1;
            return GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: entries.length,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: crossAxisCount,
                crossAxisSpacing: 14,
                mainAxisSpacing: 14,
                mainAxisExtent: 168,
              ),
              itemBuilder: (context, index) => _endpointCard(entries[index]),
            );
          },
        ),
      ],
    );
  }

  Widget _buildSettings() {
    final settings = widget.settings;
    Widget section(String title, List<Widget> children) => Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
      decoration: BoxDecoration(
        color: _surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _subtleBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title.toUpperCase(),
            style: const TextStyle(
              color: Color(0xFFCBD5E1),
              fontSize: 14,
              fontWeight: FontWeight.w700,
              letterSpacing: .65,
            ),
          ),
          const SizedBox(height: 12),
          ...children.map(
            (child) => Material(type: MaterialType.transparency, child: child),
          ),
        ],
      ),
    );
    Widget dropdown(
      String label,
      String key,
      String value,
      List<(String, String)> options,
    ) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final selectorWidth = math.max(145.0, constraints.maxWidth * .55);
          return Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: selectorWidth,
                child: PopupMenuButton<String>(
                  initialValue: options.any((item) => item.$1 == value)
                      ? value
                      : options.first.$1,
                  position: PopupMenuPosition.under,
                  offset: const Offset(0, 6),
                  color: const Color(0xFF2C3446),
                  elevation: 14,
                  menuPadding: const EdgeInsets.all(6),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: const BorderSide(color: Color(0xFF3D485E)),
                  ),
                  constraints: BoxConstraints(
                    minWidth: selectorWidth,
                    maxWidth: selectorWidth,
                    maxHeight: 260,
                  ),
                  onSelected: (selected) => widget.onSettingsChanged?.call({
                    ...settings,
                    key: selected,
                  }),
                  itemBuilder: (context) => [
                    for (final option in options)
                      PopupMenuItem(
                        value: option.$1,
                        height: 45,
                        padding: EdgeInsets.zero,
                        child: Center(
                          child: SizedBox(
                            height: 41,
                            width: double.infinity,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: option.$1 == value
                                    ? const Color(0x2400BCD4)
                                    : Colors.transparent,
                                border: Border.all(
                                  color: option.$1 == value
                                      ? const Color(0x5900BCD4)
                                      : Colors.transparent,
                                ),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  option.$2,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: option.$1 == value
                                        ? Colors.white
                                        : const Color(0xFFF1F5F9),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 38),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: _card,
                      border: Border.all(color: const Color(0xFF3D485E)),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            options
                                .firstWhere(
                                  (item) => item.$1 == value,
                                  orElse: () => options.first,
                                )
                                .$2,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        const Text(
                          '▾',
                          style: TextStyle(
                            fontSize: 12,
                            color: Color(0xFFF1F5F9),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
    Widget toggle(String label, String key, bool fallback) =>
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          value: settings[key] as bool? ?? fallback,
          onChanged: (value) =>
              widget.onSettingsChanged?.call({...settings, key: value}),
        );

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'SETTINGS',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  letterSpacing: .84,
                  color: Color(0xFFCBD5E1),
                ),
              ),
              SizedBox(height: 3),
              Text(
                'Customize FileSpace appearance and behavior.',
                style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
              ),
            ],
          ),
        ),
        section('Appearance', [
          dropdown(
            'Theme',
            'theme',
            settings['theme'] as String? ?? 'dark',
            const [('dark', 'Dark')],
          ),
          dropdown(
            'Accent color',
            'accent',
            settings['accent'] as String? ?? 'cyan',
            const [
              ('cyan', 'Cyan (default)'),
              ('blue', 'Blue'),
              ('purple', 'Purple'),
              ('green', 'Green'),
              ('orange', 'Orange'),
            ],
          ),
        ]),
        section('File browsing', [
          toggle('Show hidden files', 'showHidden', false),
          dropdown(
            'Sort files by',
            'sortBy',
            settings['sortBy'] as String? ?? 'name',
            const [
              ('name', 'Name'),
              ('modified', 'Date modified'),
              ('size', 'Size'),
              ('type', 'Type'),
            ],
          ),
          dropdown(
            'List layout',
            'layout',
            settings['layout'] as String? ?? 'list',
            const [
              ('list', 'List'),
              ('compact', 'Compact list'),
              ('grid', 'Grid'),
            ],
          ),
        ]),
        section('File operations', [
          toggle('Confirm before deleting', 'confirmDelete', true),
          dropdown(
            'When a file already exists',
            'overwrite',
            settings['overwrite'] as String? ?? 'ask',
            const [
              ('ask', 'Ask every time'),
              ('replace', 'Replace existing'),
              ('keep-both', 'Keep both files'),
            ],
          ),
        ]),
        section('Media', [
          toggle('Allow background audio playback', 'backgroundAudio', true),
          toggle('Remember playback position', 'rememberPosition', true),
        ]),
        section('Vault Storage', [
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text(
              'Enable vault in Explorer',
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            value: widget.vaultEnabled,
            onChanged: widget.onVaultToggle,
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              widget.vaultConfigured
                  ? (widget.vaultUnlocked
                        ? 'Vault is unlocked'
                        : 'Vault is locked')
                  : 'Unlock method not set',
              style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 13),
            ),
            subtitle: const Text(
              'Files are not encrypted. Access is gated in FileSpace.',
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
            ),
          ),
          if (widget.vaultConfigured)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(
                'Unlock method: ${widget.vaultCredentialType == 'pin' ? 'PIN' : 'Password'}',
                style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 13),
              ),
              trailing: TextButton(
                onPressed: widget.vaultUnlocked
                    ? widget.onVaultCredentialChange
                    : null,
                child: const Text('Change'),
              ),
            ),
          if (widget.vaultConfigured)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text(
                'Delete all vault contents',
                style: TextStyle(color: Color(0xFFFCA5A5), fontSize: 13),
              ),
              subtitle: const Text(
                'Permanently remove every file and folder.',
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
              ),
              trailing: IconButton(
                tooltip: 'Delete all vault contents',
                onPressed: widget.vaultUnlocked
                    ? widget.onVaultDeleteContents
                    : null,
                icon: const Icon(
                  Icons.delete_forever_outlined,
                  color: Color(0xFFFCA5A5),
                ),
              ),
            ),
        ]),
        section('About', [
          const ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              'FileSpace version',
              style: TextStyle(color: Colors.white, fontSize: 14),
            ),
            trailing: Text(
              '1.0.0',
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text(
              'App permissions',
              style: TextStyle(color: Colors.white, fontSize: 14),
            ),
            trailing: TextButton(
              onPressed: widget.onShowPermissions,
              child: const Text('View'),
            ),
          ),
        ]),
      ],
    );
  }

  Widget _filterPill(String filter) {
    final active = _filter == filter;
    return OutlinedButton(
      onPressed: () => setState(() => _filter = filter),
      style: OutlinedButton.styleFrom(
        foregroundColor: active
            ? const Color(0xFF67E8F9)
            : const Color(0xFF94A3B8),
        backgroundColor: active ? const Color(0x2E1DA8CE) : _surface,
        side: BorderSide(
          color: active ? const Color(0x731DA8CE) : _subtleBorder,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
      child: Text(
        filter == 'NETWORK'
            ? 'Network / Cloud'
            : filter[0] + filter.substring(1).toLowerCase(),
      ),
    );
  }

  Widget _endpointCard(StorageProvider provider) {
    final space = _spaces[provider.id];
    final config = widget.endpointConfigs[provider.id];
    final isVault = provider.id == 'local-vault';
    final network =
        !isVault &&
        provider.id != 'local-internal' &&
        provider.id != 'local-root';
    final protocol =
        config?['protocol'] as String? ??
        (provider.id == 'local-internal'
            ? 'LOCAL'
            : provider.id == 'local-root'
            ? 'ROOT'
            : isVault
            ? 'VAULT'
            : provider.id.split('-').first.toUpperCase());
    final host = provider.id == 'local-internal'
        ? '/storage/emulated/0'
        : provider.id == 'local-root'
        ? '/'
        : isVault
        ? 'On this device'
        : '${config?['host'] ?? provider.id}${config?['port'] == null ? '' : ':${config!['port']}'}';
    final tint = network ? _protocolColor(protocol) : const Color(0xFF29B6F6);
    final icon = switch (protocol) {
      'LOCAL' => Icons.phone_android,
      'ROOT' => Icons.folder_special_outlined,
      'SMB' => Icons.dns_outlined,
      'FTP' || 'FTPS' => Icons.cloud_download_outlined,
      'SFTP' => Icons.terminal_outlined,
      'WebDAV' => Icons.cloud_queue_outlined,
      'CLOUD' => Icons.cloud_outlined,
      'VAULT' => Icons.folder_special_outlined,
      _ => Icons.dns_outlined,
    };
    final capacityAvailable = space != null && space.totalBytes > 0;
    final percent = !capacityAvailable ? 0.0 : space.freeFraction;
    final occupied = 1 - percent;
    return Material(
      color: _surface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openStorage(provider),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _subtleBorder),
            boxShadow: const [
              BoxShadow(
                color: Colors.black26,
                blurRadius: 14,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: tint.withValues(alpha: .14),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white12),
                    ),
                    child: Icon(icon, color: tint),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          provider.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          host,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF94A3B8),
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  _protocolTag(protocol, tint),
                  if ((network && protocol != 'CLOUD') || isVault) ...[
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 34,
                      height: 34,
                      child: IconButton(
                        tooltip: isVault
                            ? 'Change Vault Storage PIN or password'
                            : 'Edit NAS authentication and settings',
                        padding: EdgeInsets.zero,
                        onPressed: isVault
                            ? (widget.vaultUnlocked
                                  ? widget.onVaultCredentialChange
                                  : null)
                            : config == null
                            ? _showAddRemote
                            : () => _showAddRemote(initial: config),
                        icon: const Icon(Icons.settings_outlined, size: 20),
                        style: IconButton.styleFrom(
                          foregroundColor: const Color(0xFF94A3B8),
                          backgroundColor: _card,
                          side: const BorderSide(color: _subtleBorder),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (network || isVault) ...[
                    const SizedBox(width: 5),
                    SizedBox(
                      width: 34,
                      height: 34,
                      child: IconButton(
                        tooltip: isVault
                            ? widget.vaultUnlocked
                                  ? 'Lock Vault Storage'
                                  : 'Vault Storage is locked'
                            : 'Remove storage connection',
                        padding: EdgeInsets.zero,
                        onPressed: isVault
                            ? (widget.vaultUnlocked ? widget.onVaultLock : null)
                            : () => _confirmRemoveRemote(provider),
                        icon: Icon(
                          isVault
                              ? Icons.lock_outline_rounded
                              : Icons.delete_outline_rounded,
                          size: 20,
                        ),
                        style: IconButton.styleFrom(
                          foregroundColor: isVault
                              ? const Color(0xFF7DD3FC)
                              : const Color(0xFFF28B82),
                          backgroundColor: isVault
                              ? const Color(0x1429B6F6)
                              : const Color(0x14EF5350),
                          side: BorderSide(
                            color: isVault
                                ? const Color(0x4738BDF8)
                                : const Color(0x47EF5350),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 14),
              Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          !capacityAvailable
                              ? 'Capacity unavailable'
                              : '${_gigabytes(space.freeBytes, decimals: 2)} GB Available Free (${(100 * percent).round()}%)',
                          style: const TextStyle(
                            color: Color(0xFF34D399),
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Text(
                        !capacityAvailable
                            ? 'Unknown'
                            : '${_gigabytes(space.totalBytes, decimals: 2)} GB',
                        style: const TextStyle(
                          color: Color(0xFF64748B),
                          fontSize: 11,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(99),
                    child: LinearProgressIndicator(
                      value: capacityAvailable ? occupied.clamp(0.0, 1.0) : 0.0,
                      minHeight: 7,
                      backgroundColor: const Color(0xFF141821),
                      color: tint,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.only(top: 10),
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: Color(0x0FFFFFFF))),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${config?['protocol'] ?? protocol} • ${config?['mountPath'] ?? host}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFF64748B),
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    if (space != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Text(
                          'Used ${_gigabytes(isVault ? (_usedBytes[provider.id] ?? 0) : space.usedBytes, decimals: 2)} GB',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF94A3B8),
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    TextButton(
                      onPressed: () => _openStorage(provider),
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFF38BDF8),
                        padding: const EdgeInsets.only(left: 8),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      child: const Text('Open Folder →'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _protocolTag(String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .13),
      border: Border.all(color: color.withValues(alpha: .35)),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      text,
      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: color),
    ),
  );

  Future<void> _confirmRemoveRemote(StorageProvider provider) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Remove storage?'),
        content: Text(
          'Remove “${provider.label}” from FileSpace? The files on that storage will not be deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.onRemoveRemote?.call(provider.id);
      await _refreshSpace();
    }
  }

  Widget _buildDualPane() => DualPaneScreen(
    key: ValueKey('${_leftPaneProviderId ?? ''}:${_rightPaneProviderId ?? ''}'),
    providers: widget.providers,
    initialLeftProviderId: _leftPaneProviderId,
    initialRightProviderId: _rightPaneProviderId,
    initialLeftPath:
        widget.endpointConfigs[_leftPaneProviderId]?['mountPath'] as String?,
    initialRightPath:
        widget.endpointConfigs[_rightPaneProviderId]?['mountPath'] as String?,
    providerRootPaths: {
      for (final endpoint in widget.endpointConfigs.entries)
        if (endpoint.value['mountPath'] is String)
          endpoint.key: endpoint.value['mountPath'] as String,
    },
    onOpenFile: widget.onOpenFile,
    onTransfer: widget.onTransfer,
    onEntryAction: widget.onEntryAction,
    showHiddenFiles: widget.settings['showHidden'] == true,
    sortBy: widget.settings['sortBy'] as String? ?? 'name',
    listLayout: widget.settings['layout'] as String? ?? 'list',
  );

  List<StorageProvider> get _topologyProviders => _networkProviders
      .where(
        (provider) =>
            widget.endpointConfigs[provider.id]?['protocol'] != 'CLOUD',
      )
      .toList();

  String _topologyProtocol(StorageProvider provider) =>
      widget.endpointConfigs[provider.id]?['protocol'] as String? ??
      provider.id.split('-').first.toUpperCase();

  String _topologyHost(StorageProvider provider) =>
      widget.endpointConfigs[provider.id]?['host'] as String? ?? provider.id;

  int _topologyPort(StorageProvider provider) =>
      (widget.endpointConfigs[provider.id]?['port'] as num?)?.toInt() ?? 0;

  Color _topologyColor(StorageProvider provider) =>
      _protocolColor(_topologyProtocol(provider));

  Widget _buildTopology() {
    final nodes = _topologyProviders;
    final selected =
        nodes
            .where((provider) => provider.id == _selectedTopologyId)
            .firstOrNull ??
        nodes.firstOrNull;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 140),
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: _surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _subtleBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 12,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                runSpacing: 12,
                children: [
                  const Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'PROTOCOL & NETWORK DIAGNOSTICS MAP',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          letterSpacing: .84,
                          color: Color(0xFFCBD5E1),
                        ),
                      ),
                      SizedBox(height: 3),
                      Text(
                        'Scan the connected local network for devices and common service ports, or inspect configured storage endpoints.',
                        style: TextStyle(
                          fontSize: 14,
                          color: Color(0xFF94A3B8),
                        ),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _topologyActionButton(
                        _lanScanInProgress ? 'Scanning…' : 'Scan Local Network',
                        onPressed: _lanScanInProgress ? null : _showLanDevices,
                      ),
                      _topologyActionButton(
                        '+ Add Cloud Folder',
                        onPressed: widget.onAddCloudFolder,
                      ),
                      _topologyActionButton(
                        '+ Add Node',
                        onPressed: _showAddRemote,
                        primary: true,
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: _appBg,
                  border: Border.all(color: _subtleBorder),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 230),
                  padding: const EdgeInsets.fromLTRB(2, 12, 2, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      _buildTopologyRoot(),
                      if (nodes.isEmpty)
                        _buildTopologyEmptyState()
                      else
                        _buildTopologyBranches(nodes, selected),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 28),
              _buildLanResults(),
              const SizedBox(height: 16),
              _buildTopologyInspector(selected),
            ],
          ),
        ),
      ],
    );
  }

  Widget _topologyActionButton(
    String label, {
    required VoidCallback? onPressed,
    bool primary = false,
  }) => OutlinedButton(
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      backgroundColor: primary ? const Color(0xFF0284C7) : _card,
      foregroundColor: primary ? Colors.white : const Color(0xFFF1F5F9),
      side: BorderSide(
        color: primary ? const Color(0xFF0369A1) : _subtleBorder,
        width: 1,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    ),
    child: Text(label),
  );

  Widget _buildTopologyRoot() => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 330),
      child: SizedBox(
        width: double.infinity,
        child: Container(
          constraints: const BoxConstraints(minHeight: 68),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0x291DA8CE), Color(0xFF232A38)],
              stops: [0, .72],
            ),
            border: Border.all(color: const Color(0xB81DA8CE)),
            borderRadius: BorderRadius.circular(16),
            boxShadow: const [
              BoxShadow(
                color: Color(0x121DA8CE),
                blurRadius: 0,
                spreadRadius: 4,
              ),
            ],
          ),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: const Color(0x2E1DA8CE),
                  border: Border.all(color: const Color(0x7367E8F9)),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: const Text(
                  'F',
                  style: TextStyle(
                    color: Color(0xFF67E8F9),
                    fontSize: 21,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    'FileSpace',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 3),
                  Text(
                    'This device',
                    style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _buildTopologyEmptyState() => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.all(16),
    decoration: ShapeDecoration(
      shape: _DashedRoundedRectangleBorder(
        color: const Color(0xFF3D485E),
        radius: 12,
      ),
    ),
    child: const Text(
      'No network storage nodes connected',
      textAlign: TextAlign.center,
      style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
    ),
  );

  Widget _buildTopologyBranches(
    List<StorageProvider> nodes,
    StorageProvider? selected,
  ) => Padding(
    padding: const EdgeInsets.only(top: 18),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 330),
        child: SizedBox(
          width: double.infinity,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                top: -18,
                bottom: 26,
                left: 0,
                right: 0,
                child: Center(
                  child: SizedBox(
                    width: 2,
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0xFF1DA8CE), Color(0x3894A3B8)],
                        ),
                      ),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var index = 0; index < nodes.length; index++) ...[
                    if (index > 0) const SizedBox(height: 12),
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          top: -12,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: SizedBox(
                              width: 2,
                              height: 12,
                              child: ColoredBox(
                                color: _topologyColor(nodes[index]),
                              ),
                            ),
                          ),
                        ),
                        _buildTopologyEndpoint(nodes[index], selected),
                      ],
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _buildTopologyEndpoint(
    StorageProvider node,
    StorageProvider? selected,
  ) {
    final color = _topologyColor(node);
    final config = widget.endpointConfigs[node.id] ?? const {};
    final isSelected = selected?.id == node.id;
    final freeGb = (_spaces[node.id]?.freeBytes ?? 0) / (1024 * 1024 * 1024);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => _selectedTopologyId = node.id),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            color: isSelected ? const Color(0xFF2C3446) : _card,
            border: Border.all(color: color, width: 1.5),
            borderRadius: BorderRadius.circular(14),
            boxShadow: isSelected
                ? const [
                    BoxShadow(
                      color: Color(0x2167E8F9),
                      blurRadius: 0,
                      spreadRadius: 3,
                    ),
                  ]
                : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LayoutBuilder(
                builder: (context, constraints) => Row(
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth * .72,
                      ),
                      child: _topologyLinkChip(
                        '${config['route'] ?? 'LAN'} · ${_topologyProtocol(node)}',
                        color,
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Spacer(),
                    Text(
                      _operationIssue(node) ??
                          (_checkingSpace.contains(node.id)
                              ? 'Checking'
                              : _spaceIssues.containsKey(node.id) &&
                                    !_isConnectedWithoutCapacity(node)
                              ? 'Unavailable'
                              : 'Connected'),
                      style: TextStyle(
                        color: _operationIssue(node) != null ||
                                _spaceIssues.containsKey(node.id) &&
                                    !_isConnectedWithoutCapacity(node)
                            ? const Color(0xFFFCA5A5)
                            : const Color(0xFF34D399),
                        fontSize: 10,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                node.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${_topologyHost(node)}:${_topologyPort(node)} · ${freeGb.toStringAsFixed(1)} GB free',
                softWrap: true,
                style: const TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 10,
                  height: 1.4,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _topologyLinkChip(String label, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      border: Border.all(color: color),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Text(
      label,
      softWrap: true,
      style: TextStyle(
        color: color,
        fontFamily: 'monospace',
        fontSize: 10,
        fontWeight: FontWeight.w700,
        height: 1.25,
      ),
    ),
  );

  Widget _buildLanResults() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    decoration: BoxDecoration(
      color: _card,
      border: Border.all(color: const Color(0xFF3D485E)),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_lanScanInProgress)
          const Text(
            'Checking common file-sharing and management ports on this private LAN /24 subnet…',
            style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
          )
        else if (_lanScanError != null)
          Text(
            _lanScanError!,
            style: const TextStyle(fontSize: 13, color: Color(0xFFFCA5A5)),
          )
        else if (!_lanScanPerformed)
          const Text(
            'Local network scan has not been run.',
            style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
          )
        else if (_discoveredLanDevices.isEmpty)
          const Text(
            'No devices responded on the scanned service ports.',
            style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
          )
        else ...[
          Text(
            '${_discoveredLanDevices.length} device(s) responded',
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 22),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (
                var index = 0;
                index < _discoveredLanDevices.length;
                index++
              ) ...[
                if (index > 0) const SizedBox(height: 8),
                _buildDiscoveredDevice(_discoveredLanDevices[index]),
              ],
            ],
          ),
          const SizedBox(height: 24),
          const Text(
            'Select a service to prefill its connection. A responding port is a candidate service; configure credentials and connect to verify it.',
            style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
          ),
        ],
      ],
    ),
  );

  Widget _buildDiscoveredDevice(Map<String, dynamic> device) {
    final ports = device['ports'] as List<dynamic>? ?? [];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: _surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _subtleBorder),
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 12,
        children: [
          Text(
            '${device['ip']}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontFamily: 'monospace',
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            'Open ports: ${ports.map(_discoveredPortLabel).join(', ')}',
            style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final portValue in ports)
                if (_discoveredProtocol(portValue) case final protocol?)
                  _topologyActionButton(
                    'Add $protocol',
                    onPressed: () => _showAddRemote(
                      initial: {
                        'host': '${device['ip']}',
                        'port': portValue,
                        'protocol': protocol,
                        'name': '$protocol ${device['ip']}',
                        'mountPath': '/',
                      },
                    ),
                  ),
            ],
          ),
        ],
      ),
    );
  }

  String _discoveredPortLabel(dynamic portValue) {
    final port = portValue is num
        ? portValue.toInt()
        : int.tryParse('$portValue');
    final label = switch (port) {
      445 || 139 => ' (SMB)',
      22 => ' (SSH/SFTP)',
      21 => ' (FTP)',
      _ => '',
    };
    return '$portValue$label';
  }

  String? _discoveredProtocol(dynamic portValue) {
    final port = portValue is num
        ? portValue.toInt()
        : int.tryParse('$portValue');
    return switch (port) {
      445 => 'SMB',
      22 => 'SFTP',
      21 => 'FTP',
      80 || 443 || 5000 || 5001 || 5005 || 8080 => 'WebDAV',
      _ => null,
    };
  }

  Widget _buildTopologyInspector(StorageProvider? provider) {
    final panelDecoration = BoxDecoration(
      color: _card,
      border: Border.all(color: const Color(0xFF3D485E)),
      borderRadius: BorderRadius.circular(14),
    );
    if (provider == null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: panelDecoration,
        child: const Text(
          'No remote storage connections.',
          style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
        ),
      );
    }
    final config =
        widget.endpointConfigs[provider.id] ?? const <String, dynamic>{};
    final user = (config['username'] as String?)?.trim();
    final protocol =
        config['protocol'] as String? ?? _topologyProtocol(provider);
    final dialect = protocol.toUpperCase() == 'SMB'
        ? config['dialect'] as String? ?? protocol
        : protocol;
    final freeGb =
        (_spaces[provider.id]?.freeBytes ?? 0) / (1024 * 1024 * 1024);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: panelDecoration,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 14,
        spacing: 14,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: _topologyColor(provider),
                      shape: BoxShape.circle,
                    ),
                  ),
                  Text(
                    provider.label,
                    style: const TextStyle(
                      fontSize: 14,
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  _topologyInspectorTag(dialect, protocol),
                  Text(
                    '${freeGb.toStringAsFixed(1)} GB Free',
                    style: const TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: Color(0xFF34D399),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              Text(
                'Endpoint: ${_topologyHost(provider)}:${_topologyPort(provider)} • Auth: ${(config['authMode'] ?? 'password').toString().toUpperCase()} (${user?.isNotEmpty == true ? user : 'guest'}) • Path: ${config['mountPath'] ?? '/'}',
                style: const TextStyle(
                  fontSize: 11,
                  fontFamily: 'monospace',
                  color: Color(0xFF94A3B8),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (protocol != 'CLOUD')
                _topologyActionButton(
                  'Edit Auth / Options',
                  onPressed: () => _showAddRemote(initial: config),
                ),
              _topologyActionButton(
                'Mount Left Pane',
                onPressed: () => _mountTopologyProvider(provider, 0),
              ),
              _topologyActionButton(
                'Mount Right Pane',
                onPressed: () => _mountTopologyProvider(provider, 1),
                primary: true,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _topologyInspectorTag(String label, String protocol) {
    final protocolColor = switch (protocol) {
      'SMB' => const Color(0xFFFCD34D),
      'FTP' || 'FTPS' => const Color(0xFFFDBA74),
      'SFTP' => const Color(0xFF5EEAD4),
      'WebDAV' => const Color(0xFFE879F9),
      _ => const Color(0xFF7DD3FC),
    };
    final baseColor = _topologyColorForProtocol(protocol);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: baseColor.withValues(alpha: .16),
        border: Border.all(color: baseColor.withValues(alpha: .35)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: protocolColor,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Color _topologyColorForProtocol(String protocol) => switch (protocol) {
    'SMB' => const Color(0xFFFFB300),
    'FTP' || 'FTPS' => const Color(0xFFFF7043),
    'SFTP' => const Color(0xFF00BFA5),
    'WebDAV' => const Color(0xFFAB47BC),
    _ => const Color(0xFF29B6F6),
  };
}

class _DashedRoundedRectangleBorder extends ShapeBorder {
  final Color color;
  final double radius;

  const _DashedRoundedRectangleBorder({
    required this.color,
    required this.radius,
  });

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.zero;

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)));

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)));

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(rect.deflate(.5), Radius.circular(radius)),
      );
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final nextDashEnd = distance + 4.0;
        final end = nextDashEnd < metric.length ? nextDashEnd : metric.length;
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + 3.0;
      }
    }
  }

  @override
  ShapeBorder scale(double t) =>
      _DashedRoundedRectangleBorder(color: color, radius: radius * t);
}
