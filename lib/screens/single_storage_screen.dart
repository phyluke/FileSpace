import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';

class SingleStorageScreen extends StatefulWidget {
  final StorageProvider provider;
  final String initialPath;
  final Map<String, dynamic>? endpointConfig;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry)? onOpenFile;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry, String action)? onEntryAction;
  final VoidCallback? onEditEndpoint;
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
    this.onEditEndpoint,
    this.showHiddenFiles = false,
    this.sortBy = 'name',
    this.listLayout = 'list',
  });

  @override
  State<SingleStorageScreen> createState() => _SingleStorageScreenState();
}

class _SingleStorageScreenState extends State<SingleStorageScreen> {
  late String _currentPath;
  List<RemoteEntry> _entries = const [];
  bool _loading = true;
  String? _error;
  StorageSpace? _space;
  final List<String> _pathHistory = [];
  final Set<String> _selectedPaths = {};

  String get _capacityText {
    final capacity = _space;
    if (capacity == null || capacity.totalBytes <= 0) return 'Capacity unavailable';
    final freeGb = capacity.freeBytes / (1024 * 1024 * 1024);
    return '${freeGb.toStringAsFixed(2)} GB Available Free (${(100 * capacity.freeFraction).round()}%)';
  }

  String get _hostText => widget.endpointConfig?['host'] as String? ??
      (widget.provider.id == 'local-internal'
          ? '/storage/emulated/0'
          : widget.provider.id == 'local-root'
              ? '/'
              : widget.provider.id);

