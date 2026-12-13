import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';
import '../protocols/storage_provider.dart';

const _paneSurface = Color(0xFF1B202B);
const _paneCard = Color(0xFF232A38);
const _paneBorder = Color(0xFF2E3646);
const _paneCyan = Color(0xFF1DA8CE);

class DualPaneScreen extends StatefulWidget {
  final List<StorageProvider> providers;
  final String? initialLeftProviderId;
  final String? initialRightProviderId;
  final String? initialLeftPath;
  final String? initialRightPath;
  final Map<String, String> providerRootPaths;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry)? onOpenFile;
  final Future<void> Function(StorageProvider source, RemoteEntry entry, StorageProvider target, String destination, bool move)? onTransfer;
  final Future<void> Function(StorageProvider provider, RemoteEntry entry, String action)? onEntryAction;
  final bool showHiddenFiles;
  final String sortBy;
  final String listLayout;

  const DualPaneScreen({
    super.key,
    required this.providers,
    this.initialLeftProviderId,
    this.initialRightProviderId,
    this.initialLeftPath,
    this.initialRightPath,
    this.providerRootPaths = const {},
    this.onOpenFile,
    this.onTransfer,
    this.onEntryAction,
    this.showHiddenFiles = false,
    this.sortBy = 'name',
    this.listLayout = 'list',
  });

  @override
  State<DualPaneScreen> createState() => _DualPaneScreenState();
}

class _DualPaneScreenState extends State<DualPaneScreen> {
  late List<StorageProvider?> _providers;
  final List<String> _paths = ['', ''];
  final List<List<RemoteEntry>> _entries = [[], []];
  final List<StorageSpace?> _spaces = [null, null];
  final List<RemoteEntry?> _selected = [null, null];
  final List<bool> _loading = [true, true];
  final List<String?> _errors = [null, null];
  int _activePane = 0;
  bool _moving = false;
  StorageProvider? _clipboardProvider;
  RemoteEntry? _clipboardEntry;
  bool _clipboardMove = false;

  @override
  void initState() {
    super.initState();
    final selectable = widget.providers.where((p) => p.id != 'local-root').toList();
    StorageProvider? byId(String? id) => selectable.where((provider) => provider.id == id).firstOrNull;
    _providers = [
      byId(widget.initialLeftProviderId) ?? (selectable.isNotEmpty ? selectable.first : null),
      byId(widget.initialRightProviderId) ?? (selectable.length > 1 ? selectable[1] : (selectable.isNotEmpty ? selectable.first : null)),
    ];
    _paths[0] = widget.initialLeftPath ?? widget.providerRootPaths[_providers[0]?.id] ?? '';
    _paths[1] = widget.initialRightPath ?? widget.providerRootPaths[_providers[1]?.id] ?? '';
    _load(0);
    _load(1);
  }

