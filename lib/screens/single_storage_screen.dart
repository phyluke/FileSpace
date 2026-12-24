import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';
import '../widgets/context_menu_sheet.dart';

class PasteTransferStatus {
  const PasteTransferStatus({
    this.active = false,
    this.isMove = false,
    this.progress,
  });

  final bool active;
  final bool isMove;
  final double? progress;
}

class SingleStorageScreen extends StatefulWidget {
  final StorageProvider provider;
  final String initialPath;
  final Map<String, dynamic>? endpointConfig;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry)?
  onOpenFile;
  final Future<void> Function(
    StorageProvider provider,
    RemoteEntry entry,
    String action,
  )?
  onEntryAction;
  final bool canPaste;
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
  final ValueListenable<int>? refreshSignal;
  final VoidCallback? onEditEndpoint;
  final Future<void> Function()? onLockVault;
  final bool showHiddenFiles;
  final String sortBy;
  final String listLayout;

  const SingleStorageScreen({
    super.key,
    required this.provider,
    this.initialPath = '',
    this.endpointConfig,
    this.onOpenFile,
    this.onEntryAction,
    this.canPaste = false,
    this.onStageTransfer,
    this.onPaste,
    this.pasteTransferStatus,
    this.onBatchAction,
    this.refreshSignal,
    this.onEditEndpoint,
    this.onLockVault,
    this.showHiddenFiles = false,
    this.sortBy = 'name',
    this.listLayout = 'list',
  });

  @override
  State<SingleStorageScreen> createState() => _SingleStorageScreenState();
}

class _SingleStorageScreenState extends State<SingleStorageScreen> {
  static final ValueNotifier<PasteTransferStatus> _idlePasteStatus =
      ValueNotifier<PasteTransferStatus>(const PasteTransferStatus());
  late String _currentPath;
  List<RemoteEntry> _entries = const [];
  bool _loading = true;
  String? _error;
  StorageSpace? _space;
  final List<String> _pathHistory = [];
  final Set<String> _selectedPaths = {};
  bool? _localClipboardAvailable;
  bool _lockingVault = false;

  bool get _canPaste => _localClipboardAvailable ?? widget.canPaste;

  String get _capacityText {
    final capacity = _space;
    if (capacity == null || capacity.totalBytes <= 0) {
      return 'Capacity unavailable';
    }
    final freeGb = capacity.freeBytes / (1024 * 1024 * 1024);
    return '${freeGb.toStringAsFixed(2)} GB Available Free (${(100 * capacity.freeFraction).round()}%)';
  }

  String get _footerCapacityText {
    final capacity = _space;
    if (capacity == null || capacity.totalBytes <= 0) {
      return 'Capacity unavailable';
    }
    final freeGb = capacity.freeBytes / (1024 * 1024 * 1024);
    final totalGb = capacity.totalBytes / (1024 * 1024 * 1024);
    return '${freeGb.toStringAsFixed(2)} Gb Free / ${totalGb.toStringAsFixed(2)} Gb';
  }

  String get _hostText =>
      widget.endpointConfig?['host'] as String? ??
      (widget.provider.id == 'local-vault'
          ? 'On this device'
          : widget.provider.id == 'local-internal'
          ? '/storage/emulated/0'
          : widget.provider.id == 'local-root'
          ? '/'
          : widget.provider.id);