  String get _protocolLabel => widget.endpointConfig?['protocol'] as String? ??
      (widget.provider.id == 'local-internal'
          ? 'LOCAL'
          : widget.provider.id == 'local-root'
              ? 'ROOT'
              : widget.provider.id.split('-').first.toUpperCase());

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    _load();
  }

  @override
  void didUpdateWidget(covariant SingleStorageScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.id != widget.provider.id ||
        oldWidget.showHiddenFiles != widget.showHiddenFiles ||
        oldWidget.sortBy != widget.sortBy ||
        oldWidget.listLayout != widget.listLayout) {
      _load();
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await widget.provider.connect();
      final items = await widget.provider.listDirectory(_currentPath);
      final visibleItems = items.where((entry) => widget.showHiddenFiles || !entry.name.startsWith('.')).toList();
      visibleItems.sort((left, right) {
        final comparison = switch (widget.sortBy) {
          'modified' => (left.modified?.compareTo(right.modified ?? DateTime.fromMillisecondsSinceEpoch(0)) ?? -1),
          'size' => left.sizeBytes.compareTo(right.sizeBytes),
          'type' => p.extension(left.name).compareTo(p.extension(right.name)),
          _ => left.name.toLowerCase().compareTo(right.name.toLowerCase()),
        };
        if (left.isDirectory != right.isDirectory) return left.isDirectory ? -1 : 1;
        return comparison;
      });
      StorageSpace? space = _space;
      try {
        space = await widget.provider.getFreeSpace();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _entries = visibleItems;
        _space = space ?? _space;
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
    final segments = relative.split('/').where((part) => part.isNotEmpty).toList();
    var current = root;
    final ancestors = <String>[];
    for (final segment in segments) {
      ancestors.add(current);
      current = current.endsWith('/') ? '$current$segment' : '$current/$segment';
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
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: SelectableText(
          'Type: ${entry.isDirectory ? 'Folder' : 'File'}\n'
          'Size: ${entry.isDirectory ? '—' : _formatSize(entry.sizeBytes)}\n'
          'Modified: ${entry.modified?.toLocal() ?? 'Unavailable'}\n'
          'Path: ${entry.path}'
          '${entry.permissions == null ? '' : '\nPermissions: ${entry.permissions}'}',
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Close'))],
      ),
    );
  }

  Future<void> _runEntryAction(RemoteEntry entry, String action) async {
    if (action == 'info') {
      await _showEntryInfo(entry);
      return;
    }
    if (widget.onEntryAction != null) {
      await widget.onEntryAction!(widget.provider, entry, action);
      await _load();
    } else if (action == 'delete') {
      await widget.provider.delete(entry.path);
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
        onLongPress: () => setState(() => selected ? _selectedPaths.remove(entry.path) : _selectedPaths.add(entry.path)),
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
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), border: Border.all(color: selected ? const Color(0xFF1DA8CE) : const Color(0xFF2E3646))),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              SizedBox(width: 18, height: 24, child: Checkbox(value: selected, onChanged: (value) => setState(() { if (value == true) { _selectedPaths.add(entry.path); } else { _selectedPaths.remove(entry.path); } }), visualDensity: VisualDensity.compact, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, side: const BorderSide(color: Color(0xFF64748B)), activeColor: const Color(0xFF1DA8CE))),
              const Spacer(),
              _entryOptions(entry),
            ]),
            const Spacer(),
            Center(child: Icon(_entryIcon(entry), color: entry.isDirectory ? const Color(0xFF38BDF8) : const Color(0xFF94A3B8), size: 34)),
            const SizedBox(height: 8),
            Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: Color(0xFFF8FAFC))),
            const SizedBox(height: 3),
            Text(_entryDetails(entry), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8), fontFamily: 'monospace')),
          ]),
        ),
      ),
    );
  }

  PopupMenuButton<String> _entryOptions(RemoteEntry entry) => PopupMenuButton<String>(
        icon: const Icon(Icons.more_vert, size: 20, color: Color(0xFF94A3B8)),
        onSelected: (action) => _runEntryAction(entry, action),
        itemBuilder: (context) => [
          const PopupMenuItem(value: 'rename', child: Text('Rename')),
          const PopupMenuItem(value: 'copy', child: Text('Copy to storage')),
          const PopupMenuItem(value: 'move', child: Text('Move to storage')),
          const PopupMenuItem(value: 'share', child: Text('Share')),
          const PopupMenuItem(value: 'export', child: Text('Export')),
          const PopupMenuItem(value: 'compress', child: Text('Compress to ZIP')),
          if (entry.name.toLowerCase().endsWith('.zip')) const PopupMenuItem(value: 'extract', child: Text('Extract here')),
          const PopupMenuDivider(),
          const PopupMenuItem(value: 'info', child: Text('Properties / Info')),
          const PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
      );

  IconData _entryIcon(RemoteEntry entry) {
    if (entry.isDirectory) return Icons.folder_rounded;
    final name = entry.name.toLowerCase();
    final dot = name.lastIndexOf('.');
    final extension = dot < 0 ? '' : name.substring(dot + 1);
    if (const {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic'}.contains(extension)) return Icons.image_outlined;
    if (const {'mp4', 'mkv', 'mov', 'avi', 'webm', '3gp'}.contains(extension)) return Icons.movie_outlined;
    if (const {'mp3', 'wav', 'aac', 'flac', 'ogg', 'm4a'}.contains(extension)) return Icons.music_note_outlined;
    if (extension == 'pdf') return Icons.picture_as_pdf_outlined;
    if (const {'zip', '7z', 'rar', 'tar', 'gz'}.contains(extension)) return Icons.archive_outlined;
    if (const {'txt', 'md', 'log', 'json', 'xml', 'yaml', 'yml', 'csv'}.contains(extension)) return Icons.description_outlined;
    return Icons.insert_drive_file_outlined;
  }

  Widget _buildBreadcrumb() {
    final root = widget.initialPath.isEmpty ? '/' : widget.initialPath;
    final current = _currentPath;
    final relative = current.startsWith(root) ? current.substring(root.length) : current;
    final segments = relative.split('/').where((part) => part.isNotEmpty).toList();
    var target = root;
    final crumbs = <({String name, String path})>[];
    for (final segment in segments) {
      target = target.endsWith('/') ? '$target$segment' : '$target/$segment';
      crumbs.add((name: segment, path: target));
    }
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: const BoxDecoration(color: Color(0xFF151922), border: Border(bottom: BorderSide(color: Color(0x0FFFFFFF)))),
      child: Row(children: [
        Expanded(child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            TextButton(onPressed: () => _openBreadcrumb(root), style: _crumbStyle, child: Text(root)),
            for (final crumb in crumbs) ...[
              const Text('/', style: TextStyle(color: Color(0xFF64748B), fontSize: 13, fontFamily: 'monospace')),
              TextButton(onPressed: () => _openBreadcrumb(crumb.path), style: _crumbStyle, child: Text(crumb.name, style: TextStyle(color: crumb == crumbs.last ? const Color(0xFF67E8F9) : const Color(0xFF94A3B8), fontWeight: crumb == crumbs.last ? FontWeight.w700 : FontWeight.w400))),
            ],
          ]),
        )),
        if (_pathHistory.isNotEmpty)
          TextButton(onPressed: _navigateUp, style: TextButton.styleFrom(foregroundColor: const Color(0xFF1DA8CE), padding: const EdgeInsets.symmetric(horizontal: 4), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap, textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, fontFamily: 'monospace')), child: const Text('↑ Up')),
      ]),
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
    return PopScope<Object?>(
      canPop: !canGoUp,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && canGoUp) _navigateUp();
      },
      child: Scaffold(
      appBar: AppBar(
        toolbarHeight: 64,
        elevation: 8,
        shadowColor: Colors.black54,
        titleSpacing: 4,
        flexibleSpace: const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF00ACC1), Color(0xFF0097A7), Color(0xFF00838F)],
            ),
          ),
        ),
        leadingWidth: 106,
        leading: TextButton.icon(
          onPressed: _backToStorages,
          icon: const Icon(Icons.arrow_back, size: 18),
          label: const Text('Storages', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
          style: TextButton.styleFrom(foregroundColor: Colors.white, backgroundColor: Colors.white.withValues(alpha: .16), side: const BorderSide(color: Colors.white38), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)), padding: const EdgeInsets.symmetric(horizontal: 8)),
        ),
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Flexible(child: Text(widget.provider.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, color: Colors.white, fontWeight: FontWeight.w700))),
            const SizedBox(width: 7),
            Container(padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2), decoration: BoxDecoration(color: Colors.black26, borderRadius: BorderRadius.circular(6)), child: Text(_protocolLabel, style: const TextStyle(fontSize: 10, color: Color(0xFFE0F7FA), fontWeight: FontWeight.w700))),
          ]),
          Text('$_hostText${widget.endpointConfig?['port'] == null ? '' : ':${widget.endpointConfig!['port']}'} • $_capacityText', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFFE0F7FA), fontFamily: 'monospace')),
        ]),
        actions: [
          if (widget.onEditEndpoint != null)
            TextButton.icon(onPressed: widget.onEditEndpoint, icon: const Icon(Icons.settings_outlined, size: 15), label: const Text('Auth', style: TextStyle(fontSize: 12)), style: TextButton.styleFrom(foregroundColor: Colors.white, backgroundColor: Colors.white.withValues(alpha: .15))),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: _load,
          ),
        ],
      ),
      floatingActionButton: Container(
        width: 54,
        height: 54,
        decoration: BoxDecoration(gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF00ACC1), Color(0xFF00838F)]), shape: BoxShape.circle, boxShadow: const [BoxShadow(color: Color(0x8800838F), blurRadius: 18, offset: Offset(0, 8))]),
        child: IconButton(onPressed: _promptCreateFolder, tooltip: 'Create New Folder', icon: const Text('+', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w600, height: 1)), color: Colors.white),
      ),
      body: Column(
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
                ? const Center(child: Padding(padding: EdgeInsets.all(48), child: Text('Empty folder', style: TextStyle(fontSize: 14, color: Color(0xFF64748B)))))
                : widget.listLayout == 'grid'
                ? GridView.builder(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 92),
                    itemCount: _entries.length,
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: MediaQuery.sizeOf(context).width >= 700 ? 4 : 2,
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 10,
                      childAspectRatio: 1.0,
                    ),
                    itemBuilder: (context, index) => _buildGridEntry(_entries[index]),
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
                        leading: Row(mainAxisSize: MainAxisSize.min, children: [
                          SizedBox(width: 18, height: 30, child: Checkbox(value: selected, onChanged: (value) => setState(() { if (value == true) { _selectedPaths.add(entry.path); } else { _selectedPaths.remove(entry.path); } }), visualDensity: VisualDensity.compact, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, side: const BorderSide(color: Color(0xFF64748B)), activeColor: const Color(0xFF1DA8CE))),
                          const SizedBox(width: 8),
                          Icon(_entryIcon(entry), color: entry.isDirectory ? const Color(0xFF38BDF8) : const Color(0xFF94A3B8), size: 30),
                        ]),
                        title: Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: widget.listLayout == 'compact' ? 16 : 18, fontWeight: FontWeight.w500, color: const Color(0xFFF8FAFC))),
                        subtitle: Padding(padding: const EdgeInsets.only(top: 2), child: Text(_entryDetails(entry), style: const TextStyle(fontSize: 13, color: Color(0xFF94A3B8), fontFamily: 'monospace'))),
                        onLongPress: () => setState(() { if (selected) { _selectedPaths.remove(entry.path); } else { _selectedPaths.add(entry.path); } }),
                        onTap: selected
                            ? () => setState(() => _selectedPaths.remove(entry.path))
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
            padding: const EdgeInsets.fromLTRB(16, 9, 90, 9),
            decoration: const BoxDecoration(
              color: Color(0xA6232A38),
              border: Border(top: BorderSide(color: Color(0xFF2E3646))),
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Expanded(child: Text('${_entries.length} items • ${widget.endpointConfig?['dialect'] ?? (widget.provider.id == 'local-internal' ? 'Android shared storage' : 'Storage')}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13, fontFamily: 'monospace'))),
              const SizedBox(width: 12),
              Flexible(child: Text(_capacityText, textAlign: TextAlign.end, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Color(0xFF34D399), fontSize: 13, fontWeight: FontWeight.w700, fontFamily: 'monospace'))),
            ]),
          ),
        ],
      ),
      ),
    );
  }
}