  @override
  void didUpdateWidget(covariant DualPaneScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.providers.length != widget.providers.length ||
        oldWidget.showHiddenFiles != widget.showHiddenFiles ||
        oldWidget.sortBy != widget.sortBy ||
        oldWidget.listLayout != widget.listLayout) {
      for (var pane = 0; pane < 2; pane++) {
        final currentId = _providers[pane]?.id;
        _providers[pane] = widget.providers.where((p) => p.id != 'local-root' && p.id == currentId).firstOrNull;
        _load(pane);
      }
    }
  }

  Future<void> _load(int pane) async {
    final provider = _providers[pane];
    if (provider == null) {
      setState(() { _entries[pane] = []; _loading[pane] = false; });
      return;
    }
    setState(() { _loading[pane] = true; _errors[pane] = null; });
    try {
      await provider.connect();
      final entries = await provider.listDirectory(_paths[pane]);
      final visibleEntries = entries.where((entry) => widget.showHiddenFiles || !entry.name.startsWith('.')).toList();
      visibleEntries.sort((left, right) {
        if (left.isDirectory != right.isDirectory) return left.isDirectory ? -1 : 1;
        return switch (widget.sortBy) {
          'modified' => left.modified?.compareTo(right.modified ?? DateTime.fromMillisecondsSinceEpoch(0)) ?? -1,
          'size' => left.sizeBytes.compareTo(right.sizeBytes),
          'type' => p.extension(left.name).compareTo(p.extension(right.name)),
          _ => left.name.toLowerCase().compareTo(right.name.toLowerCase()),
        };
      });
      StorageSpace? space;
      try {
        space = await provider.getFreeSpace();
      } catch (_) {}
      if (!mounted) return;
      setState(() { _entries[pane] = visibleEntries; _spaces[pane] = space; _loading[pane] = false; });
    } catch (error) {
      if (!mounted) return;
      setState(() { _errors[pane] = error.toString(); _loading[pane] = false; });
    }
  }

  void _navigateUp(int pane) {
    final path = _paths[pane];
    if (path.isEmpty || path == '/') return;
    final normalized = path.endsWith('/') && path.length > 1 ? path.substring(0, path.length - 1) : path;
    final slash = normalized.lastIndexOf('/');
    setState(() => _paths[pane] = slash <= 0 ? (normalized.startsWith('/') ? '/' : '') : normalized.substring(0, slash));
    _load(pane);
  }

  void _setProvider(int pane, StorageProvider? provider) {
    if (provider == null) return;
    setState(() { _providers[pane] = provider; _paths[pane] = widget.providerRootPaths[provider.id] ?? ''; _selected[pane] = null; });
    _load(pane);
  }

  Future<void> _transfer(bool move) async {
    final entry = _clipboardEntry;
    final source = _clipboardProvider;
    final targetPane = _activePane;
    final target = _providers[targetPane];
    if (entry == null || source == null || target == null || _moving) return;
    final sourcePane = _providers.indexOf(source);
    setState(() => _moving = true);
    try {
      await widget.onTransfer?.call(source, entry, target, _paths[targetPane], move);
      if (!mounted) return;
      setState(() {
        _selected[0] = null;
        _selected[1] = null;
        _clipboardEntry = null;
        _clipboardProvider = null;
        _moving = false;
      });
      await _load(targetPane);
      if (move && sourcePane >= 0 && sourcePane != targetPane) {
        await _load(sourcePane);
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${move ? 'Moved' : 'Copied'} ${entry.name}')));
    } catch (error) {
      if (!mounted) return;
      setState(() => _moving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Transfer failed: $error')));
    }
  }

  void _putOnClipboard(bool move) {
    final entry = _selected[_activePane];
    final provider = _providers[_activePane];
    if (entry == null || provider == null) return;
    setState(() {
      _clipboardEntry = entry;
      _clipboardProvider = provider;
      _clipboardMove = move;
      _activePane = 1 - _activePane;
    });
  }

  Future<void> _createFolder() async {
    final provider = _providers[_activePane];
    if (provider == null) return;
    final controller = TextEditingController();
    final name = await showDialog<String>(context: context, builder: (context) => AlertDialog(
      title: const Text('New folder'),
      content: TextField(controller: controller, autofocus: true, decoration: const InputDecoration(labelText: 'Folder name')),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(context, controller.text.trim()), child: const Text('Create'))],
    ));
    controller.dispose();
    if (name == null || name.isEmpty) return;
    final basePath = _paths[_activePane].isNotEmpty
        ? _paths[_activePane]
        : provider.id == 'local-internal'
            ? '/storage/emulated/0'
            : '';
    final path = basePath.isEmpty ? name : '${basePath.replaceAll(RegExp(r'/+$'), '')}/$name';
    try {
      await provider.createDirectory(path);
      await _load(_activePane);
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not create folder: $error')));
    }
  }

  Future<void> _entryAction(String action) async {
    final provider = _providers[_activePane];
    final entry = _selected[_activePane];
    if (provider == null || entry == null) return;
    if (action == 'delete') {
      try {
        if (widget.onEntryAction != null) {
          await widget.onEntryAction!(provider, entry, action);
        } else {
          await provider.delete(entry.path);
        }
        setState(() => _selected[_activePane] = null);
        await _load(_activePane);
      } catch (error) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Delete failed: $error')));
      }
      return;
    }
    await widget.onEntryAction?.call(provider, entry, action);
    if (!mounted) return;
    setState(() => _selected[_activePane] = null);
    await _load(_activePane);
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildToolbar(),
          const SizedBox(height: 14),
          LayoutBuilder(builder: (context, constraints) {
            final wide = constraints.maxWidth >= 860;
            final panes = [for (var pane = 0; pane < 2; pane++) _buildPane(pane)];
            if (wide) return SizedBox(height: 500, child: Row(children: [Expanded(child: panes[0]), const SizedBox(width: 14), Expanded(child: panes[1])]));
            return Column(children: [SizedBox(height: 410, child: panes[0]), const SizedBox(height: 14), SizedBox(height: 410, child: panes[1])]);
          }),
        ],
      );

  Widget _buildToolbar() => Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: _paneSurface, border: Border.all(color: _paneBorder), borderRadius: BorderRadius.circular(16)),
        child: Wrap(alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center, runSpacing: 8, children: [
          Text('Active Pane: ${_activePane == 0 ? 'LEFT' : 'RIGHT'}   •   ${_selected[_activePane] == null ? '0 selected' : '1 selected'}${_clipboardEntry == null ? '' : '   •   Clipboard: ${_clipboardMove ? 'MOVE' : 'COPY'}'}', style: const TextStyle(color: Color(0xFF67E8F9), fontSize: 12, fontWeight: FontWeight.w600)),
          Wrap(spacing: 6, children: [
            _tool('Copy', () => _putOnClipboard(false), color: const Color(0xFF0284C7)),
            _tool('Move', () => _putOnClipboard(true), color: const Color(0xFF0D9488)),
            if (_clipboardEntry != null) _tool('Paste', () => _transfer(_clipboardMove), color: const Color(0xFFD97706), needsSelection: false),
            _tool('+ Folder', _createFolder, needsSelection: false),
            _tool('Rename', () => _entryAction('rename')),
            _tool('Delete', () => _entryAction('delete'), color: const Color(0xFFEF5350)),
            FilledButton.tonal(
              onPressed: () {
                setState(() {
                  _providers = [_providers[1], _providers[0]];
                  final oldPath = _paths[0];
                  _paths[0] = _paths[1];
                  _paths[1] = oldPath;
                });
                _load(0);
                _load(1);
              },
              style: FilledButton.styleFrom(foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact, textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
              child: const Text('⇄ Swap'),
            ),
          ]),
        ]),
      );

  Widget _tool(String label, VoidCallback onPressed, {Color? color, bool needsSelection = true}) => FilledButton.tonal(
        onPressed: _moving || (needsSelection && _selected[_activePane] == null) ? null : onPressed,
        style: FilledButton.styleFrom(backgroundColor: color?.withValues(alpha: .8), foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact, textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
        child: Text(label),
      );

  Widget _buildPane(int pane) {
    final provider = _providers[pane];
    final active = pane == _activePane;
    final canGoUp = _paths[pane].isNotEmpty && _paths[pane] != '/';
    return GestureDetector(
      onTap: () => setState(() => _activePane = pane),
      child: Container(
        decoration: BoxDecoration(color: _paneSurface, borderRadius: BorderRadius.circular(16), border: Border.all(color: active ? _paneCyan.withValues(alpha: .75) : _paneBorder, width: active ? 2 : 1), boxShadow: active ? const [BoxShadow(color: Color(0x3300838F), blurRadius: 18)] : null),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          Container(
            color: _paneCard,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(children: [
              Expanded(child: DropdownButton<StorageProvider>(
                value: widget.providers.contains(provider) ? provider : null,
                isExpanded: true,
                underline: const SizedBox.shrink(),
                hint: const Text('Select storage', style: TextStyle(fontSize: 12)),
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.white),
                items: [for (final item in widget.providers.where((p) => p.id != 'local-root')) DropdownMenuItem(value: item, child: Text(item.label, maxLines: 1, overflow: TextOverflow.ellipsis))],
                onChanged: (value) => _setProvider(pane, value),
              )),
              IconButton(tooltip: 'Refresh', onPressed: () => _load(pane), icon: const Icon(Icons.refresh, size: 19)),
            ]),
          ),
          Container(
            width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: _paneBorder))),
            child: Row(children: [
              if (canGoUp) IconButton(onPressed: () => _navigateUp(pane), icon: const Icon(Icons.arrow_upward, size: 18), visualDensity: VisualDensity.compact),
              Expanded(child: Text(_paths[pane].isEmpty ? '/' : _paths[pane], maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8), fontFamily: 'monospace'))),
            ]),
          ),
          Expanded(child: _loading[pane]
              ? const Center(child: CircularProgressIndicator())
              : _errors[pane] != null
                  ? Center(child: Padding(padding: const EdgeInsets.all(16), child: Text(_errors[pane]!, textAlign: TextAlign.center, style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12))))
                  : _entries[pane].isEmpty
                      ? const Center(child: Text('Empty folder', style: TextStyle(color: Color(0xFF94A3B8))))
                  : _buildEntryCollection(pane, provider)),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: const BoxDecoration(color: Color(0xA6232A38), border: Border(top: BorderSide(color: _paneBorder))),
            child: Row(children: [
              Expanded(child: Text('${_entries[pane].length} items • ${provider?.label ?? 'No storage selected'}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: Color(0xFF94A3B8), fontFamily: 'monospace'))),
              const SizedBox(width: 8),
              Text(_spaces[pane] == null || _spaces[pane]!.totalBytes <= 0 ? 'Capacity unavailable' : '${_size(_spaces[pane]!.freeBytes)} Free', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: Color(0xFF34D399), fontWeight: FontWeight.w700, fontFamily: 'monospace')),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _buildEntryCollection(int pane, StorageProvider? provider) {
    if (widget.listLayout == 'grid') {
      return GridView.builder(
        padding: const EdgeInsets.all(8),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 145, mainAxisExtent: 125, crossAxisSpacing: 8, mainAxisSpacing: 8),
        itemCount: _entries[pane].length,
        itemBuilder: (context, index) => _buildEntryCard(pane, provider, _entries[pane][index]),
      );
    }
    return ListView.builder(
      itemCount: _entries[pane].length,
      itemBuilder: (context, index) {
        final entry = _entries[pane][index];
                          final selected = _selected[pane]?.path == entry.path;
                          return ListTile(
                            dense: true,
                            selected: selected,
                            selectedTileColor: const Color(0x3329B6F6),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                            minLeadingWidth: 0,
                            leading: Row(mainAxisSize: MainAxisSize.min, children: [
                              SizedBox(width: 20, height: 30, child: Checkbox(value: selected, onChanged: (value) => setState(() { _activePane = pane; _selected[pane] = value == true ? entry : null; }), visualDensity: VisualDensity.compact, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, side: const BorderSide(color: Color(0xFF64748B)), activeColor: _paneCyan)),
                              const SizedBox(width: 8),
                              Icon(entry.isDirectory ? Icons.folder_rounded : Icons.insert_drive_file_outlined, color: entry.isDirectory ? const Color(0xFF38BDF8) : const Color(0xFF94A3B8), size: 30),
                            ]),
                            title: Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 18)),
                            subtitle: Padding(padding: const EdgeInsets.only(top: 2), child: Text(entry.isDirectory ? 'Folder' : _size(entry.sizeBytes), style: const TextStyle(fontSize: 13, color: Color(0xFF64748B), fontFamily: 'monospace'))),
                            onTap: () {
                              setState(() => _activePane = pane);
                              if (selected) {
                                setState(() => _selected[pane] = null);
                              } else if (entry.isDirectory) {
                                setState(() => _paths[pane] = entry.path);
                                _load(pane);
                              } else {
                                widget.onOpenFile?.call(provider!, entry);
                              }
                            },
                            onLongPress: () => setState(() { _activePane = pane; _selected[pane] = selected ? null : entry; }),
                            trailing: PopupMenuButton<String>(
                              icon: const Icon(Icons.more_vert, color: Color(0xFF94A3B8), size: 19),
                              onSelected: (action) async {
                                if (provider != null) {
                                  await widget.onEntryAction?.call(provider, entry, action);
                                }
                                await _load(pane);
                              },
                              itemBuilder: (context) => [
                                const PopupMenuItem(value: 'rename', child: Text('Rename')),
                                const PopupMenuItem(value: 'copy', child: Text('Copy to storage')),
                                const PopupMenuItem(value: 'move', child: Text('Move to storage')),
                                const PopupMenuItem(value: 'share', child: Text('Share')),
                                const PopupMenuItem(value: 'info', child: Text('Properties / Info')),
                                const PopupMenuItem(value: 'compress', child: Text('Compress to ZIP')),
                                if (entry.name.toLowerCase().endsWith('.zip')) const PopupMenuItem(value: 'extract', child: Text('Extract here')),
                                const PopupMenuDivider(),
                                const PopupMenuItem(value: 'delete', child: Text('Delete')),
                              ],
                            ),
                          );
      },
    );
  }

  Widget _buildEntryCard(int pane, StorageProvider? provider, RemoteEntry entry) {
    final selected = _selected[pane]?.path == entry.path;
    return InkWell(
      onTap: () {
        setState(() => _activePane = pane);
        if (selected) {
          setState(() => _selected[pane] = null);
        } else if (entry.isDirectory) {
          setState(() => _paths[pane] = entry.path);
          _load(pane);
        } else if (provider != null) {
          widget.onOpenFile?.call(provider, entry);
        }
      },
      onLongPress: () => setState(() { _activePane = pane; _selected[pane] = selected ? null : entry; }),
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(color: selected ? const Color(0x3329B6F6) : _paneCard, border: Border.all(color: selected ? _paneCyan : _paneBorder), borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(entry.isDirectory ? Icons.folder_rounded : Icons.insert_drive_file_outlined, color: entry.isDirectory ? const Color(0xFF38BDF8) : const Color(0xFF94A3B8), size: 28),
            const Spacer(),
            PopupMenuButton<String>(
              padding: EdgeInsets.zero,
              iconSize: 20,
              onSelected: (action) async { if (provider != null) await widget.onEntryAction?.call(provider, entry, action); await _load(pane); },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'rename', child: Text('Rename')),
                const PopupMenuItem(value: 'copy', child: Text('Copy to storage')),
                const PopupMenuItem(value: 'move', child: Text('Move to storage')),
                const PopupMenuItem(value: 'share', child: Text('Share')),
                const PopupMenuItem(value: 'info', child: Text('Properties / Info')),
                const PopupMenuItem(value: 'compress', child: Text('Compress to ZIP')),
                if (entry.name.toLowerCase().endsWith('.zip')) const PopupMenuItem(value: 'extract', child: Text('Extract here')),
                const PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            ),
          ]),
          const Spacer(),
          Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
          Text(entry.isDirectory ? 'Folder' : _size(entry.sizeBytes), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8))),
        ]),
      ),
    );
  }

  String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var index = -1;
    while (value >= 1024 && index < units.length - 1) { value /= 1024; index++; }
    return '${value.toStringAsFixed(value >= 10 ? 0 : 1)} ${units[index]}';
  }
}
