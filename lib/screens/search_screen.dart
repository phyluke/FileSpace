import 'dart:async';

import 'package:flutter/material.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({
    super.key,
    required this.initialCategory,
    required this.onSearch,
    required this.onOpenResult,
  });

  final String initialCategory;
  final Future<Map<String, dynamic>> Function(
    String query,
    String category,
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
    if (_category.isNotEmpty) unawaited(_runSearch());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _runSearch() async {
    if (_controller.text.trim().isEmpty && _category.isEmpty) return;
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
      });
    } catch (error) {
      if (mounted && request == _requestId) setState(() => _error = error.toString());
    } finally {
      if (mounted && request == _requestId) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: const Color(0xFF12151C),
        appBar: AppBar(
          backgroundColor: const Color(0xFF12151C),
          title: Text(_category.isEmpty ? 'Search' : '${_labelForCategory(_category)}'),
          leading: IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.arrow_back)),
        ),
        body: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: TextField(
              controller: _controller,
              autofocus: widget.initialCategory.isEmpty,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _runSearch(),
              decoration: InputDecoration(
                hintText: 'Search files across all storages',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(onPressed: _runSearch, icon: const Icon(Icons.arrow_forward)),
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
                        if (_controller.text.trim().isNotEmpty || _category.isNotEmpty) unawaited(_runSearch());
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (_searching) const LinearProgressIndicator(minHeight: 2, color: Color(0xFF00ACC1)),
          if (_hasSearched)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _searching
                      ? 'Searching: $_completedStorages/$_totalStorages storages • $_scannedDirectories folders scanned • ${_results.length} results'
                      : '${_results.length} results${_truncated ? ' • result limit reached' : ''}',
                  style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                ),
              ),
            ),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!, style: const TextStyle(color: Color(0xFFFCA5A5)))),
          Expanded(
            child: _results.isEmpty
                ? Center(
                    child: Text(
                      _searching ? 'Searching storages…' : _hasSearched ? 'No matching files found.' : 'Search files across all connected storages.',
                      style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 15),
                    ),
                  )
                : ListView.separated(
                    itemCount: _results.length,
                    separatorBuilder: (_, _) => const Divider(height: 1, color: Color(0xFF2E3646)),
                    itemBuilder: (context, index) {
                      final result = _results[index];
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