  String get _protocolLabel =>
      widget.endpointConfig?['protocol'] as String? ??
      (widget.provider.id == 'local-vault'
          ? 'VAULT'
          : widget.provider.id == 'local-internal'
          ? 'LOCAL'
          : widget.provider.id == 'local-root'
          ? 'ROOT'
          : widget.provider.id.split('-').first.toUpperCase());

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    widget.refreshSignal?.addListener(_onExternalRefresh);
    _load();
  }

  void _onExternalRefresh() => _load();

  @override
  void didUpdateWidget(covariant SingleStorageScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshSignal != widget.refreshSignal) {
      oldWidget.refreshSignal?.removeListener(_onExternalRefresh);
      widget.refreshSignal?.addListener(_onExternalRefresh);
    }
    if (oldWidget.provider.id != widget.provider.id ||
        oldWidget.showHiddenFiles != widget.showHiddenFiles ||
        oldWidget.sortBy != widget.sortBy ||
        oldWidget.listLayout != widget.listLayout) {
      _load();
    }
  }

  @override
  void dispose() {
    widget.refreshSignal?.removeListener(_onExternalRefresh);
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await widget.provider.connect();
      try {
        final space = await widget.provider.getFreeSpace();
        if (mounted) setState(() => _space = space);
      } catch (_) {
        // Capacity is independent of the current directory path. Keep any
        // previous capacity if this endpoint doesn't expose it on refresh.
      }
      final items = await widget.provider.listDirectory(_currentPath);
      final visibleItems = items
          .where(
            (entry) => widget.showHiddenFiles || !entry.name.startsWith('.'),
          )
          .toList();
      visibleItems.sort((left, right) {
        final comparison = switch (widget.sortBy) {
          'modified' =>
            (left.modified?.compareTo(
                  right.modified ?? DateTime.fromMillisecondsSinceEpoch(0),
                ) ??
                -1),
          'size' => left.sizeBytes.compareTo(right.sizeBytes),
          'type' => p.extension(left.name).compareTo(p.extension(right.name)),
          _ => left.name.toLowerCase().compareTo(right.name.toLowerCase()),
        };
        if (left.isDirectory != right.isDirectory) {
          return left.isDirectory ? -1 : 1;
        }
        return comparison;
      });
      if (!mounted) return;
      setState(() {
        _entries = visibleItems;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _navigateTo(String path) {
    if (path == _currentPath) return;
    setState(() {
      _pathHistory.add(_currentPath);
      _currentPath = path;
      _selectedPaths.clear();
    });
    _load();
  }

  void _navigateUp() {
    if (_pathHistory.isEmpty) return;
    setState(() {
      _currentPath = _pathHistory.removeLast();
      _selectedPaths.clear();
    });
    _load();
  }

  void _openBreadcrumb(String path) {
    final root = widget.initialPath.isEmpty ? '/' : widget.initialPath;
    final relative = path.startsWith(root) ? path.substring(root.length) : '';
    final segments = relative
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList();
    var current = root;
    final ancestors = <String>[];
    for (final segment in segments) {
      ancestors.add(current);
      current = current.endsWith('/')
          ? '$current$segment'
          : '$current/$segment';
    }
    setState(() {
      _currentPath = path;
      _pathHistory
        ..clear()
        ..addAll(ancestors);
      _selectedPaths.clear();
    });
    _load();
  }

  void _backToStorages() {
    Navigator.of(context).pop();
  }

  Future<void> _lockVaultAndExit() async {
    if (_lockingVault) return;
    setState(() {
      _lockingVault = true;
      _entries = const [];
      _selectedPaths.clear();
      _pathHistory.clear();
    });
    await widget.onLockVault?.call();
    if (!mounted) return;
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _promptCreateFolder() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New folder'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Folder name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;

    final target = _currentPath.isEmpty
        ? name
        : (_currentPath.endsWith('/')
              ? '$_currentPath$name'
              : '$_currentPath/$name');
    await widget.provider.createDirectory(target);
    await _load();
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var idx = -1;
    while (value >= 1024 && idx < units.length - 1) {
      value /= 1024;
      idx++;
    }
    return '${value.toStringAsFixed(value >= 10 ? 0 : 1)} ${units[idx]}';
  }

  String _entryDetails(RemoteEntry entry) {
    final modified = entry.modified;
    final date = modified == null
        ? 'Date unavailable'
        : 'Modified ${modified.toLocal().toString().substring(0, 16)}';
    return '${entry.isDirectory ? 'Folder' : _formatSize(entry.sizeBytes)} • $date';
  }

  Future<void> _showEntryInfo(RemoteEntry entry) async {
    final protocol = _protocolLabel.toLowerCase();
    final host = widget.endpointConfig?['host']?.toString() ?? '';
    final port = (widget.endpointConfig?['port'] as num?)?.toInt() ?? 0;
    final protocolUri = host.isEmpty
        ? '$protocol://${entry.path}'
        : '$protocol://$host${port == 0 ? '' : ':$port'}${entry.path}';
    final transport = widget.provider.id.startsWith('local-')
        ? 'On device'
        : widget.endpointConfig?['encryption'] == true
        ? 'Encrypted connection'
        : 'Connection security unknown';
    final folderSizeFuture = entry.isDirectory
        ? Future<int>.delayed(
            Duration.zero,
            () => calculateStorageFolderSize(widget.provider, entry.path),
          )
        : null;
    await showDialog<void>(
      context: context,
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
                _infoRow('Size', _formatSize(entry.sizeBytes))
              else
                FutureBuilder<int>(
                  future: folderSizeFuture,
                  builder: (context, snapshot) => _infoRow(
                    'Size',
                    snapshot.hasError
                        ? 'Could not calculate'
                        : snapshot.hasData
                        ? _formatSize(snapshot.data!)
                        : 'Calculating…',
                  ),
                ),
              _infoRow(
                'Storage Node',
                '${widget.provider.label} (${widget.endpointConfig?['dialect'] ?? _protocolLabel})',
              ),
              _infoRow(
                'Path',
                protocolUri,
                valueColor: const Color(0xFF67E8F9),
              ),
              _infoRow(
                'Modified',
                entry.modified?.toLocal().toString() ?? 'Unavailable',
              ),
              _infoRow(
                'Permissions',
                entry.permissions?.toString() ?? 'Not provided',
                valueColor: const Color(0xFF34D399),
              ),
              _infoRow('Transport', transport),
              _infoRow(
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
              await Clipboard.setData(ClipboardData(text: protocolUri));
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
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

  Widget _infoRow(String label, String value, {Color? valueColor}) => Padding(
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
            style: TextStyle(fontSize: 12, color: valueColor ?? Colors.white),
          ),
        ),
      ],
    ),
  );

  Future<void> _runEntryAction(RemoteEntry entry, String action) async {
    if (action == 'info') {
      await _showEntryInfo(entry);
      return;
    }
    if (action == 'paste') {
      if (_canPaste) {
        try {
          final remaining = await widget.onPaste?.call(
            widget.provider,
            entry.isDirectory ? entry.path : p.posix.dirname(entry.path),
          );
          if (mounted && remaining != null) {
            setState(() => _localClipboardAvailable = remaining);
          }
        } catch (_) {}
      }
      return;
    }
    if (action == 'copy' || action == 'move') {
      final selectedEntries = _selectedPaths.contains(entry.path)
          ? _entries
                .where((item) => _selectedPaths.contains(item.path))
                .toList()
          : [entry];
      await widget.onStageTransfer?.call(
        widget.provider,
        selectedEntries,
        action == 'move',
      );
      if (mounted) setState(() => _localClipboardAvailable = true);
      return;
    }
    if (action == 'delete' &&
        _selectedPaths.contains(entry.path) &&
        _selectedPaths.length > 1) {
      final selectedEntries = _entries
          .where((item) => _selectedPaths.contains(item.path))
          .toList();
      await widget.onBatchAction?.call(
        widget.provider,
        selectedEntries,
        'delete',
      );
      if (mounted) setState(_selectedPaths.clear);
      await _load();
      return;
    }
    if (widget.onEntryAction != null) {
      await widget.onEntryAction!(widget.provider, entry, action);
      await _load();
    } else if (action == 'delete') {
      await widget.provider.deleteResilient(entry.path);
      await _load();
    }
  }

  Widget _buildGridEntry(RemoteEntry entry) {
    final selected = _selectedPaths.contains(entry.path);
    return Material(
      color: selected ? const Color(0xFF173E4A) : const Color(0xFF1B202B),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onLongPress: () => setState(
          () => selected
              ? _selectedPaths.remove(entry.path)
              : _selectedPaths.add(entry.path),
        ),
        onTap: () {
          if (selected) {
            setState(() => _selectedPaths.remove(entry.path));
          } else if (entry.isDirectory) {
            _navigateTo(entry.path);
          } else {
            widget.onOpenFile?.call(widget.provider, entry);
          }
        },
        child: Container(
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected
                  ? const Color(0xFF1DA8CE)
                  : const Color(0xFF2E3646),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  SizedBox(
                    width: 18,
                    height: 24,
                    child: Checkbox(
                      value: selected,
                      onChanged: (value) => setState(() {
                        if (value == true) {
                          _selectedPaths.add(entry.path);
                        } else {
                          _selectedPaths.remove(entry.path);
                        }
                      }),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      side: const BorderSide(color: Color(0xFF64748B)),
                      activeColor: const Color(0xFF1DA8CE),
                    ),
                  ),
                  const Spacer(),
                  _entryOptions(entry),
                ],
              ),
              const Spacer(),
              Center(
                child: Icon(
                  _entryIcon(entry),
                  color: entry.isDirectory
                      ? const Color(0xFFFFB300)
                      : const Color(0xFF94A3B8),
                  size: 34,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                entry.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFFF8FAFC),
                ),
              ),
              const SizedBox(height: 3),
              Text(
                _entryDetails(entry),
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
      ),
    );
  }

  Widget _entryOptions(RemoteEntry entry) => ContextMenuSheet(
    entry: entry,
    protocol: _protocolLabel,
    sizeLabel: _formatSize(entry.sizeBytes),
    canPaste: _canPaste,
    onSelected: (action) => _runEntryAction(entry, action),
  );

  IconData _entryIcon(RemoteEntry entry) {
    if (entry.isDirectory) return Icons.folder_rounded;
    final name = entry.name.toLowerCase();
    final dot = name.lastIndexOf('.');
    final extension = dot < 0 ? '' : name.substring(dot + 1);
    if (const {
      'jpg',
      'jpeg',
      'png',
      'gif',
      'webp',
      'bmp',
      'heic',
    }.contains(extension)) {
      return Icons.image_outlined;
    }
    if (const {'mp4', 'mkv', 'mov', 'avi', 'webm', '3gp'}.contains(extension)) {
      return Icons.movie_outlined;
    }
    if (const {'mp3', 'wav', 'aac', 'flac', 'ogg', 'm4a'}.contains(extension)) {
      return Icons.music_note_outlined;
    }
    if (extension == 'pdf') return Icons.picture_as_pdf_outlined;
    if (const {'zip', '7z', 'rar', 'tar', 'gz'}.contains(extension)) {
      return Icons.archive_outlined;
    }
    if (const {
      'txt',
      'md',
      'log',
      'json',
      'xml',
      'yaml',
      'yml',
      'csv',
    }.contains(extension)) {
      return Icons.description_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  Widget _buildBreadcrumb() {
    final root = widget.initialPath.isEmpty ? '/' : widget.initialPath;
    final current = _currentPath;
    final relative = current.startsWith(root)
        ? current.substring(root.length)
        : current;
    final segments = relative
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList();
    var target = root;
    final crumbs = <({String name, String path})>[];
    for (final segment in segments) {
      target = target.endsWith('/') ? '$target$segment' : '$target/$segment';
      crumbs.add((name: segment, path: target));
    }
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: const BoxDecoration(
        color: Color(0xFF151922),
        border: Border(bottom: BorderSide(color: Color(0x0FFFFFFF))),
      ),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () => _openBreadcrumb(root),
                    style: _crumbStyle,
                    child: Text(root),
                  ),
                  for (final crumb in crumbs) ...[
                    const Text(
                      '/',
                      style: TextStyle(
                        color: Color(0xFF64748B),
                        fontSize: 13,
                        fontFamily: 'monospace',
                      ),
                    ),
                    TextButton(
                      onPressed: () => _openBreadcrumb(crumb.path),
                      style: _crumbStyle,
                      child: Text(
                        crumb.name,
                        style: TextStyle(
                          color: crumb == crumbs.last
                              ? const Color(0xFF67E8F9)
                              : const Color(0xFF94A3B8),
                          fontWeight: crumb == crumbs.last
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_pathHistory.isNotEmpty)
            TextButton(
              onPressed: _navigateUp,
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xFF1DA8CE),
                padding: const EdgeInsets.symmetric(horizontal: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  fontFamily: 'monospace',
                ),
              ),
              child: const Text('↑ Up'),
            ),
        ],
      ),
    );
  }

  static final ButtonStyle _crumbStyle = TextButton.styleFrom(
    foregroundColor: const Color(0xFF94A3B8),
    padding: const EdgeInsets.symmetric(horizontal: 4),
    minimumSize: Size.zero,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
  );

  @override
  Widget build(BuildContext context) {
    final canGoUp = _pathHistory.isNotEmpty;
    final topSystemInset = MediaQuery.paddingOf(context).top;
    const toolbarHeight = 64.0;
    return PopScope<Object?>(
      canPop: !canGoUp || _lockingVault,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && canGoUp && !_lockingVault) _navigateUp();
      },
      child: Scaffold(
        extendBodyBehindAppBar: true,
        backgroundColor: Colors.black,
        appBar: AppBar(
          toolbarHeight: toolbarHeight,
          elevation: 8,
          shadowColor: Colors.black54,
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          systemOverlayStyle: const SystemUiOverlayStyle(
            // Android 15+ ignores a requested status-bar color in edge-to-edge
            // mode. Leave it transparent so the AppBar's teal gradient, which
            // extends behind the status bar, supplies the visible background.
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.light,
            statusBarBrightness: Brightness.dark,
          ),
          titleSpacing: 4,
          flexibleSpace: const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF00ACC1),
                  Color(0xFF0097A7),
                  Color(0xFF00838F),
                ],
              ),
            ),
          ),
          leadingWidth: 106,
          leading: Center(
            child: TextButton(
              onPressed: _backToStorages,
              style: TextButton.styleFrom(
                foregroundColor: Colors.white,
                backgroundColor: Colors.white.withValues(alpha: .16),
                side: const BorderSide(color: Colors.white38),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(11),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 7,
                ),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '←',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                  SizedBox(width: 5),
                  Text(
                    'Storages',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ],
              ),
            ),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      widget.provider.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black26,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _protocolLabel,
                      style: const TextStyle(
                        fontSize: 10,
                        color: Color(0xFFE0F7FA),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              Text(
                '$_hostText${widget.endpointConfig?['port'] == null ? '' : ':${widget.endpointConfig!['port']}'} • $_capacityText',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFFE0F7FA),
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
          actions: [
            if (widget.onEditEndpoint != null)
              Tooltip(
                message: 'Authentication settings',
                child: TextButton(
                  onPressed: widget.onEditEndpoint,
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.white.withValues(alpha: .16),
                    side: const BorderSide(color: Colors.white38),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(11),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Icon(Icons.fingerprint, size: 16),
                ),
              ),
            if (widget.provider.id == 'local-vault')
              IconButton(
                icon: const Icon(Icons.lock_outline_rounded),
                tooltip: 'Lock Vault Storage and return to Explorer',
                onPressed: _lockVaultAndExit,
              )
            else
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: 'Refresh',
                onPressed: _load,
              ),
          ],
        ),
        floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
        floatingActionButton: Padding(
          padding: const EdgeInsets.only(right: 4, bottom: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<PasteTransferStatus>(
                valueListenable: widget.pasteTransferStatus ?? _idlePasteStatus,
                builder: (context, status, _) {
                  if (!_canPaste && !status.active) {
                    return const SizedBox.shrink();
                  }
                  final progress = status.progress?.clamp(0.0, 1.0).toDouble();
                  final label = status.active
                      ? '${status.isMove ? 'Moving' : 'Copying'}...${progress == null ? '' : ' ${(progress * 100).round()}%'}'
                      : 'Paste';
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Material(
                      color: const Color(0xFF1B202B),
                      elevation: 8,
                      shape: const StadiumBorder(
                        side: BorderSide(color: Color(0xFF00ACC1)),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () async {
                          try {
                            final remaining = await widget.onPaste?.call(
                              widget.provider,
                              _currentPath,
                            );
                            if (mounted && remaining != null) {
                              setState(
                                () => _localClipboardAvailable = remaining,
                              );
                            }
                            if (remaining == false) await _load();
                          } catch (_) {}
                        },
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            if (status.active)
                              Positioned.fill(
                                child: LayoutBuilder(
                                  builder: (context, constraints) => Align(
                                    alignment: Alignment.centerLeft,
                                    child: AnimatedContainer(
                                      duration: const Duration(
                                        milliseconds: 220,
                                      ),
                                      curve: Curves.easeOut,
                                      width: progress == null
                                          ? constraints.maxWidth * .22
                                          : constraints.maxWidth * progress,
                                      height: constraints.maxHeight,
                                      decoration: const BoxDecoration(
                                        gradient: LinearGradient(
                                          colors: [
                                            Color(0xFF00838F),
                                            Color(0xFF00ACC1),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 11,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    status.active
                                        ? Icons.sync_rounded
                                        : Icons.content_paste_rounded,
                                    size: 20,
                                    color: Colors.white,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    label,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
              Container(
                width: 68,
                height: 68,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFF00ACC1), Color(0xFF00838F)],
                  ),
                  shape: BoxShape.circle,
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x8800838F),
                      blurRadius: 18,
                      offset: Offset(0, 8),
                    ),
                  ],
                ),
                child: IconButton(
                  onPressed: _promptCreateFolder,
                  tooltip: 'Create New Folder',
                  icon: const Text(
                    '+',
                    style: TextStyle(
                      fontSize: 34,
                      fontWeight: FontWeight.w600,
                      height: 1,
                    ),
                  ),
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
        body: AnnotatedRegion<SystemUiOverlayStyle>(
          value: const SystemUiOverlayStyle(
            systemNavigationBarColor: Colors.black,
            systemNavigationBarDividerColor: Colors.black,
            systemNavigationBarIconBrightness: Brightness.light,
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: topSystemInset + toolbarHeight,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xFF00ACC1),
                        Color(0xFF0097A7),
                        Color(0xFF00838F),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.only(top: topSystemInset + toolbarHeight),
                child: ColoredBox(
                  color: Colors.black,
                  child: SafeArea(
                    top: false,
                    left: false,
                    right: false,
                    child: _buildStorageBody(),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStorageBody() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _buildBreadcrumb(),
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(_error!, textAlign: TextAlign.center),
                ),
              )
            : _entries.isEmpty
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(48),
                  child: Text(
                    'Empty folder',
                    style: TextStyle(fontSize: 14, color: Color(0xFF64748B)),
                  ),
                ),
              )
            : widget.listLayout == 'grid'
            ? GridView.builder(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 92),
                itemCount: _entries.length,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: MediaQuery.sizeOf(context).width >= 700
                      ? 4
                      : 2,
                  crossAxisSpacing: 10,
                  mainAxisSpacing: 10,
                  childAspectRatio: 1.0,
                ),
                itemBuilder: (context, index) =>
                    _buildGridEntry(_entries[index]),
              )
            : ListView.builder(
                padding: const EdgeInsets.only(bottom: 92),
                itemCount: _entries.length,
                itemBuilder: (context, index) {
                  final entry = _entries[index];
                  final selected = _selectedPaths.contains(entry.path);
                  return ListTile(
                    dense: widget.listLayout == 'compact',
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                    minLeadingWidth: 0,
                    selected: selected,
                    selectedTileColor: const Color(0x2929A8CE),
                    leading: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 18,
                          height: 30,
                          child: Checkbox(
                            value: selected,
                            onChanged: (value) => setState(() {
                              if (value == true) {
                                _selectedPaths.add(entry.path);
                              } else {
                                _selectedPaths.remove(entry.path);
                              }
                            }),
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            side: const BorderSide(color: Color(0xFF64748B)),
                            activeColor: const Color(0xFF1DA8CE),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(
                          _entryIcon(entry),
                          color: entry.isDirectory
                              ? const Color(0xFFFFB300)
                              : const Color(0xFF94A3B8),
                          size: 30,
                        ),
                      ],
                    ),
                    title: Text(
                      entry.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: widget.listLayout == 'compact' ? 16 : 18,
                        fontWeight: FontWeight.w500,
                        color: const Color(0xFFF8FAFC),
                      ),
                    ),
                    subtitle: Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        _entryDetails(entry),
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xFF94A3B8),
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    onLongPress: () => setState(() {
                      if (selected) {
                        _selectedPaths.remove(entry.path);
                      } else {
                        _selectedPaths.add(entry.path);
                      }
                    }),
                    onTap: selected
                        ? () =>
                              setState(() => _selectedPaths.remove(entry.path))
                        : entry.isDirectory
                        ? () => _navigateTo(entry.path)
                        : widget.onOpenFile == null
                        ? null
                        : () => widget.onOpenFile!(widget.provider, entry),
                    trailing: _entryOptions(entry),
                  );
                },
              ),
      ),
      Container(
        padding: const EdgeInsets.fromLTRB(16, 9, 92, 9),
        decoration: const BoxDecoration(
          color: Color(0xA6232A38),
          border: Border(top: BorderSide(color: Color(0xFF2E3646))),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${_entries.length} items • ${widget.endpointConfig?['dialect'] ?? (widget.provider.id == 'local-internal' ? 'Android shared storage' : 'Storage')}',
              softWrap: true,
              style: const TextStyle(
                color: Color(0xFF94A3B8),
                fontSize: 13,
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _footerCapacityText,
              softWrap: true,
              style: const TextStyle(
                color: Color(0xFF34D399),
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFamily: 'monospace',
              ),
            ),
          ],
        ),
      ),
    ],
  );
}
