import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';
import '../widgets/storage_ring.dart';
import 'dual_pane_screen.dart';
import 'single_storage_screen.dart';

const _appBg = Color(0xFF12151C);
const _surface = Color(0xFF1B202B);
const _card = Color(0xFF232A38);
const _subtleBorder = Color(0xFF2E3646);
const _cyan = Color(0xFF1DA8CE);

class HomeScreen extends StatefulWidget {
  final List<StorageProvider> providers;
  final Map<String, Map<String, dynamic>> endpointConfigs;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry)? onOpenFile;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry, String action)? onEntryAction;
  final Future<void> Function(StorageProvider source, RemoteEntry entry, StorageProvider target, String destination, bool move)? onTransfer;
  final Future<void> Function(Map<String, dynamic> config, String password, String privateKey)? onAddRemote;
  final Future<List<String>> Function(String host, String username, String password, String domain)? onFindSmbShares;
  final Future<List<Map<String, dynamic>>> Function()? onDiscoverLan;
  final Future<void> Function()? onAddCloudFolder;
  final ValueChanged<String>? onOpenSearch;
  final Map<String, dynamic> settings;
  final ValueChanged<Map<String, dynamic>>? onSettingsChanged;
  final Future<void> Function(String endpointId)? onRemoveRemote;
  final bool vaultEnabled;
  final bool vaultUnlocked;
  final bool vaultConfigured;
  final Future<void> Function(bool enabled)? onVaultToggle;
  final Future<void> Function()? onVaultPasswordAction;
  final Future<void> Function()? onShowPermissions;

  const HomeScreen({
    super.key,
    required this.providers,
    this.endpointConfigs = const {},
    this.onOpenFile,
    this.onEntryAction,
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
    this.onVaultToggle,
    this.onVaultPasswordAction,
    this.onShowPermissions,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final Map<String, StorageSpace> _spaces = {};
  bool _loading = true;
  int _tab = 0;
  final Set<int> _visitedTabs = {0};
  String _scope = 'all';
  String _filter = 'ALL';
  String? _selectedTopologyId;
  List<Map<String, dynamic>> _discoveredLanDevices = [];
  bool _lanScanPerformed = false;
  String? _leftPaneProviderId;
  String? _rightPaneProviderId;

  @override
  void initState() {
    super.initState();
    _refreshSpace();
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.providers.length != widget.providers.length) _refreshSpace();
  }

  Future<void> _refreshSpace() async {
    if (mounted) setState(() => _loading = true);
    final spaces = <String, StorageSpace>{};
    for (final provider in widget.providers.where((p) => p.id != 'local-root')) {
      try {
        spaces[provider.id] = await provider.getFreeSpace();
      } catch (_) {
        // Keep showing the connected endpoint even when its capacity is unknown.
      }
    }
    if (!mounted) return;
    setState(() {
      _spaces
        ..clear()
        ..addAll(spaces);
      _loading = false;
    });
  }

  List<StorageProvider> get _networkProviders => widget.providers
      .where((p) => p.id != 'local-internal' && p.id != 'local-root' && p.id != 'local-vault')
      .toList();

  List<String> get _ringScopes => [
    'all',
    if (_networkProviders.isNotEmpty) 'network',
    ..._networkProviders.map((provider) => provider.id),
    if (widget.providers.any((provider) => provider.id == 'local-internal')) 'local',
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

  List<StorageProvider> get _scopeProviders {
    if (_scope == 'local') {
      return widget.providers.where((p) => p.id == 'local-internal').toList();
    }
    if (_scope == 'network') return _networkProviders;
    final selected = widget.providers.where((p) => p.id == _scope).toList();
    if (selected.isNotEmpty) return selected;
    return widget.providers.where((p) => p.id == 'local-internal' || _networkProviders.contains(p)).toList();
  }

  StorageSpace get _scopeSpace {
    var total = 0;
    var free = 0;
    for (final provider in _scopeProviders) {
      final space = _spaces[provider.id];
      if (space == null) continue;
      total += space.totalBytes;
      free += space.freeBytes;
    }
    return StorageSpace(totalBytes: total, freeBytes: math.min(total, free).toInt());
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

  Widget _remoteField(String label, TextEditingController controller, {bool obscure = false, TextInputType? keyboardType, String? hint, int maxLines = 1}) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label.toUpperCase(), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .5, color: Color(0xFF94A3B8))),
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
              contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF3D485E))),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: _cyan, width: 1.4)),
            ),
          ),
        ],
      );

  Future<void> _showAddRemote({Map<String, dynamic>? initial}) async {
    final name = TextEditingController(text: initial?['name'] as String? ?? '');
    final host = TextEditingController(text: initial?['host'] as String? ?? '');
    final share = TextEditingController(text: initial?['share'] as String? ?? '');
    final username = TextEditingController(text: initial?['username'] as String? ?? '');
    final password = TextEditingController();
    final privateKey = TextEditingController();
    final domain = TextEditingController(text: initial?['domain'] as String? ?? '');
    final fingerprint = TextEditingController(text: initial?['knownHostFingerprint'] as String? ?? '');
    final mountPath = TextEditingController(text: initial?['mountPath'] as String? ?? '/');
    final port = TextEditingController(text: '${initial?['port'] ?? 445}');
    var protocol = initial?['protocol'] as String? ?? 'SMB';
    var authMode = initial?['authMode'] as String? ?? 'password';
    var route = initial?['route'] as String? ?? 'LAN';
    if (!const {'password', 'guest', 'ssh_key'}.contains(authMode) || (protocol != 'SFTP' && authMode == 'ssh_key')) authMode = 'password';
    if (!const {'LAN', 'VPN', 'WAN'}.contains(route)) route = 'LAN';
    var encryption = initial?['encryption'] as bool? ?? protocol == 'WebDAV';
    var passive = initial?['passive'] != false;
    var explicitTls = initial?['explicitTls'] == true;
    var advancedOpen = false;
    var findingShares = false;
    List<String> availableShares = [];
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => Dialog(
          backgroundColor: _surface,
          insetPadding: const EdgeInsets.all(16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: Color(0xFF3D485E))),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 500, maxHeight: MediaQuery.sizeOf(dialogContext).height * .78),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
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
                child: Row(children: [
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(initial == null ? 'Add NAS / Remote Storage' : 'Edit ${initial['name'] ?? 'Storage'}', style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    const Text('Authentication & Advanced Protocol Parameters', style: TextStyle(color: Colors.white70, fontSize: 11)),
                  ])),
                  IconButton(onPressed: () => Navigator.pop(dialogContext), tooltip: 'Close', icon: const Icon(Icons.close, color: Colors.white, size: 20)),
                ]),
              ),
              Flexible(child: SingleChildScrollView(
                padding: const EdgeInsets.all(18),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
                  const Text('PROTOCOL', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .5, color: Color(0xFF94A3B8))),
                  const SizedBox(height: 5),
                  DropdownButtonFormField<String>(
                    initialValue: protocol,
                    decoration: InputDecoration(isDense: true, filled: true, fillColor: _card, contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF3D485E))), focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: _cyan, width: 1.4))),
                    items: const ['SMB', 'FTP', 'FTPS', 'SFTP', 'WebDAV'].map((value) => DropdownMenuItem(value: value, child: Text(value))).toList(),
                    onChanged: (value) => setDialogState(() {
                      protocol = value!;
                      port.text = switch (protocol) {'SMB' => '445', 'FTP' => '21', 'FTPS' => '990', 'SFTP' => '22', _ => '443'};
                      if (initial?['encryption'] == null) encryption = protocol == 'WebDAV';
                      if (protocol == 'SFTP' && authMode == 'guest') authMode = 'password';
                      if (protocol != 'SFTP' && authMode == 'ssh_key') authMode = 'password';
                    }),
                  ),
                  const SizedBox(height: 12),
                  const Text('NETWORK ROUTE', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .5, color: Color(0xFF94A3B8))),
                  const SizedBox(height: 5),
                  DropdownButtonFormField<String>(
                    initialValue: route,
                    decoration: InputDecoration(isDense: true, filled: true, fillColor: _card, contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF3D485E))), focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: _cyan, width: 1.4))),
                    items: const [DropdownMenuItem(value: 'LAN', child: Text('Direct LAN (192.168.x.x)')), DropdownMenuItem(value: 'VPN', child: Text('WireGuard / Tailscale VPN')), DropdownMenuItem(value: 'WAN', child: Text('External WAN / Cloud TLS'))],
                    onChanged: (value) => setDialogState(() => route = value ?? 'LAN'),
                  ),
                  const SizedBox(height: 12),
                  _remoteField('Storage Name', name),
                  const SizedBox(height: 12),
                  _remoteField('Host or Address', host),
                  const SizedBox(height: 12),
                  if (protocol == 'SMB')
                    Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                      Expanded(child: _remoteField('Port', port, keyboardType: TextInputType.number)),
                      const SizedBox(width: 10),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        const Text('SMB SHARE', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .5, color: Color(0xFF94A3B8))),
                        const SizedBox(height: 5),
                        if (availableShares.isEmpty)
                          TextField(controller: share, style: const TextStyle(fontSize: 13, color: Colors.white), decoration: InputDecoration(isDense: true, hintText: 'Share name', filled: true, fillColor: _card, contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF3D485E))), focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: _cyan, width: 1.4)))),
                        if (availableShares.isNotEmpty)
                          DropdownButtonFormField<String>(initialValue: availableShares.contains(share.text) ? share.text : null, decoration: InputDecoration(isDense: true, filled: true, fillColor: _card, contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF3D485E)))), items: [for (final item in availableShares) DropdownMenuItem(value: item, child: Text(item))], onChanged: (value) => share.text = value ?? ''),
                      ])),
                    ])
                  else
                    _remoteField('Port', port, keyboardType: TextInputType.number),
                  if (protocol == 'SMB') ...[
                    const SizedBox(height: 6),
                    Align(alignment: Alignment.centerRight, child: TextButton(onPressed: findingShares || widget.onFindSmbShares == null ? null : () async {
                      setDialogState(() => findingShares = true);
                      try {
                        final found = await widget.onFindSmbShares!.call(host.text.trim(), authMode == 'guest' ? '' : username.text.trim(), password.text, domain.text.trim());
                        if (dialogContext.mounted) setDialogState(() { availableShares = found; findingShares = false; });
                      } catch (error) {
                        if (dialogContext.mounted) setDialogState(() => findingShares = false);
                        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not find SMB shares: $error')));
                      }
                    }, style: TextButton.styleFrom(foregroundColor: const Color(0xFFCBD5E1), textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)), child: Text(findingShares ? 'Finding shares…' : 'Find Shares'))),
                  ],
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: const Color(0xA612151C), border: Border.all(color: _subtleBorder), borderRadius: BorderRadius.circular(12)),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Row(children: [
                        const Expanded(child: Text('AUTHENTICATION', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF38BDF8)))),
                        DropdownButton<String>(
                          value: authMode,
                          underline: const SizedBox.shrink(),
                          isDense: true,
                          dropdownColor: _surface,
                          style: const TextStyle(fontSize: 12, color: Colors.white),
                          items: [
                            const DropdownMenuItem(value: 'password', child: Text('Username & Password')),
                            if (protocol == 'SFTP') const DropdownMenuItem(value: 'ssh_key', child: Text('SSH Private Key')),
                            const DropdownMenuItem(value: 'guest', child: Text('Guest / Anonymous')),
                          ],
                          onChanged: (value) => setDialogState(() => authMode = value ?? 'password'),
                        ),
                      ]),
                      if (authMode != 'guest') ...[
                        const SizedBox(height: 10),
                        _remoteField('Username', username, hint: 'admin'),
                        const SizedBox(height: 10),
                        _remoteField(authMode == 'ssh_key' ? 'Key Passphrase' : 'Password', password, obscure: true, hint: initial == null ? null : 'Leave blank to keep the saved credential'),
                      ],
                      if (protocol == 'SMB') ...[
                        const SizedBox(height: 10),
                        _remoteField('Windows Domain / Workgroup (Optional)', domain, hint: 'WORKGROUP'),
                      ],
                      if (protocol == 'SFTP') ...[
                        const SizedBox(height: 10),
                        _remoteField('Trusted SFTP Host Fingerprint', fingerprint, hint: 'SHA256 fingerprint'),
                        if (authMode == 'ssh_key') ...[
                          const SizedBox(height: 10),
                          _remoteField('SSH Private Key (PEM / OpenSSH)', privateKey, hint: initial == null ? 'Paste the private key; stored securely on this device' : 'Leave blank to keep the saved key', maxLines: 5, keyboardType: TextInputType.multiline),
                        ],
                      ],
                    ]),
                  ),
                  const SizedBox(height: 12),
                  StatefulBuilder(builder: (context, setOptionsState) => Container(
                    decoration: BoxDecoration(color: _card, border: Border.all(color: _subtleBorder), borderRadius: BorderRadius.circular(11)),
                    child: Column(children: [
                      ListTile(
                        dense: true,
                        title: const Text('Advanced Options (Root Path, Encryption)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                        trailing: Icon(advancedOpen ? Icons.remove : Icons.add, color: const Color(0xFF38BDF8)),
                        onTap: () => setOptionsState(() => advancedOpen = !advancedOpen),
                      ),
                      if (advancedOpen) Padding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 12), child: Column(children: [
                        _remoteField('Remote Root / Mount Path', mountPath),
                        if (protocol == 'SMB' || protocol == 'WebDAV') SwitchListTile(contentPadding: EdgeInsets.zero, dense: true, title: const Text('Encryption / TLS', style: TextStyle(fontSize: 12)), value: encryption, onChanged: (value) => setOptionsState(() => encryption = value)),
                        if (protocol == 'FTPS') SwitchListTile(contentPadding: EdgeInsets.zero, dense: true, title: const Text('Explicit TLS', style: TextStyle(fontSize: 12)), value: explicitTls, onChanged: (value) => setOptionsState(() => explicitTls = value)),
                        if (protocol == 'FTP' || protocol == 'FTPS') SwitchListTile(contentPadding: EdgeInsets.zero, dense: true, title: const Text('Passive FTP', style: TextStyle(fontSize: 12)), value: passive, onChanged: (value) => setOptionsState(() => passive = value)),
                      ])),
                    ]),
                  )),
                ]),
              )),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                decoration: const BoxDecoration(color: Color(0xBF232A38), border: Border(top: BorderSide(color: _subtleBorder)), borderRadius: BorderRadius.vertical(bottom: Radius.circular(18))),
                child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
                  const SizedBox(width: 8),
                  FilledButton(
              onPressed: () => Navigator.pop(dialogContext, {
                'name': name.text.trim(), 'host': host.text.trim(),
                'share': share.text.trim(), 'username': authMode == 'guest' ? '' : username.text.trim(),
                'password': authMode == 'guest' ? '' : password.text,
                'privateKey': authMode == 'ssh_key' ? privateKey.text : '',
                'mountPath': mountPath.text.trim(), 'domain': domain.text.trim(),
                'authMode': authMode, 'encryption': encryption,
                'passive': passive, 'explicitTls': explicitTls,
                'knownHostFingerprint': fingerprint.text.trim(),
                'port': int.tryParse(port.text) ?? 0, 'protocol': protocol,
                'route': route,
                if (initial?['id'] != null) 'id': initial!['id'],
              }),
                    child: Text(initial == null ? 'Connect' : 'Save connection'),
                  ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
    name.dispose();
    host.dispose();
    share.dispose();
    username.dispose();
    password.dispose();
    privateKey.dispose();
    domain.dispose();
    fingerprint.dispose();
    mountPath.dispose();
    port.dispose();
    if (result == null || result['name'] == '' || result['host'] == '') return;
    final secret = result.remove('password') as String;
    final key = result.remove('privateKey') as String;
    result['id'] ??= 'remote-${DateTime.now().microsecondsSinceEpoch}';
    try {
      await widget.onAddRemote?.call(result, secret, key);
      await _refreshSpace();
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not connect: $error')));
    }
  }

  Future<void> _showLanDevices() async {
    try {
      final devices = await widget.onDiscoverLan?.call() ?? [];
      if (!mounted) return;
      setState(() {
        _discoveredLanDevices = devices;
        _lanScanPerformed = true;
      });
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Network scan failed: $error')));
    }
  }

  void _openStorage(StorageProvider provider) {
    Navigator.push(context, MaterialPageRoute<void>(
      builder: (_) => SingleStorageScreen(
        provider: provider,
        initialPath: widget.endpointConfigs[provider.id]?['mountPath'] as String? ?? (provider.id == 'local-internal' ? '/storage/emulated/0' : provider.id == 'local-root' ? '/' : ''),
        endpointConfig: widget.endpointConfigs[provider.id],
        showHiddenFiles: widget.settings['showHidden'] == true,
        sortBy: widget.settings['sortBy'] as String? ?? 'name',
        listLayout: widget.settings['layout'] as String? ?? 'list',
        onOpenFile: widget.onOpenFile,
        onEntryAction: widget.onEntryAction,
        onEditEndpoint: widget.endpointConfigs[provider.id] == null || widget.endpointConfigs[provider.id]!['protocol'] == 'CLOUD'
            ? null
            : () => _editEndpointFromStorage(provider, widget.endpointConfigs[provider.id]!),
      ),
    ));
  }

  Future<void> _editEndpointFromStorage(StorageProvider provider, Map<String, dynamic> config) async {
    await _showAddRemote(initial: config);
    if (!mounted) return;
    final updated = widget.providers.where((candidate) => candidate.id == provider.id).firstOrNull;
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
    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: _appBg,
      drawer: _buildDrawer(),
      body: SafeArea(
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
            boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 18, offset: Offset(0, 6))],
          ),
          child: Row(
            children: [
              _navigationItem(0, Icons.grid_view_rounded, 'Overview'),
              _navigationItem(1, Icons.storage_rounded, 'Explorer'),
              _navigationItem(2, Icons.view_week_rounded, 'Dual Pane'),
              _navigationItem(3, Icons.hub_rounded, 'Topology'),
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
                Icon(icon, size: 22, color: selected ? const Color(0xFF67E8F9) : const Color(0xFF94A3B8)),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(label, style: TextStyle(fontSize: 10, color: selected ? const Color(0xFF67E8F9) : const Color(0xFF94A3B8), fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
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
          boxShadow: [BoxShadow(color: Colors.black38, blurRadius: 16, offset: Offset(0, 5))],
        ),
        padding: EdgeInsets.fromLTRB(
          MediaQuery.sizeOf(context).width >= 680 ? 24 : 14,
          10,
          MediaQuery.sizeOf(context).width >= 680 ? 24 : 14,
          10,
        ),
        child: Row(children: [
          _glassButton(Icons.menu, 'Open navigation', onPressed: _showNavigation),
          const Spacer(),
          const Text('FileSpace', style: TextStyle(fontSize: 22, letterSpacing: -.2, fontWeight: FontWeight.w700, color: Colors.white)),
          const Spacer(),
          FilledButton(
            onPressed: _showAddRemote,
            style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: const Color(0xFF006064), padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9), minimumSize: const Size(0, 0), tapTargetSize: MaterialTapTargetSize.shrinkWrap, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)), textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            child: const Text('+ Add NAS'),
          ),
        ]),
      );

  Widget _glassButton(IconData icon, String tooltip, {VoidCallback? onPressed}) => IconButton(
        onPressed: onPressed,
        tooltip: tooltip,
        icon: Icon(icon, color: Colors.white, size: 20),
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 36, height: 36),
        style: IconButton.styleFrom(backgroundColor: Colors.white.withValues(alpha: .14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11), side: const BorderSide(color: Colors.white38))),
      );

  Widget _scopePill(String id, String label) {
    final active = _scope == id;
    return TextButton(
      onPressed: () => setState(() => _scope = id),
      style: TextButton.styleFrom(
        foregroundColor: active ? const Color(0xFF006064) : Colors.white,
        backgroundColor: active ? Colors.white : Colors.black.withValues(alpha: .20),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        shape: const StadiumBorder(),
      ),
      child: Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
    );
  }

  Widget _buildBreakdown(StorageSpace space) {
    final networkScope = _scope == 'network' || _networkProviders.any((p) => p.id == _scope);
    final heading = _scope == 'network'
        ? 'Pooled Network Storage Breakdown'
        : _scope == 'local'
            ? 'Local Storage Free Space'
            : _networkProviders.any((p) => p.id == _scope)
                ? '${_networkProviders.firstWhere((p) => p.id == _scope).label} Breakdown'
                : 'All Combined Free Space (Network + Local)';
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 390),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(child: Text(heading.toUpperCase(), style: const TextStyle(fontSize: 11, letterSpacing: .5, fontWeight: FontWeight.w700, color: Color(0xFFE0F7FA)), maxLines: 2, overflow: TextOverflow.ellipsis)),
          TextButton(onPressed: _nextRingScope, style: TextButton.styleFrom(minimumSize: Size.zero, padding: EdgeInsets.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact), child: const Text('Next Slide →', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700, decoration: TextDecoration.underline))),
        ]),
        Container(height: 1, margin: const EdgeInsets.only(top: 6, bottom: 2), color: Colors.white.withValues(alpha: .22)),
        _statRow('Available Free Space', '${_gigabytes(space.freeBytes)} GB', const Color(0xFF6EE7B7), bold: true),
        _statRow('Media & ISOs', '—', const Color(0xFFFCD34D)),
        _statRow('Backups & Archives', '—', const Color(0xFFD8B4FE)),
        _statRow('Protocol / App Cache', '—', const Color(0xFFFDA4AF)),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: OutlinedButton(onPressed: () => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cache cleanup is not available yet.'))), style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white70), backgroundColor: Colors.white12, padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))), child: const Text('CLEAN CACHE', style: TextStyle(fontSize: 12, letterSpacing: .72, fontWeight: FontWeight.w700)))),
          const SizedBox(width: 10),
          FilledButton(onPressed: () => _openStorage(_scopeProviders.firstOrNull ?? widget.providers.first), style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: const Color(0xFF006064), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12)), child: const Text('Browse Files', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700))),
        ]),
        if (networkScope && _loading) const LinearProgressIndicator(minHeight: 2, color: Colors.white),
      ]),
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

  Widget _statRow(String label, String value, Color color, {bool bold = false}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
          const SizedBox(width: 8),
          Expanded(child: Text(label, style: TextStyle(fontSize: 13, color: Colors.white, fontWeight: bold ? FontWeight.w700 : FontWeight.w400))),
          Text(value, style: TextStyle(fontSize: 13, color: bold ? const Color(0xFFD1FAE5) : Colors.white, fontFamily: 'monospace', fontWeight: FontWeight.w600)),
        ]),
      );

  void _showNavigation() => _scaffoldKey.currentState?.openDrawer();

  Widget _buildDrawer() => Drawer(
        width: math.min(290.0, MediaQuery.sizeOf(context).width * .85).toDouble(),
        backgroundColor: _surface,
        child: SafeArea(
          child: ListView(padding: EdgeInsets.zero, children: [
            Container(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFF00ACC1), Color(0xFF00838F)])),
              child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Icon(Icons.dns_outlined, color: Colors.white, size: 30), Text('FILESPACE VFS', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 1))]),
                SizedBox(height: 14),
                Text('FileSpace', style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700)),
                SizedBox(height: 2),
                Text('FileSpace VFS', style: TextStyle(color: Colors.white70, fontSize: 14)),
              ]),
            ),
            const Padding(padding: EdgeInsets.fromLTRB(16, 16, 16, 6), child: Text('DEVICE STORAGE', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1))),
            for (final provider in widget.providers.where((p) => p.id == 'local-internal' || p.id == 'local-root'))
              ListTile(
                leading: CircleAvatar(backgroundColor: provider.id == 'local-root' ? const Color(0x33EF5350) : const Color(0x3329B6F6), child: Icon(provider.id == 'local-root' ? Icons.folder_special_outlined : Icons.sd_storage_outlined, color: provider.id == 'local-root' ? const Color(0xFFF87171) : const Color(0xFF38BDF8), size: 19)),
                title: Text(provider.label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                subtitle: Text(provider.id == 'local-root' ? '/system • /data • /mnt' : '/storage/emulated/0', style: const TextStyle(fontSize: 10, color: Color(0xFF64748B))),
                trailing: provider.id == 'local-root' ? const Text('SU', style: TextStyle(color: Color(0xFFFCA5A5), fontSize: 10, fontWeight: FontWeight.w700)) : Text(_bytes(_spaces[provider.id]?.freeBytes ?? 0), style: const TextStyle(color: Color(0xFF34D399), fontSize: 10)),
                onTap: () { Navigator.pop(context); _openStorage(provider); },
              ),
            const Divider(color: _subtleBorder),
            const Padding(padding: EdgeInsets.fromLTRB(16, 6, 16, 6), child: Text('NETWORK & CLOUD MOUNTS', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1))),
            for (final provider in _networkProviders)
              ListTile(leading: const Icon(Icons.circle, size: 10, color: Color(0xFF34D399)), title: Text(provider.label, style: const TextStyle(fontSize: 12)), subtitle: Text(provider.id, style: const TextStyle(fontSize: 10, color: Color(0xFF64748B))), trailing: Text(_bytes(_spaces[provider.id]?.freeBytes ?? 0), style: const TextStyle(fontSize: 10, color: Color(0xFF34D399))), onTap: () { Navigator.pop(context); _openStorage(provider); }),
            const Divider(color: _subtleBorder),
            const Padding(padding: EdgeInsets.fromLTRB(16, 6, 16, 6), child: Text('WORKSPACES', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1))),
            for (var i = 0; i < 5; i++)
              ListTile(title: Text(['Overview', 'Explorer', 'Dual Pane', 'Topology', 'Settings'][i], style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)), onTap: () { Navigator.pop(context); _selectTab(i); }),
            ListTile(leading: const Icon(Icons.add_link, color: Color(0xFF38BDF8)), title: const Text('Add NAS / Remote Storage', style: TextStyle(color: Color(0xFF38BDF8), fontSize: 12, fontWeight: FontWeight.w700)), onTap: () { Navigator.pop(context); _showAddRemote(); }),
          ]),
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
    final percent = space.totalBytes > 0 ? (100 * space.freeFraction).round() : 0;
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
              decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _subtleBorder)),
              child: const Row(children: [
                Icon(Icons.search, color: Color(0xFF94A3B8), size: 24),
                SizedBox(width: 12),
                Expanded(child: Text('Search all storages', style: TextStyle(fontSize: 15, color: Color(0xFF94A3B8)))),
                Icon(Icons.tune_rounded, color: Color(0xFF64748B), size: 20),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 14),
        _buildRingCard(space, percent),
        const SizedBox(height: 18),
        const Text('Browse by category', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: Colors.white)),
        const SizedBox(height: 10),
        LayoutBuilder(builder: (context, constraints) {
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
                  onTap: () => widget.onOpenSearch?.call(category.$1.toLowerCase()),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(borderRadius: BorderRadius.circular(16), border: Border.all(color: _subtleBorder)),
                    child: Row(children: [
                      Container(width: 46, height: 46, decoration: BoxDecoration(color: category.$3.withValues(alpha: .14), borderRadius: BorderRadius.circular(14)), child: Icon(category.$2, size: 27, color: category.$3)),
                      const SizedBox(width: 13),
                      Expanded(child: Text(category.$1, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Colors.white))),
                      const Icon(Icons.chevron_right, color: Color(0xFF64748B)),
                    ]),
                  ),
                ),
              );
            },
          );
        }),
      ],
    );
  }

  Widget _buildRingCard(StorageSpace space, int percent) {
    final free = space.freeFraction * 100;
    final ringColor = free >= 71
        ? const Color(0xFF34D399)
        : free >= 51
            ? const Color(0xFFFACC15)
            : free >= 26
                ? const Color(0xFFFB923C)
                : const Color(0xFFEF4444);
    final ring = StorageRing(
      freeFraction: space.freeFraction,
      centerTitle: '$percent',
      centerSuffix: '%',
      centerSubtitle: '${_gigabytes(space.freeBytes, decimals: 2)} GB / ${_gigabytes(space.totalBytes, decimals: 2)} GB',
      centerLabel: _scopeLabel(),
      activeColor: ringColor,
      trackColor: Colors.white12,
      size: MediaQuery.sizeOf(context).width >= 680 ? 208 : 176,
      strokeWidth: 12,
      centerTitleSize: 38,
      centerSuffixSize: 17,
    );
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(22), border: Border.all(color: _subtleBorder), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 16, offset: Offset(0, 5))]),
      child: Column(children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [for (final scope in _ringScopes) Padding(padding: const EdgeInsets.only(right: 7), child: _scopePill(scope, _scopeName(scope))) ]),
        ),
        const SizedBox(height: 14),
        LayoutBuilder(builder: (context, constraints) => constraints.maxWidth >= 680
            ? Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [ring, Flexible(child: _buildBreakdown(space))])
            : Column(children: [ring, const SizedBox(height: 12), _buildBreakdown(space)])),
      ]),
    );
  }

  String _scopeName(String id) {
    if (id == 'all') return 'All Combined';
    if (id == 'network') return 'Network';
    if (id == 'local') return 'Local';
    return widget.providers.where((provider) => provider.id == id).firstOrNull?.label ?? id;
  }

  Widget _buildExplorer() {
    final entries = widget.providers.where((p) => switch (_filter) {
      'NETWORK' => p.id != 'local-internal' && p.id != 'local-root' && p.id != 'local-vault',
      'DEVICE' => p.id == 'local-internal' || p.id == 'local-root' || p.id == 'local-vault',
      _ => true,
    }).toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      Wrap(alignment: WrapAlignment.spaceBetween, runSpacing: 12, children: [
        const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Explorer', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: Colors.white)),
          SizedBox(height: 4),
          Text('Choose a storage to browse its files and folders.', style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8))),
        ]),
        Wrap(spacing: 6, children: [for (final filter in ['ALL', 'NETWORK', 'DEVICE']) _filterPill(filter)]),
      ]),
      const SizedBox(height: 16),
      LayoutBuilder(builder: (context, constraints) {
        final crossAxisCount = constraints.maxWidth >= 960 ? 3 : constraints.maxWidth >= 640 ? 2 : 1;
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: entries.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: crossAxisCount, crossAxisSpacing: 14, mainAxisSpacing: 14, mainAxisExtent: 160),
          itemBuilder: (context, index) => _endpointCard(entries[index]),
        );
      }),
    ]);
  }

  Widget _buildSettings() {
    final settings = widget.settings;
    Widget section(String title, List<Widget> children) => Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _subtleBorder)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(title, style: const TextStyle(color: Color(0xFF67E8F9), fontSize: 14, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            ...children,
          ]),
        );
    Widget dropdown(String label, String key, String value, List<(String, String)> options) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            Expanded(child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 14))),
            const SizedBox(width: 12),
            DropdownButton<String>(
              value: options.any((item) => item.$1 == value) ? value : options.first.$1,
              dropdownColor: _card,
              underline: const SizedBox.shrink(),
              items: [for (final option in options) DropdownMenuItem(value: option.$1, child: Text(option.$2, style: const TextStyle(fontSize: 13)))],
              onChanged: (selected) {
                if (selected != null) widget.onSettingsChanged?.call({...settings, key: selected});
              },
            ),
          ]),
        );
    Widget toggle(String label, String key, bool fallback) => SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(label, style: const TextStyle(color: Colors.white, fontSize: 14)),
          value: settings[key] as bool? ?? fallback,
          onChanged: (value) => widget.onSettingsChanged?.call({...settings, key: value}),
        );

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Padding(padding: EdgeInsets.only(bottom: 12), child: Text('Settings', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: Colors.white))),
        section('Appearance', [
          dropdown('Theme', 'theme', settings['theme'] as String? ?? 'dark', const [('dark', 'Dark'), ('light', 'Light')]),
          dropdown('Accent color', 'accent', settings['accent'] as String? ?? 'cyan', const [('cyan', 'Cyan (default)'), ('blue', 'Blue'), ('purple', 'Purple'), ('green', 'Green'), ('orange', 'Orange')]),
        ]),
        section('File browsing', [
          toggle('Show hidden files', 'showHidden', false),
          dropdown('Sort files by', 'sortBy', settings['sortBy'] as String? ?? 'name', const [('name', 'Name'), ('modified', 'Date modified'), ('size', 'Size'), ('type', 'Type')]),
          dropdown('List layout', 'layout', settings['layout'] as String? ?? 'list', const [('list', 'List'), ('compact', 'Compact list'), ('grid', 'Grid')]),
        ]),
        section('File operations', [
          toggle('Confirm before deleting', 'confirmDelete', true),
          dropdown('When a file already exists', 'overwrite', settings['overwrite'] as String? ?? 'ask', const [('ask', 'Ask every time'), ('replace', 'Replace existing'), ('keep-both', 'Keep both files')]),
        ]),
        section('Media', [
          toggle('Allow background audio playback', 'backgroundAudio', true),
          toggle('Remember playback position', 'rememberPosition', true),
        ]),
        section('Secret Storage Vault', [
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('Enable vault in Explorer', style: TextStyle(color: Colors.white, fontSize: 14)),
            value: widget.vaultEnabled,
            onChanged: widget.onVaultToggle,
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(widget.vaultConfigured ? (widget.vaultUnlocked ? 'Vault is unlocked' : 'Vault is locked') : 'Password not set', style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 13)),
            subtitle: const Text('Password protected and stored on this device.', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12)),
            trailing: TextButton(onPressed: widget.onVaultPasswordAction, child: Text(widget.vaultUnlocked ? 'Lock' : widget.vaultConfigured ? 'Unlock' : 'Set password')),
          ),
        ]),
        section('About', [
          const ListTile(contentPadding: EdgeInsets.zero, dense: true, title: Text('FileSpace version', style: TextStyle(color: Colors.white, fontSize: 14)), trailing: Text('1.0.0', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13))),
          ListTile(contentPadding: EdgeInsets.zero, dense: true, title: const Text('App permissions', style: TextStyle(color: Colors.white, fontSize: 14)), trailing: TextButton(onPressed: widget.onShowPermissions, child: const Text('View'))),
        ]),
      ],
    );
  }

  Widget _filterPill(String filter) {
    final active = _filter == filter;
    return OutlinedButton(
      onPressed: () => setState(() => _filter = filter),
      style: OutlinedButton.styleFrom(
        foregroundColor: active ? const Color(0xFF67E8F9) : const Color(0xFF94A3B8),
        backgroundColor: active ? const Color(0x2E1DA8CE) : _surface,
        side: BorderSide(color: active ? const Color(0x731DA8CE) : _subtleBorder),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
      child: Text(filter == 'NETWORK' ? 'Network / Cloud' : filter[0] + filter.substring(1).toLowerCase()),
    );
  }

  Widget _endpointCard(StorageProvider provider) {
    final space = _spaces[provider.id];
    final config = widget.endpointConfigs[provider.id];
    final network = provider.id != 'local-internal' && provider.id != 'local-root' && provider.id != 'local-vault';
    final protocol = config?['protocol'] as String? ?? (provider.id == 'local-internal' ? 'LOCAL' : provider.id == 'local-root' ? 'ROOT' : provider.id.split('-').first.toUpperCase());
    final host = provider.id == 'local-internal'
        ? '/storage/emulated/0'
        : provider.id == 'local-root'
            ? '/'
            : '${config?['host'] ?? provider.id}${config?['port'] == null ? '' : ':${config!['port']}'}';
    final tint = network ? const Color(0xFF38BDF8) : const Color(0xFF34D399);
    final icon = switch (protocol) {
      'LOCAL' => Icons.phone_android,
      'ROOT' => Icons.folder_special_outlined,
      'SMB' => Icons.dns_outlined,
      'FTP' || 'FTPS' => Icons.cloud_download_outlined,
      'SFTP' => Icons.terminal_outlined,
      'WebDAV' => Icons.cloud_queue_outlined,
      'CLOUD' => Icons.cloud_outlined,
      _ => Icons.dns_outlined,
    };
    final percent = space == null || space.totalBytes == 0 ? 0.0 : space.freeFraction;
    return Material(
      color: _surface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openStorage(provider),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(16), border: Border.all(color: _subtleBorder), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 14, offset: Offset(0, 4))]),
          child: Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(width: 42, height: 42, decoration: BoxDecoration(color: tint.withValues(alpha: .14), borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.white12)), child: Icon(icon, color: tint)),
              const SizedBox(width: 11),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(provider.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Colors.white)), const SizedBox(height: 2), Text(host, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8), fontFamily: 'monospace'))])),
              const SizedBox(width: 8),
              _protocolTag(protocol, tint),
              if (network && protocol != 'CLOUD') ...[
                const SizedBox(width: 6),
                SizedBox(width: 30, height: 30, child: IconButton(
                  tooltip: 'Edit NAS authentication and settings',
                  padding: EdgeInsets.zero,
                  onPressed: config == null ? _showAddRemote : () => _showAddRemote(initial: config),
                  icon: const Icon(Icons.settings_outlined, size: 17),
                  style: IconButton.styleFrom(foregroundColor: const Color(0xFF94A3B8), backgroundColor: _card, side: const BorderSide(color: _subtleBorder), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
                )),
              ],
              if (network) ...[
                const SizedBox(width: 5),
                SizedBox(width: 30, height: 30, child: IconButton(
                  tooltip: 'Remove storage connection',
                  padding: EdgeInsets.zero,
                  onPressed: () => _confirmRemoveRemote(provider),
                  icon: const Icon(Icons.delete_outline_rounded, size: 17),
                  style: IconButton.styleFrom(foregroundColor: const Color(0xFFFCA5A5), backgroundColor: _card, side: const BorderSide(color: _subtleBorder), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
                )),
              ],
            ]),
            Column(children: [
              Row(children: [Expanded(child: Text(space == null ? 'Capacity unavailable' : '${_gigabytes(space.freeBytes)} GB Available Free (${(100 * percent).round()}%)', style: const TextStyle(color: Color(0xFF34D399), fontSize: 12, fontWeight: FontWeight.w600))), Text(space == null ? 'Unknown' : '${_gigabytes(space.totalBytes, decimals: 0)} GB', style: const TextStyle(color: Color(0xFF64748B), fontSize: 11, fontFamily: 'monospace'))]),
              const SizedBox(height: 6),
              ClipRRect(borderRadius: BorderRadius.circular(99), child: LinearProgressIndicator(value: percent, minHeight: 7, backgroundColor: const Color(0xFF141821), color: tint)),
            ]),
            Container(
              padding: const EdgeInsets.only(top: 10),
              decoration: const BoxDecoration(border: Border(top: BorderSide(color: Color(0x0FFFFFFF)))),
              child: Row(children: [
          Expanded(child: Text('${config?['protocol'] ?? protocol} • ${config?['mountPath'] ?? host}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), fontFamily: 'monospace'))),
              TextButton(onPressed: () => _openStorage(provider), style: TextButton.styleFrom(foregroundColor: const Color(0xFF38BDF8), padding: const EdgeInsets.only(left: 8), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap, textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)), child: const Text('Open Folder →')),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _protocolTag(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(color: color.withValues(alpha: .13), border: Border.all(color: color.withValues(alpha: .35)), borderRadius: BorderRadius.circular(6)),
        child: Text(text, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: color)),
      );

  Future<void> _confirmRemoveRemote(StorageProvider provider) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Remove storage?'),
        content: Text('Remove “${provider.label}” from FileSpace? The files on that storage will not be deleted.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Remove')),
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
        initialLeftPath: widget.endpointConfigs[_leftPaneProviderId]?['mountPath'] as String?,
        initialRightPath: widget.endpointConfigs[_rightPaneProviderId]?['mountPath'] as String?,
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
      .where((provider) => widget.endpointConfigs[provider.id]?['protocol'] != 'CLOUD')
      .toList();

  String _topologyProtocol(StorageProvider provider) =>
      widget.endpointConfigs[provider.id]?['protocol'] as String? ?? provider.id.split('-').first.toUpperCase();

  String _topologyHost(StorageProvider provider) =>
      widget.endpointConfigs[provider.id]?['host'] as String? ?? provider.id;

  int _topologyPort(StorageProvider provider) =>
      (widget.endpointConfigs[provider.id]?['port'] as num?)?.toInt() ?? 0;

  Color _topologyColor(StorageProvider provider) => switch (_topologyProtocol(provider)) {
        'SMB' => const Color(0xFF38BDF8),
        'FTP' || 'FTPS' => const Color(0xFFFBBF24),
        'SFTP' => const Color(0xFFC084FC),
        'WebDAV' => const Color(0xFF2DD4BF),
        _ => const Color(0xFF34D399),
      };

  Widget _buildTopology() {
    final nodes = _topologyProviders;
    final selected = nodes.where((provider) => provider.id == _selectedTopologyId).firstOrNull ?? nodes.firstOrNull;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _subtleBorder)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Wrap(alignment: WrapAlignment.spaceBetween, runSpacing: 12, children: [
          const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('PROTOCOL & NETWORK DIAGNOSTICS MAP', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, letterSpacing: .84, color: Color(0xFFCBD5E1))),
            SizedBox(height: 3),
            Text('Scan the connected local network for devices and common service ports, or inspect configured storage endpoints.', style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8))),
          ]),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton(onPressed: _showLanDevices, child: const Text('Scan Local Network')),
            OutlinedButton(onPressed: widget.onAddCloudFolder, child: const Text('+ Add Cloud Folder')),
            OutlinedButton(onPressed: _showAddRemote, child: const Text('+ Add Node')),
          ]),
        ]),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: _appBg, border: Border.all(color: _subtleBorder), borderRadius: BorderRadius.circular(14)),
          child: Column(children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: const Color(0xFF173E4A), border: Border.all(color: _cyan, width: 1.5), borderRadius: BorderRadius.circular(14)),
              child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                CircleAvatar(radius: 20, backgroundColor: Color(0xFF1DA8CE), child: Text('F', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: Colors.white))),
                SizedBox(width: 12),
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('FileSpace', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)), Text('This device', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12))]),
              ]),
            ),
            if (nodes.isEmpty)
              Container(margin: const EdgeInsets.only(top: 14), width: double.infinity, padding: const EdgeInsets.all(18), decoration: BoxDecoration(border: Border.all(color: _subtleBorder, style: BorderStyle.solid), borderRadius: BorderRadius.circular(12)), child: const Text('No network storage nodes connected', textAlign: TextAlign.center, style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13)))
            else
              for (final node in nodes) ...[
                Container(width: 2, height: 18, color: _topologyColor(node)),
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => setState(() => _selectedTopologyId = node.id),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                      decoration: BoxDecoration(color: selected?.id == node.id ? const Color(0xFF2C3446) : _card, border: Border.all(color: _topologyColor(node), width: selected?.id == node.id ? 2.2 : 1.3), borderRadius: BorderRadius.circular(14)),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Expanded(child: Align(alignment: Alignment.centerLeft, child: _protocolTag('${widget.endpointConfigs[node.id]?['route'] ?? 'LAN'} • ${_topologyProtocol(node)}', _topologyColor(node)))),
                          Text('Connected', style: TextStyle(color: _topologyColor(node), fontSize: 11, fontFamily: 'monospace')),
                        ]),
                        const SizedBox(height: 7),
                        Text(node.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 3),
                        Text('${_topologyHost(node)}:${_topologyPort(node)} • ${_spaces[node.id] == null ? 'Capacity unavailable' : '${_gigabytes(_spaces[node.id]!.freeBytes, decimals: 2)} GB free'}', maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 11, fontFamily: 'monospace')),
                      ]),
                    ),
                  ),
                ),
              ],
          ]),
        ),
        const SizedBox(height: 12),
        _buildLanResults(),
        const SizedBox(height: 12),
        _buildTopologyInspector(selected),
      ]),
    );
  }

  Widget _buildLanResults() => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: _card, border: Border.all(color: const Color(0xFF3D485E)), borderRadius: BorderRadius.circular(14)),
        child: _lanScanPerformed
            ? _discoveredLanDevices.isEmpty
                ? const Text('No devices or common service ports were found.', style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8)))
                : Wrap(spacing: 10, runSpacing: 10, children: [for (final device in _discoveredLanDevices) _buildDiscoveredDevice(device)])
            : const Text('Local network scan has not been run.', style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8))),
      );

  Widget _buildDiscoveredDevice(Map<String, dynamic> device) {
    final ports = device['ports'] as List<dynamic>? ?? [];
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(10), border: Border.all(color: _subtleBorder)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${device['ip']}', style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700)),
        Text('Ports: ${ports.join(', ')}', style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 11, fontFamily: 'monospace')),
        const SizedBox(height: 6),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final portValue in ports)
            if (_discoveredProtocol(portValue) case final protocol?)
              TextButton(
                onPressed: () => _showAddRemote(initial: {
                  'host': '${device['ip']}',
                  'port': portValue == 139 ? 445 : portValue,
                  'protocol': protocol,
                  'name': '$protocol ${device['ip']}',
                  'mountPath': '/',
                }),
                style: TextButton.styleFrom(foregroundColor: const Color(0xFF38BDF8), padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap, textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                child: Text('Add $protocol'),
              ),
        ]),
      ]),
    );
  }

  String? _discoveredProtocol(dynamic portValue) {
    final port = portValue is num ? portValue.toInt() : int.tryParse('$portValue');
    return switch (port) {
      445 || 139 => 'SMB',
      22 => 'SFTP',
      21 => 'FTP',
      80 || 443 || 5000 || 5001 || 5005 || 8080 => 'WebDAV',
      _ => null,
    };
  }

  Widget _buildTopologyInspector(StorageProvider? provider) {
    if (provider == null) {
      return Container(padding: const EdgeInsets.all(14), decoration: BoxDecoration(color: _card, border: Border.all(color: const Color(0xFF3D485E)), borderRadius: BorderRadius.circular(14)), child: const Text('No remote storage connections.', style: TextStyle(fontSize: 13, color: Color(0xFF94A3B8))));
    }
    final config = widget.endpointConfigs[provider.id] ?? const <String, dynamic>{};
    final user = (config['username'] as String?)?.trim();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(color: _card, border: Border.all(color: const Color(0xFF3D485E)), borderRadius: BorderRadius.circular(14)),
      child: Wrap(alignment: WrapAlignment.spaceBetween, runSpacing: 14, spacing: 14, children: [
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [Container(width: 10, height: 10, decoration: BoxDecoration(color: _topologyColor(provider), shape: BoxShape.circle)), const SizedBox(width: 8), Text(provider.label, style: const TextStyle(fontSize: 14, color: Colors.white, fontWeight: FontWeight.w700)), const SizedBox(width: 8), _protocolTag('${config['protocol'] ?? _topologyProtocol(provider)}', _topologyColor(provider)), const SizedBox(width: 8), Text('${_bytes(_spaces[provider.id]?.freeBytes ?? 0)} Free', style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Color(0xFF34D399)))]),
          const SizedBox(height: 5),
          Text('Endpoint: ${_topologyHost(provider)}:${_topologyPort(provider)} • Auth: ${(config['authMode'] ?? 'password').toString().toUpperCase()} (${user?.isNotEmpty == true ? user : 'guest'}) • Path: ${config['mountPath'] ?? '/'}', style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Color(0xFF94A3B8))),
        ]),
        Wrap(spacing: 8, runSpacing: 8, children: [
          if (config.isNotEmpty && config['protocol'] != 'CLOUD') OutlinedButton(onPressed: () => _showAddRemote(initial: config), child: const Text('Edit Auth / Options')),
          OutlinedButton(onPressed: () => _mountTopologyProvider(provider, 0), child: const Text('Mount Left Pane')),
          FilledButton(onPressed: () => _mountTopologyProvider(provider, 1), child: const Text('Mount Right Pane')),
        ]),
      ]),
    );
  }
}
