import 'dart:async';

import 'package:flutter/material.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({
    super.key,
    required this.initialCategory,
    required this.storages,
    required this.onSearch,
    required this.onOpenResult,
  });

  final String initialCategory;
  final Map<String, String> storages;
  final Future<Map<String, dynamic>> Function(
    String query,
    String category,
    Set<String> storageIds,
    void Function(Map<String, dynamic> event) onEvent,
  ) onSearch;
  final Future<void> Function(Map<String, dynamic> result) onOpenResult;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _controller = TextEditingController();
  final _results = <Map<String, dynamic>>[];
  String _category = '';
  String? _error;
  bool _searching = false;
  bool _hasSearched = false;
  bool _truncated = false;
  // An empty set means All storages. Local providers are grouped together;
  // each configured remote endpoint remains an independent selectable source.
  final Set<String> _selectedStorageIds = <String>{};
  // Empty means search all configured storages.
  final Set<String> _searchStorageIds = <String>{};
  int _scannedDirectories = 0;
  int _completedStorages = 0;
  int _totalStorages = 0;
  int _requestId = 0;

  static const _categories = <(String, String)>[
    ('', 'All'),
    ('photos', 'Photos'),
    ('videos', 'Videos'),
    ('music', 'Music'),
    ('apps', 'Apps'),
    ('docs', 'Docs'),
  ];

  @override
  void initState() {
    super.initState();
    _category = widget.initialCategory;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submitSearch() {
    FocusScope.of(context).unfocus();
    unawaited(_runSearch());
  }

  Future<void> _runSearch() async {
    if (_controller.text.trim().isEmpty && _category.isEmpty) {
      _requestId++;
      setState(() {
        _results.clear();
        _selectedStorageIds.clear();
        _hasSearched = false;
        _searching = false;
        _error = null;
        _truncated = false;
      });
      return;
    }
    final request = ++_requestId;
    setState(() {
      _searching = true;
      _hasSearched = true;
      _error = null;
      _truncated = false;
      _results.clear();
      _scannedDirectories = 0;
      _completedStorages = 0;
      _totalStorages = 0;
    });
    try {
      final result = await widget.onSearch(
        _controller.text.trim(),
        _category,
        Set<String>.of(_searchStorageIds),
        (event) {
          if (!mounted || request != _requestId) return;
          final batch = (event['batch'] as List?)
                  ?.whereType<Map>()
                  .map((item) => Map<String, dynamic>.from(item))
                  .toList() ??
              const <Map<String, dynamic>>[];
          setState(() {
            _results.addAll(batch);
            _scannedDirectories = (event['scannedDirectories'] as num?)?.toInt() ?? _scannedDirectories;
            _completedStorages = (event['completedStorages'] as num?)?.toInt() ?? _completedStorages;
            _totalStorages = (event['totalStorages'] as num?)?.toInt() ?? _totalStorages;
          });
        },
      );
      if (!mounted || request != _requestId) return;
      setState(() {
        _truncated = result['truncated'] == true;
        final errors = (result['errors'] as List?)?.map((item) => item.toString()).toList() ?? const <String>[];
        if (errors.isNotEmpty && _results.isEmpty) _error = errors.join('\n');
        _reconcileStorageSelection();
      });
    } catch (error) {
      if (mounted && request == _requestId) setState(() => _error = error.toString());
    } finally {
      if (mounted && request == _requestId) {
        setState(() {
          _searching = false;
          _reconcileStorageSelection();
        });
      }
    }
  }

  String _storageKey(Map<String, dynamic> result) {
    final id = result['endpointId']?.toString();
    if (id == null || id.isEmpty || id.startsWith('local-')) return 'local';
    return id;
  }

  Future<void> _chooseSearchStorages() async {
    final draft = Set<String>.of(_searchStorageIds);
    final chosen = await showDialog<Set<String>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('Search storages'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                CheckboxListTile(
                  title: const Text('All storages'),
                  value: draft.isEmpty,
                  onChanged: (_) => update(draft.clear),
                ),
                for (final entry in widget.storages.entries)
                  CheckboxListTile(
                    title: Text(entry.value),
                    value: draft.contains(entry.key),
                    onChanged: (checked) => update(() {
                      if (checked == true) {
                        draft.add(entry.key);
                      } else {
                        draft.remove(entry.key);
                      }
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(context, draft), child: const Text('Apply')),
          ],
        ),
      ),
    );
    if (mounted && chosen != null) {
      setState(() => _searchStorageIds
        ..clear()
        ..addAll(chosen));
    }
  }

  String _storageLabel(String key, Map<String, dynamic> result) => key == 'local'
      ? 'Local'
      : (result['endpointName']?.toString().trim().isNotEmpty == true
          ? result['endpointName'].toString()
          : key);

  Map<String, String> get _matchingStorages {
    final options = <String, String>{};
    for (final result in _results) {
      final key = _storageKey(result);
      options.putIfAbsent(key, () => _storageLabel(key, result));
    }
    return options;
  }

  void _reconcileStorageSelection() {
    final available = _matchingStorages.keys.toSet();
    _selectedStorageIds.removeWhere((id) => !available.contains(id));
  }

  void _toggleStorage(String id) {
    setState(() {
      if (id == 'all') {
        _selectedStorageIds.clear();
      } else if (_selectedStorageIds.contains(id)) {
        _selectedStorageIds.remove(id);
      } else {
        _selectedStorageIds.add(id);
      }
    });
  }

  void _clearFilters() {
    setState(() {
      _selectedStorageIds.clear();
      // Keep a category opened from Browse by Category as the page context;
      // reset only category changes made within this search screen.
      _category = widget.initialCategory;
    });
    unawaited(_runSearch());
  }

  List<Map<String, dynamic>> get _visibleResults => _selectedStorageIds.isEmpty
      ? _results
      : _results.where((result) => _selectedStorageIds.contains(_storageKey(result))).toList();

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: const Color(0xFF12151C),
        appBar: AppBar(
          backgroundColor: const Color(0xFF12151C),
          title: Text(_category.isEmpty ? 'Search' : _labelForCategory(_category)),
          leading: IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.arrow_back)),
        ),
        body: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: TextField(
              controller: _controller,
              autofocus: widget.initialCategory.isEmpty,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _submitSearch(),
              decoration: InputDecoration(
                hintText: 'Search files across all storages',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(onPressed: _submitSearch, icon: const Icon(Icons.arrow_forward)),
                filled: true,
                fillColor: const Color(0xFF1B202B),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: const BorderSide(color: Color(0xFF2E3646))),
                enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: const BorderSide(color: Color(0xFF2E3646))),
              ),
            ),
          ),
          SizedBox(
            height: 42,
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              scrollDirection: Axis.horizontal,
              children: [
                for (final item in _categories)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: ChoiceChip(
                      label: Text(item.$2),
                      selected: _category == item.$1,
                      onSelected: (_) {
                        setState(() => _category = item.$1);
                        if (_hasSearched) unawaited(_runSearch());
                      },
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _searching ? null : _chooseSearchStorages,
                  icon: const Icon(Icons.storage_rounded, size: 18),
                  label: Text(_searchStorageIds.isEmpty
                      ? 'Search in: All storages'
                      : 'Search in: ${_searchStorageIds.length} selected'),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: _searching ? null : _submitSearch, child: const Text('Search')),
            ]),
          ),
          if (_hasSearched) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('STORAGE', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .8)),
                  ),
                  if (_selectedStorageIds.isNotEmpty || _category != widget.initialCategory)
                    TextButton.icon(
                      onPressed: _clearFilters,
                      icon: const Icon(Icons.filter_alt_off_rounded, size: 16),
                      label: const Text('Clear filter'),
                      style: TextButton.styleFrom(foregroundColor: const Color(0xFF67E8F9), visualDensity: VisualDensity.compact),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
              child: Wrap(
                spacing: 7,
                runSpacing: 2,
                children: [
                  ChoiceChip(
                    label: const Text('All'),
                    selected: _selectedStorageIds.isEmpty,
                    onSelected: (_) => _toggleStorage('all'),
                  ),
                  for (final entry in _matchingStorages.entries)
                    FilterChip(
                      label: Text(entry.value),
                      selected: _selectedStorageIds.contains(entry.key),
                      onSelected: (_) => _toggleStorage(entry.key),
                    ),
                ],
              ),
            ),
          ],
          if (_searching) const LinearProgressIndicator(minHeight: 2, color: Color(0xFF00ACC1)),
          if (_hasSearched)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _searching
                      ? 'Searching: $_completedStorages/$_totalStorages storages • $_scannedDirectories folders scanned • ${_visibleResults.length} results'
                      : '${_visibleResults.length} results${_truncated ? ' • result limit reached' : ''}',
                  style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                ),
              ),
            ),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!, style: const TextStyle(color: Color(0xFFFCA5A5)))),
          Expanded(
            child: _visibleResults.isEmpty
                ? Center(
                    child: Text(
                      _searching ? 'Searching storages…' : _hasSearched ? 'No matching files found.' : 'Search files across all connected storages.',
                      style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 15),
                    ),
                  )
                : ListView.separated(
                    itemCount: _visibleResults.length,
                    separatorBuilder: (_, _) => const Divider(height: 1, color: Color(0xFF2E3646)),
                    itemBuilder: (context, index) {
                      final result = _visibleResults[index];
                      final directory = result['type'] == 'folder';
                      return ListTile(
                        leading: Icon(directory ? Icons.folder_rounded : Icons.insert_drive_file_rounded, color: directory ? const Color(0xFFFBBF24) : const Color(0xFF38BDF8)),
                        title: Text(result['name']?.toString() ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text('${result['endpointName'] ?? 'Storage'} • ${result['path'] ?? ''}', maxLines: 2, overflow: TextOverflow.ellipsis),
                        trailing: directory ? null : Text(_formatBytes((result['size'] as num?)?.toInt() ?? 0), style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12)),
                        onTap: () => widget.onOpenResult(result),
                      );
                    },
                  ),
          ),
        ]),
      );

  String _labelForCategory(String category) => switch (category) {
        'photos' => 'Photos',
        'videos' => 'Videos',
        'music' => 'Music',
        'apps' => 'Apps',
        'docs' => 'Documents',
        _ => 'Search',
      };

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
