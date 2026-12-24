part of '../main.dart';

class _MediaPreviewScreen extends StatefulWidget {
  const _MediaPreviewScreen({
    required this.path,
    required this.title,
    required this.audioAlbum,
    required this.fileSizeBytes,
    required this.modified,
    required this.kind,
    required this.loading,
    required this.loadingProgress,
    this.preparation,
    required this.backgroundAudio,
    required this.rememberPosition,
    required this.mediaIdentity,
    required this.remoteStream,
    this.audioProxy,
    this.videoTrace,
    this.imageEntries,
    this.imageEntriesNotifier,
    this.stageImage,
    this.onDeleteEntry,
    required this.onClose,
    required this.onDelete,
    this.onShare,
  });

  final String path;
  final String title;
  final String audioAlbum;
  final int? fileSizeBytes;
  final DateTime? modified;
  final String kind;
  final bool loading;
  final double? loadingProgress;
  final ValueListenable<_PreviewPreparationState>? preparation;
  final bool backgroundAudio;
  final bool rememberPosition;
  final String mediaIdentity;
  final bool remoteStream;
  final RemoteMediaProxy? audioProxy;
  final VideoStartupTrace? videoTrace;
  final List<RemoteEntry>? imageEntries;
  final ValueListenable<List<RemoteEntry>>? imageEntriesNotifier;
  final Future<String> Function(RemoteEntry entry)? stageImage;
  final Future<void> Function(RemoteEntry entry)? onDeleteEntry;
  final VoidCallback onClose;
  final Future<void> Function() onDelete;
  final Future<void> Function({String? path, RemoteEntry? entry})? onShare;

  @override
  State<_MediaPreviewScreen> createState() => _MediaPreviewScreenState();
}

class _MediaPreviewScreenState extends State<_MediaPreviewScreen>
    with WidgetsBindingObserver {
  mk.Player? _video;
  mkv.VideoController? _videoController;
  StreamSubscription<String>? _videoErrorSubscription;
  StreamSubscription<bool>? _videoPlayingSubscription;
  AudioPlayer? _audio;
  PdfControllerPinch? _pdfController;
  int _pdfPage = 1;
  int _pdfPageCount = 0;
  final TextEditingController _pdfSearchInput = TextEditingController();
  final FocusNode _pdfSearchFocus = FocusNode();
  bool _pdfSearchVisible = false;
  bool _pdfPageScrubbing = false;
  Timer? _pdfPageBubbleTimer;
  bool _pdfSearchBusy = false;
  bool _pdfSearchCompleted = false;
  String? _pdfSearchError;
  List<_PdfSearchHit> _pdfSearchMatches = [];
  int _pdfSelectedMatch = -1;
  bool _pdfInitializationStarted = false;
  bool _pdfScaleGestureDetected = false;
  int _pdfInteractionGeneration = 0;
  int _currentImageIndex = 0;
  late List<RemoteEntry> _imageEntries;
  late PageController _imagePageController;
  final Map<int, Future<String>> _imagePathFutures = {};
  final Map<int, String> _imageReadyPaths = {};
  final Set<String> _imageDecodeRetriedEntries = {};
  bool _viewerChromeVisible = true;
  int _imageQuarterTurns = 0;
  String? _error;
  bool _ready = false;
  late String _activePath;
  late bool _isPreparing;
  double? _preparationProgress;
  bool _videoControlsVisible = true;
  bool _videoLandscape = false;
  bool _videoFill = false;
  bool _shuffleEnabled = false;
  bool _audioFavorite = false;
  LoopMode _audioLoopMode = LoopMode.off;
  Timer? _videoControlsTimer;
  Timer? _positionTimer;
  final FlutterSecureStorage _resumeStorage = const FlutterSecureStorage();

  Future<void> _shareCurrentMedia({String? path, RemoteEntry? entry}) async {
    final share = widget.onShare;
    if (share != null) {
      await share(path: path, entry: entry);
      return;
    }
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(path ?? _activePath)],
        subject: entry?.name ?? widget.title,
      ),
    );
  }

  String get _mediaLabel => switch (widget.kind) {
    'pdf' => 'PDF',
    'audio' => 'audio',
    'video' => 'video',
    _ => 'image',
  };

  Future<void> _showMediaInfo({String? path, RemoteEntry? entry}) async {
    final infoPath = path ?? _activePath;
    FileStat? stat;
    if (!widget.remoteStream) {
      try {
        stat = await File(infoPath).stat();
      } on FileSystemException {
        // Display the metadata supplied by the storage provider instead.
      }
    }
    final dimensions = widget.kind == 'image'
        ? await _imageDimensions(infoPath)
        : null;
    if (!mounted) return;
    final modified = entry?.modified ?? widget.modified ?? stat?.modified;
    final entryBytes = entry?.sizeBytes ?? 0;
    final bytes = entryBytes > 0
        ? entryBytes
        : widget.fileSizeBytes ?? stat?.size ?? 0;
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
            Text(entry?.name ?? widget.title),
            const SizedBox(height: 12),
            if (widget.kind == 'image') ...[
              if (dimensions != null) Text('Resolution  •  $dimensions'),
              Text('Path  •  ${entry?.path ?? infoPath}'),
            ],
            if (widget.kind == 'pdf') ...[
              Text(
                'Pages  •  ${_pdfPageCount > 0 ? _pdfPageCount : 'Unavailable'}',
              ),
              Text('Path  •  $infoPath'),
            ],
            Text('Size  •  $size'),
            if (modified != null) Text('Modified  •  ${modified.toLocal()}'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Future<String?> _imageDimensions(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        final frame = await codec.getNextFrame();
        final dimensions = '${frame.image.width} × ${frame.image.height}';
        frame.image.dispose();
        return dimensions;
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  Future<void> _confirmDeleteMedia({RemoteEntry? entry}) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete $_mediaLabel?'),
        content: Text(
          '“${entry?.name ?? widget.title}” will be permanently deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      if (entry != null && widget.onDeleteEntry != null) {
        await widget.onDeleteEntry!(entry);
      } else {
        await widget.onDelete();
      }
      if (mounted) widget.onClose();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  bool _imageIndexRetained(int index) =>
      (index - _currentImageIndex).abs() <= 1;

  Future<String> _imagePathAt(int index) {
    final existing = _imagePathFutures[index];
    if (existing != null) return existing;
    final entry = _imageEntries[index];
    final future =
        widget.stageImage?.call(entry) ?? Future<String>.value(entry.path);
    _imagePathFutures[index] = future;
    future.then<void>((path) {
      final resolvedIndex = _imagePathFutures.entries
          .where((cached) => identical(cached.value, future))
          .map((cached) => cached.key)
          .firstOrNull;
      if (!mounted ||
          resolvedIndex == null ||
          !_imageIndexRetained(resolvedIndex)) {
        if (resolvedIndex != null) _imagePathFutures.remove(resolvedIndex);
        unawaited(_releaseImagePath(path));
        return;
      }
      _imageReadyPaths[resolvedIndex] = path;
    }, onError: (Object _, StackTrace _) {});
    return future;
  }

  Future<void> _releaseImagePath(String path) async {
    if (_imageEntries.any((entry) => entry.path == path)) {
      return;
    }
    await FileImage(File(path)).evict();
    try {
      await File(path).delete();
    } on FileSystemException {
      // The temp preview may already have been cleaned up by the app route.
    }
  }

  void _trimImagePathCache() {
    final stale = _imagePathFutures.keys
        .where((index) => !_imageIndexRetained(index))
        .toList();
    for (final index in stale) {
      final future = _imagePathFutures.remove(index);
      final readyPath = _imageReadyPaths.remove(index);
      if (readyPath != null) {
        unawaited(_releaseImagePath(readyPath));
      } else if (future != null) {
        unawaited(
          future.then<void>(
            _releaseImagePath,
            onError: (Object _, StackTrace _) {},
          ),
        );
      }
    }
  }

  void _onImagePageChanged(int index) {
    setState(() => _currentImageIndex = index);
    _trimImagePathCache();
    for (final neighbor in [index - 1, index + 1]) {
      if (neighbor < 0 || neighbor >= _imageEntries.length) continue;
      unawaited(
        _imagePathAt(
          neighbor,
        ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  }

  Future<void> _shareCurrentImage() async {
    final entry = _imageEntries[_currentImageIndex];
    try {
      final path = await _imagePathAt(_currentImageIndex);
      if (!mounted) return;
      await _shareCurrentMedia(path: path, entry: entry);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not prepare ${entry.name}: $error')),
        );
      }
    }
  }

  Future<void> _showCurrentImageInfo() async {
    final entry = _imageEntries[_currentImageIndex];
    try {
      final path = await _imagePathAt(_currentImageIndex);
      if (!mounted) return;
      await _showMediaInfo(path: path, entry: entry);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not read ${entry.name}: $error')),
        );
      }
    }
  }

  Future<void> _deleteCurrentImage() async {
    final entry = _imageEntries[_currentImageIndex];
    await _confirmDeleteMedia(entry: entry);
  }

  void _toggleViewerChrome() =>
      setState(() => _viewerChromeVisible = !_viewerChromeVisible);

  void _retryImage(int index) {
    final oldPath = _imageReadyPaths.remove(index);
    _imagePathFutures.remove(index);
    if (oldPath != null) unawaited(_releaseImagePath(oldPath));
    setState(() {});
  }

  void _retryImageAfterDecodeFailure(int index, String path) {
    final entryPath = _imageEntries[index].path;
    if (!_imageDecodeRetriedEntries.add(entryPath)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index >= _imageEntries.length) return;
      if (_imagePathFutures[index] == null || _imageReadyPaths[index] != path) {
        return;
      }
      _retryImage(index);
    });
  }

  Widget _buildImageGallery() {
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: RotatedBox(
            quarterTurns: _imageQuarterTurns,
            child: PhotoViewGallery.builder(
              itemCount: _imageEntries.length,
              pageController: _imagePageController,
              backgroundDecoration: const BoxDecoration(
                color: Color(0xFF080A0D),
              ),
              scrollPhysics: const BouncingScrollPhysics(),
              onPageChanged: _onImagePageChanged,
              loadingBuilder: (context, progress) => const Center(
                child: CircularProgressIndicator(color: _heroCyan),
              ),
              builder: (context, index) {
                final entry = _imageEntries[index];
                final imageFuture = _imagePathAt(index);
                return PhotoViewGalleryPageOptions.customChild(
                  child: FutureBuilder<String>(
                    future: imageFuture,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.broken_image_outlined,
                                color: Colors.white70,
                                size: 48,
                              ),
                              const SizedBox(height: 12),
                              const Text(
                                'This image could not be opened.',
                                style: TextStyle(color: Colors.white70),
                              ),
                              TextButton.icon(
                                onPressed: () => _retryImage(index),
                                icon: const Icon(Icons.refresh),
                                label: const Text('Retry'),
                              ),
                            ],
                          ),
                        );
                      }
                      if (!snapshot.hasData) {
                        return const Center(
                          child: CircularProgressIndicator(color: _heroCyan),
                        );
                      }
                      return Center(
                        child: Image.file(
                          File(snapshot.data!),
                          key: ValueKey('${entry.path}:${snapshot.data}'),
                          fit: BoxFit.contain,
                          errorBuilder: (context, error, stackTrace) {
                            final retryAlreadyUsed = _imageDecodeRetriedEntries
                                .contains(entry.path);
                            _retryImageAfterDecodeFailure(
                              index,
                              snapshot.data!,
                            );
                            if (!retryAlreadyUsed) {
                              return const Center(
                                child: CircularProgressIndicator(
                                  color: _heroCyan,
                                ),
                              );
                            }
                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.broken_image_outlined,
                                  color: Colors.white70,
                                  size: 48,
                                ),
                                const SizedBox(height: 12),
                                const Text(
                                  'This image could not be decoded.',
                                  style: TextStyle(color: Colors.white70),
                                ),
                                TextButton.icon(
                                  onPressed: () {
                                    _imageDecodeRetriedEntries.remove(
                                      entry.path,
                                    );
                                    _retryImage(index);
                                  },
                                  icon: const Icon(Icons.refresh),
                                  label: const Text('Retry'),
                                ),
                              ],
                            );
                          },
                        ),
                      );
                    },
                  ),
                  childSize: MediaQuery.sizeOf(context),
                  minScale: PhotoViewComputedScale.contained,
                  initialScale: PhotoViewComputedScale.contained,
                  maxScale: PhotoViewComputedScale.covered * 2,
                  scaleStateCycle: (state) =>
                      state == PhotoViewScaleState.initial
                      ? PhotoViewScaleState.zoomedIn
                      : PhotoViewScaleState.initial,
                  onTapUp: (context, details, controllerValue) =>
                      _toggleViewerChrome(),
                  semanticLabel: entry.name,
                );
              },
            ),
          ),
        ),
        if (_viewerChromeVisible) ...[
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: Container(
              color: Colors.black54,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: SafeArea(
                bottom: false,
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Back',
                      onPressed: widget.onClose,
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                    ),
                    Expanded(
                      child: Text(
                        _imageEntries[_currentImageIndex].name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Rotate 90°',
                      onPressed: () => setState(
                        () => _imageQuarterTurns = (_imageQuarterTurns + 1) % 4,
                      ),
                      icon: const Icon(Icons.rotate_right, color: Colors.white),
                    ),
                    IconButton(
                      tooltip: 'Share',
                      onPressed: _shareCurrentImage,
                      icon: const Icon(
                        Icons.share_outlined,
                        color: Colors.white,
                      ),
                    ),
                    PopupMenuButton<String>(
                      iconColor: Colors.white,
                      onSelected: (action) async {
                        switch (action) {
                          case 'open':
                            final path = await _imagePathAt(_currentImageIndex);
                            await OpenFilex.open(path);
                            break;
                          case 'info':
                            await _showCurrentImageInfo();
                            break;
                          case 'delete':
                            await _deleteCurrentImage();
                            break;
                        }
                      },
                      itemBuilder: (context) => const [
                        PopupMenuItem(
                          value: 'open',
                          child: ListTile(
                            leading: Icon(Icons.open_in_new),
                            title: Text('Open with'),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'info',
                          child: ListTile(
                            leading: Icon(Icons.info_outline),
                            title: Text('Details'),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'delete',
                          child: ListTile(
                            leading: Icon(Icons.delete_outline),
                            title: Text('Delete'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              color: Colors.black54,
              padding: const EdgeInsets.only(top: 10, bottom: 8),
              child: SafeArea(
                top: false,
                child: Center(
                  child: Text(
                    '${_currentImageIndex + 1} / ${_imageEntries.length}',
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Future<String> _resumeKey() async {
    final digest = await crypto.Sha256().hash(
      utf8.encode(widget.mediaIdentity),
    );
    return 'filespace.resume.${base64Url.encode(digest.bytes)}';
  }

  Future<void> _restorePosition(
    Future<void> Function(Duration) seek,
    Duration duration,
  ) async {
    if (!widget.rememberPosition) return;
    final raw = await _resumeStorage.read(key: await _resumeKey());
    final milliseconds = int.tryParse(raw ?? '');
    if (milliseconds == null ||
        milliseconds < 1000 ||
        milliseconds >= duration.inMilliseconds) {
      return;
    }
    await seek(Duration(milliseconds: milliseconds));
  }

  Future<void> _savePlaybackPosition() async {
    if (!widget.rememberPosition) return;
    final position = _video?.state.position ?? _audio?.position;
    if (position == null || position <= Duration.zero) return;
    await _resumeStorage.write(
      key: await _resumeKey(),
      value: position.inMilliseconds.toString(),
    );
  }

  void _startPositionSaveTimer() {
    _positionTimer?.cancel();
    _positionTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_savePlaybackPosition()),
    );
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
    _activePath = widget.path;
    _isPreparing = widget.loading;
    _preparationProgress = widget.loadingProgress;
    widget.preparation?.addListener(_onPreparationChanged);
    _imageEntries = List<RemoteEntry>.of(
      widget.imageEntriesNotifier?.value ?? widget.imageEntries ?? const [],
    );
    widget.imageEntriesNotifier?.addListener(_onImageEntriesChanged);
    if (_imageEntries.isEmpty && widget.kind == 'image') {
      _imageEntries.add(
        RemoteEntry(
          name: widget.title,
          path: widget.path,
          kind: EntryKind.file,
          sizeBytes: widget.fileSizeBytes ?? 0,
          modified: widget.modified,
        ),
      );
    }
    final tappedImageIndex = _imageEntries.indexWhere(
      (entry) => entry.path == widget.path,
    );
    _currentImageIndex = tappedImageIndex < 0 ? 0 : tappedImageIndex;
    _imagePageController = PageController(initialPage: _currentImageIndex);
    final initialPreparation = widget.preparation?.value;
    if (initialPreparation != null) {
      _isPreparing = initialPreparation.loading;
      _preparationProgress = initialPreparation.progress;
      if (initialPreparation.path != null) {
        _activePath = initialPreparation.path!;
      }
      _error = initialPreparation.error;
    }
    WidgetsBinding.instance.addObserver(this);
    if (_isPreparing) return;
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
    if (oldWidget.preparation != widget.preparation) {
      oldWidget.preparation?.removeListener(_onPreparationChanged);
      widget.preparation?.addListener(_onPreparationChanged);
    }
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

  void _onPreparationChanged() {
    final state = widget.preparation?.value;
    if (state == null || !mounted) return;
    setState(() {
      _isPreparing = state.loading;
      _preparationProgress = state.progress;
      if (state.path != null) _activePath = state.path!;
      if (state.error != null) _error = state.error;
      if (state.path != null) _error = null;
      if (state.path != null &&
          widget.kind == 'image' &&
          _imageEntries.isNotEmpty) {
        _imagePathFutures[_currentImageIndex] = Future<String>.value(
          state.path,
        );
        _imageReadyPaths[_currentImageIndex] = state.path!;
      }
    });
    if (!state.loading && state.path != null && widget.kind == 'pdf') {
      _initializePdf();
    }
  }

  void _onImageEntriesChanged() {
    final updatedEntries = widget.imageEntriesNotifier?.value;
    if (!mounted || updatedEntries == null || updatedEntries.isEmpty) return;

    final oldIndex = _currentImageIndex;
    final currentPath = _imageEntries.isEmpty
        ? widget.path
        : _imageEntries[oldIndex].path;
    final newIndex = updatedEntries.indexWhere(
      (entry) => entry.path == currentPath,
    );
    final targetIndex = newIndex < 0 ? 0 : newIndex;

    if (oldIndex != targetIndex) {
      final readyPath = _imageReadyPaths.remove(oldIndex);
      final pendingPath = _imagePathFutures.remove(oldIndex);
      if (readyPath != null) {
        _imageReadyPaths[targetIndex] = readyPath;
        _imagePathFutures[targetIndex] = Future<String>.value(readyPath);
      } else if (pendingPath != null) {
        _imagePathFutures[targetIndex] = pendingPath;
      }
    }

    setState(() {
      _imageEntries = List<RemoteEntry>.of(updatedEntries);
      _currentImageIndex = targetIndex;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_imagePageController.hasClients) return;
      _imagePageController.jumpToPage(targetIndex);
    });
    _trimImagePathCache();
    for (final neighbor in [targetIndex - 1, targetIndex + 1]) {
      if (neighbor < 0 || neighbor >= _imageEntries.length) continue;
      unawaited(
        _imagePathAt(
          neighbor,
        ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  }

  void _scheduleVideoControlsHide() {
    _videoControlsTimer?.cancel();
    _videoControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _video?.state.playing == true) {
        setState(() => _videoControlsVisible = false);
        unawaited(_syncVideoSystemUiMode());
      }
    });
  }

  void _toggleVideoControls() {
    setState(() => _videoControlsVisible = !_videoControlsVisible);
    unawaited(_syncVideoSystemUiMode());
    if (_videoControlsVisible) _scheduleVideoControlsHide();
  }

  Future<void> _syncVideoSystemUiMode() async {
    final mode = _videoLandscape && !_videoControlsVisible
        ? SystemUiMode.immersiveSticky
        : SystemUiMode.edgeToEdge;
    await SystemChrome.setEnabledSystemUIMode(mode);
  }

  Future<void> _toggleVideoOrientation() async {
    _videoLandscape = !_videoLandscape;
    await SystemChrome.setPreferredOrientations(
      _videoLandscape
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
    await _syncVideoSystemUiMode();
    if (mounted) setState(() {});
  }

  @override
  void didChangeMetrics() {
    if (widget.kind != 'video') return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_syncVideoSystemUiMode());
    });
  }

  Future<void> _initializeVideo() async {
    final player = mk.Player(
      configuration: mk.PlayerConfiguration(title: widget.title),
    );
    _video = player;
    _videoController = mkv.VideoController(player);
    await _videoErrorSubscription?.cancel();
    _videoErrorSubscription = player.stream.error.listen((message) {
      if (mounted) {
        setState(() => _error = 'This video could not be played: $message');
      }
    });
    _videoPlayingSubscription = player.stream.playing.listen((playing) {
      if (playing) widget.videoTrace?.firstPlayingTransition();
    });
    try {
      final controller = _videoController!;
      final trace = widget.videoTrace;
      if (trace != null) {
        unawaited(
          controller.waitUntilFirstFrameRendered.then<void>(
            (_) => trace.firstFrameRendered(),
            onError: (Object error, StackTrace stackTrace) {
              trace.log('first-frame wait failed: $error');
            },
          ),
        );
        trace.log('T1 media_kit player.open(Media) called');
      }
      await player.open(mk.Media(_activePath), play: false);
      trace?.log('media_kit player.open returned');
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
    final player = await BackgroundAudioSession.instance.createPlayer(
      proxy: widget.audioProxy,
    );
    _audio = player;
    try {
      final mediaItem = MediaItem(
        id: widget.mediaIdentity,
        title: widget.title,
        artist: 'FileSpace',
        album: widget.audioAlbum.isEmpty ? null : widget.audioAlbum,
      );
      await BackgroundAudioSession.instance.updateMediaItem(mediaItem);
      await player.setAudioSource(
        widget.remoteStream
            ? AudioSource.uri(Uri.parse(_activePath), tag: mediaItem)
            : AudioSource.file(_activePath, tag: mediaItem),
      );
      await BackgroundAudioSession.instance.updateMediaItem(
        mediaItem.copyWith(duration: player.duration),
      );
      if (!mounted) {
        if (widget.backgroundAudio) {
          await _restorePosition(player.seek, player.duration ?? Duration.zero);
          unawaited(player.play());
        } else {
          await BackgroundAudioSession.instance.disposePlayer(player);
        }
        return;
      }
      await _restorePosition(player.seek, player.duration ?? Duration.zero);
      setState(() => _ready = true);
      _startPositionSaveTimer();
      unawaited(player.play());
      unawaited(_requestAudioNotificationAccess());
    } catch (error) {
      await BackgroundAudioSession.instance.disposePlayer(player);
      if (mounted) {
        setState(
          () => _error = 'This audio format could not be played: $error',
        );
      }
    }
  }

  Future<void> _requestAudioNotificationAccess() async {
    if (!Platform.isAndroid) return;
    final status = await Permission.notification.status;
    final result = status.isGranted || status.isPermanentlyDenied
        ? status
        : await Permission.notification.request();
    if (result.isGranted || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Allow notifications for FileSpace to show playback controls in the notification panel.',
        ),
      ),
    );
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
    if (_pdfInitializationStarted || _pdfController != null) return;
    _pdfInitializationStarted = true;
    unawaited(_initializePdfAsync());
  }

  Future<void> _initializePdfAsync() async {
    try {
      var initialPage = 1;
      if (widget.rememberPosition) {
        try {
          initialPage =
              int.tryParse(
                await _resumeStorage.read(
                      key: '${await _resumeKey()}.pdf-page',
                    ) ??
                    '',
              ) ??
              1;
        } catch (_) {
          initialPage = 1;
        }
      }
      if (!mounted) return;
      final controller = PdfControllerPinch(
        document: PdfDocument.openFile(_activePath),
        initialPage: initialPage < 1 ? 1 : initialPage,
      );
      if (!mounted) {
        controller.dispose();
        return;
      }
      _pdfController = controller;
      _pdfPage = initialPage < 1 ? 1 : initialPage;
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) setState(() => _error = _pdfOpenError(error));
    } finally {
      _pdfInitializationStarted = false;
    }
  }

  String _pdfOpenError(Object error) {
    if (error.toString().toLowerCase().contains('password')) {
      return 'This PDF is password protected and cannot be opened here.';
    }
    return 'This PDF could not be opened. It may be damaged or use an unsupported format.';
  }

  Future<void> _savePdfPage(int page) async {
    if (!widget.rememberPosition || page < 1) return;
    try {
      await _resumeStorage.write(
        key: '${await _resumeKey()}.pdf-page',
        value: page.toString(),
      );
    } catch (_) {
      // Ignore secure-storage failures so the reader remains usable.
    }
  }

  void _showPdfTextSearch() {
    if (_pdfController == null || _pdfPageCount < 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('The PDF is still loading.')),
      );
      return;
    }
    setState(() {
      _pdfSearchVisible = true;
      _pdfSearchError = null;
    });
  }

  Future<void> _runPdfTextSearch() async {
    final query = _pdfSearchInput.text.trim();
    if (query.isEmpty || _pdfSearchBusy) return;
    _pdfSearchFocus.unfocus();
    unawaited(
      SystemChannels.textInput
          .invokeMethod<void>('TextInput.hide')
          .catchError((Object _) {}),
    );
    setState(() {
      _pdfSearchBusy = true;
      _pdfSearchCompleted = false;
      _pdfSearchError = null;
      _pdfSearchMatches = [];
      _pdfSelectedMatch = -1;
    });
    try {
      final result =
          await _pdfTextChannel.invokeMapMethod<String, dynamic>(
            'searchMatches',
            {'path': _activePath, 'query': query},
          ) ??
          const <String, dynamic>{};
      if (!mounted || !_pdfSearchVisible) return;
      final matches = (result['matches'] as List? ?? const [])
          .whereType<Map>()
          .map((match) {
            final rectangles = (match['rectangles'] as List? ?? const [])
                .whereType<Map>()
                .map(
                  (rect) => _PdfSearchRect(
                    left: (rect['left'] as num?)?.toDouble() ?? 0,
                    top: (rect['top'] as num?)?.toDouble() ?? 0,
                    width: (rect['width'] as num?)?.toDouble() ?? 0,
                    height: (rect['height'] as num?)?.toDouble() ?? 0,
                    visualRotation:
                        (rect['visualRotation'] as num?)?.toInt() ?? 0,
                  ),
                )
                .map(_normalizePdfSearchRect)
                .whereType<_PdfSearchRect>()
                .toList(growable: false);
            return _PdfSearchHit(
              page: (match['page'] as num?)?.toInt() ?? 1,
              rectangles: rectangles,
            );
          })
          .where((hit) => hit.page > 0 && hit.rectangles.isNotEmpty)
          .toList(growable: false);
      final searchableTextFound = result['searchableText'] == true;
      setState(() {
        _pdfSearchMatches = matches;
        _pdfSelectedMatch = matches.isEmpty ? -1 : 0;
        _pdfSearchCompleted = true;
        if (matches.isEmpty) {
          _pdfSearchError = searchableTextFound
              ? 'No matches found.'
              : 'This PDF has no searchable text. Scanned pages need OCR.';
        }
      });
      if (matches.isNotEmpty) {
        await _pdfController?.animateToPage(
          pageNumber: matches.first.page,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    } catch (error) {
      if (mounted && _pdfSearchVisible) {
        setState(() => _pdfSearchError = 'Could not search this PDF: $error');
      }
    } finally {
      if (mounted) setState(() => _pdfSearchBusy = false);
    }
  }

  Future<void> _selectPdfSearchMatch(int direction) async {
    if (_pdfSearchMatches.isEmpty) return;
    final nextIndex =
        (_pdfSelectedMatch + direction) % _pdfSearchMatches.length;
    setState(
      () => _pdfSelectedMatch = nextIndex < 0
          ? nextIndex + _pdfSearchMatches.length
          : nextIndex,
    );
    await _pdfController?.animateToPage(
      pageNumber: _pdfSearchMatches[_pdfSelectedMatch].page,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  List<Widget> _buildPdfSearchHighlights(PdfControllerPinch controller) {
    if (_pdfSearchMatches.isEmpty || !_pdfSearchVisible) return const [];
    const highlightTopPaddingRatio = 0.45;
    const highlightBottomPaddingRatio = 0.25;
    return [
      Positioned.fill(
        child: IgnorePointer(
          child: LayoutBuilder(
            builder: (context, constraints) => AnimatedBuilder(
              animation: controller,
              builder: (context, _) {
                final viewport = Rect.fromLTWH(
                  0,
                  0,
                  constraints.maxWidth,
                  constraints.maxHeight,
                );
                final highlights = <Widget>[];
                for (var index = 0; index < _pdfSearchMatches.length; index++) {
                  final hit = _pdfSearchMatches[index];
                  if (hit.rectangles.isEmpty) continue;
                  try {
                    final page = controller.getPageRect(hit.page);
                    if (page == null) continue;
                    final selected = index == _pdfSelectedMatch;
                    for (
                      var rectIndex = 0;
                      rectIndex < hit.rectangles.length;
                      rectIndex++
                    ) {
                      final textRect = _normalizePdfSearchRect(
                        hit.rectangles[rectIndex],
                      );
                      if (textRect == null) continue;
                      final rotation =
                          ((textRect.visualRotation % 360) + 360) % 360;
                      var leftPadding = 0.0;
                      var rightPadding = 0.0;
                      var topPadding = 0.0;
                      var bottomPadding = 0.0;
                      switch (rotation) {
                        case 90:
                          leftPadding =
                              textRect.width * highlightBottomPaddingRatio;
                          rightPadding =
                              textRect.width * highlightTopPaddingRatio;
                          break;
                        case 180:
                          topPadding =
                              textRect.height * highlightBottomPaddingRatio;
                          bottomPadding =
                              textRect.height * highlightTopPaddingRatio;
                          break;
                        case 270:
                          leftPadding =
                              textRect.width * highlightTopPaddingRatio;
                          rightPadding =
                              textRect.width * highlightBottomPaddingRatio;
                          break;
                        default:
                          topPadding =
                              textRect.height * highlightTopPaddingRatio;
                          bottomPadding =
                              textRect.height * highlightBottomPaddingRatio;
                      }
                      final paddedLeft = (textRect.left - leftPadding)
                          .clamp(0.0, 1.0)
                          .toDouble();
                      final paddedRight =
                          (textRect.left + textRect.width + rightPadding)
                              .clamp(0.0, 1.0)
                              .toDouble();
                      final paddedTop = (textRect.top - topPadding)
                          .clamp(0.0, 1.0)
                          .toDouble();
                      final paddedBottom =
                          (textRect.top + textRect.height + bottomPadding)
                              .clamp(0.0, 1.0)
                              .toDouble();
                      final paddedWidth = paddedRight - paddedLeft;
                      final paddedHeight = paddedBottom - paddedTop;
                      if (paddedWidth <= 0 || paddedHeight <= 0) continue;
                      final documentRect = Rect.fromLTWH(
                        page.left + paddedLeft * page.width,
                        page.top + paddedTop * page.height,
                        paddedWidth * page.width,
                        paddedHeight * page.height,
                      );
                      final rect = MatrixUtils.transformRect(
                        controller.value,
                        documentRect,
                      );
                      if (!rect.overlaps(viewport)) continue;
                      highlights.add(
                        Positioned.fromRect(
                          rect: rect,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: selected
                                  ? const Color(0x99FF6D00)
                                  : const Color(0x88FFD600),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      );
                    }
                  } catch (_) {
                    // pdfx can briefly report no page rect while changing pages.
                  }
                }
                return Stack(clipBehavior: Clip.none, children: highlights);
              },
            ),
          ),
        ),
      ),
    ];
  }

  Widget _buildPdfPageSlider(PdfControllerPinch controller) {
    if (_pdfPageCount < 1 || !_viewerChromeVisible) {
      return const SizedBox.shrink();
    }
    final pageFraction = _pdfPageCount < 2
        ? 0.0
        : (_pdfPage - 1) / (_pdfPageCount - 1);
    return Positioned.fill(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final height = constraints.maxHeight;
          const handleInset = 22.0;
          final usableHeight = math
              .max(1.0, height - handleInset * 2)
              .toDouble();
          final handleCenter = handleInset + pageFraction * usableHeight;
          final bubbleTop = (handleCenter - 16)
              .clamp(4.0, math.max(4.0, height - 36))
              .toDouble();
          return Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                right: 0,
                top: 0,
                bottom: 0,
                width: 36,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (details) => _setPdfPageFromDrag(
                    details.localPosition.dy,
                    height,
                    controller,
                  ),
                  onTapUp: (_) => _setPdfPageScrubbing(false),
                  onTapCancel: () => _setPdfPageScrubbing(false),
                  onVerticalDragStart: (details) {
                    _setPdfPageScrubbing(true);
                    _setPdfPageFromDrag(
                      details.localPosition.dy,
                      height,
                      controller,
                    );
                  },
                  onVerticalDragUpdate: (details) => _setPdfPageFromDrag(
                    details.localPosition.dy,
                    height,
                    controller,
                  ),
                  onVerticalDragEnd: (_) => _setPdfPageScrubbing(false),
                  onVerticalDragCancel: () => _setPdfPageScrubbing(false),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Container(
                        width: 3,
                        margin: const EdgeInsets.symmetric(vertical: 22),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      Positioned(
                        left: 0,
                        right: 0,
                        top: handleCenter - 21,
                        child: Center(
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 120),
                            width: 16,
                            height: 42,
                            decoration: BoxDecoration(
                              color: _pdfPageScrubbing
                                  ? _heroCyan
                                  : const Color(0xD9E2E8F0),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(
                                color: _pdfPageScrubbing
                                    ? const Color(0xFFB2F5FC)
                                    : Colors.white70,
                                width: 1,
                              ),
                              boxShadow: const [
                                BoxShadow(color: Colors.black54, blurRadius: 4),
                              ],
                            ),
                            child: Center(
                              child: Container(
                                width: 3,
                                height: 16,
                                decoration: BoxDecoration(
                                  color: _pdfPageScrubbing
                                      ? Colors.white
                                      : const Color(0xFF475569),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                right: 42,
                top: bubbleTop,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 160),
                    opacity: _pdfPageScrubbing ? 1 : 0,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: const Color(0xE61A1C20),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        child: Text(
                          'Page $_pdfPage / $_pdfPageCount',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  void _setPdfPageScrubbing(bool active) {
    _pdfPageBubbleTimer?.cancel();
    if (active) {
      if (mounted && !_pdfPageScrubbing) {
        setState(() => _pdfPageScrubbing = true);
      }
      return;
    }
    _pdfPageBubbleTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _pdfPageScrubbing = false);
    });
  }

  void _setPdfPageFromDrag(
    double localY,
    double trackHeight,
    PdfControllerPinch controller,
  ) {
    if (_pdfPageCount < 2 || trackHeight <= 0) return;
    _setPdfPageScrubbing(true);
    final fraction = ((localY - 22) / math.max(1.0, trackHeight - 44)).clamp(
      0.0,
      1.0,
    );
    final page = (fraction * (_pdfPageCount - 1)).round() + 1;
    if (_pdfPage != page && mounted) setState(() => _pdfPage = page);
    unawaited(
      controller.animateToPage(
        pageNumber: page,
        duration: const Duration(milliseconds: 60),
        curve: Curves.linear,
      ),
    );
  }

  void _closePdfTextSearch() {
    FocusScope.of(context).unfocus();
    setState(() {
      _pdfSearchVisible = false;
      _pdfSearchInput.clear();
      _pdfSearchMatches = [];
      _pdfSelectedMatch = -1;
      _pdfSearchCompleted = false;
      _pdfSearchError = null;
    });
  }

  void _handlePdfInteractionStart(ScaleStartDetails details) {
    _pdfInteractionGeneration++;
    _pdfScaleGestureDetected = false;
  }

  void _handlePdfInteractionUpdate(ScaleUpdateDetails details) {
    if ((details.scale - 1).abs() > 0.015) {
      _pdfScaleGestureDetected = true;
    }
  }

  void _handlePdfInteractionEnd(ScaleEndDetails details) {
    final hadScaleGesture = _pdfScaleGestureDetected;
    _pdfScaleGestureDetected = false;
    if (!hadScaleGesture) return;
    final generation = _pdfInteractionGeneration;
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 120), () async {
        if (!mounted || generation != _pdfInteractionGeneration) return;
        final controller = _pdfController;
        if (controller == null || controller.zoomRatio > 1.05) return;
        final page = _pdfPage.clamp(1, _pdfPageCount).toInt();
        final fitMatrix = controller.calculatePageFitMatrix(pageNumber: page);
        if (fitMatrix != null) {
          await controller.goTo(
            destination: fitMatrix,
            duration: Duration.zero,
            curve: Curves.linear,
          );
        }
      }),
    );
  }

  @override
  void dispose() {
    final video = _video;
    final audio = _audio;
    _videoControlsTimer?.cancel();
    _imagePageController.dispose();
    for (final entry in _imageReadyPaths.entries) {
      unawaited(_releaseImagePath(entry.value));
    }
    _positionTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.preparation?.removeListener(_onPreparationChanged);
    widget.imageEntriesNotifier?.removeListener(_onImageEntriesChanged);
    unawaited(_savePlaybackPosition());
    if (_videoLandscape) {
      unawaited(
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
        ]),
      );
    }
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    unawaited(_videoErrorSubscription?.cancel());
    unawaited(_videoPlayingSubscription?.cancel());
    if (video != null) unawaited(video.dispose());
    if (audio != null && !widget.backgroundAudio) {
      unawaited(BackgroundAudioSession.instance.disposePlayer(audio));
    }
    _pdfController?.dispose();
    _pdfPageBubbleTimer?.cancel();
    _pdfSearchInput.dispose();
    _pdfSearchFocus.dispose();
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
              top: widget.kind != 'video',
              bottom: widget.kind != 'video',
              left: widget.kind != 'video',
              right: widget.kind != 'video',
              child: Column(
                children: [
                  if (widget.kind != 'video' &&
                      widget.kind != 'image' &&
                      (widget.kind != 'pdf' || _viewerChromeVisible))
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
                              onPressed: _shareCurrentMedia,
                              icon: const Icon(Icons.share_outlined),
                              color: Colors.white,
                            ),
                            IconButton(
                              onPressed: () => setState(
                                () => _audioFavorite = !_audioFavorite,
                              ),
                              icon: Icon(
                                _audioFavorite ? Icons.star : Icons.star_border,
                              ),
                              color: Colors.white,
                            ),
                            PopupMenuButton<String>(
                              iconColor: Colors.white,
                              onSelected: (action) async {
                                if (action == 'info') {
                                  await _showMediaInfo();
                                }
                                if (action == 'delete') {
                                  await _confirmDeleteMedia();
                                }
                                if (action.startsWith('speed:')) {
                                  await _audio?.setSpeed(
                                    double.parse(action.substring(6)),
                                  );
                                }
                              },
                              itemBuilder: (context) => const [
                                PopupMenuItem(
                                  value: 'speed:1',
                                  child: Text('Normal speed'),
                                ),
                                PopupMenuItem(
                                  value: 'speed:1.5',
                                  child: Text('1.5× speed'),
                                ),
                                PopupMenuItem(
                                  value: 'speed:2',
                                  child: Text('2× speed'),
                                ),
                                PopupMenuDivider(),
                                PopupMenuItem(
                                  value: 'info',
                                  child: ListTile(
                                    leading: Icon(Icons.info_outline),
                                    title: Text('Info'),
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'delete',
                                  child: ListTile(
                                    leading: Icon(Icons.delete_outline),
                                    title: Text('Delete'),
                                  ),
                                ),
                              ],
                            ),
                          ] else ...[
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (widget.kind == 'image' ||
                                widget.kind == 'pdf') ...[
                              if (widget.kind == 'pdf')
                                IconButton(
                                  tooltip: 'Search in PDF',
                                  onPressed: _showPdfTextSearch,
                                  icon: const Icon(Icons.search),
                                  color: Colors.white,
                                ),
                              IconButton(
                                tooltip: 'Share',
                                onPressed: _shareCurrentMedia,
                                icon: const Icon(Icons.share_outlined),
                                color: Colors.white,
                              ),
                              if (widget.kind == 'image')
                                IconButton(
                                  tooltip: _audioFavorite
                                      ? 'Remove from favorites'
                                      : 'Add to favorites',
                                  onPressed: () => setState(
                                    () => _audioFavorite = !_audioFavorite,
                                  ),
                                  icon: Icon(
                                    _audioFavorite
                                        ? Icons.star_rounded
                                        : Icons.star_outline_rounded,
                                  ),
                                  color: _audioFavorite
                                      ? const Color(0xFFFFD66B)
                                      : Colors.white,
                                ),
                              PopupMenuButton<String>(
                                icon: const Icon(
                                  Icons.more_vert,
                                  color: Colors.white,
                                ),
                                onSelected: (action) async {
                                  if (action == 'share') {
                                    await _shareCurrentMedia();
                                  } else if (action == 'open') {
                                    await OpenFilex.open(_activePath);
                                  } else if (action == 'info') {
                                    await _showMediaInfo();
                                  } else if (action == 'delete') {
                                    await _confirmDeleteMedia();
                                  }
                                },
                                itemBuilder: (context) => const [
                                  PopupMenuItem(
                                    value: 'share',
                                    child: ListTile(
                                      leading: Icon(Icons.share_outlined),
                                      title: Text('Share'),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: 'open',
                                    child: ListTile(
                                      leading: Icon(Icons.open_in_new),
                                      title: Text('Open with'),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: 'info',
                                    child: ListTile(
                                      leading: Icon(Icons.info_outline),
                                      title: Text('Info'),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: ListTile(
                                      leading: Icon(Icons.delete_outline),
                                      title: Text('Delete'),
                                    ),
                                  ),
                                ],
                              ),
                            ] else
                              IconButton(
                                onPressed: widget.onClose,
                                icon: const Icon(Icons.close),
                                color: Colors.white,
                              ),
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
    if (_isPreparing) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 200,
              child: LinearProgressIndicator(
                value: _preparationProgress,
                color: _heroCyan,
                backgroundColor: Colors.white12,
                minHeight: 4,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _preparationProgress == null
                  ? (widget.kind == 'video'
                        ? 'Preparing video…'
                        : 'Preparing media…')
                  : 'Preparing PDF · ${(_preparationProgress! * 100).round()}%',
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
      return _buildImageGallery();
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
    return Stack(
      fit: StackFit.expand,
      children: [
        PdfViewPinch(
          controller: controller,
          scrollDirection: Axis.vertical,
          minScale: 1,
          maxScale: 8,
          onInteractionStart: _handlePdfInteractionStart,
          onInteractionUpdate: _handlePdfInteractionUpdate,
          onInteractionEnd: _handlePdfInteractionEnd,
          backgroundDecoration: const BoxDecoration(color: Color(0xFF080A0D)),
          builders: PdfViewPinchBuilders<DefaultBuilderOptions>(
            options: const DefaultBuilderOptions(),
            documentLoaderBuilder: (_) => _buildPdfLoading(controller),
            pageLoaderBuilder: (_) => const Center(
              child: CircularProgressIndicator(color: _heroCyan),
            ),
            errorBuilder: (_, error) => Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _pdfOpenError(error),
                  style: const TextStyle(color: Colors.white70),
                ),
              ),
            ),
          ),
          onPageChanged: (page) {
            if (!mounted) return;
            setState(() => _pdfPage = page);
            unawaited(_savePdfPage(page));
          },
          onDocumentLoaded: (document) {
            if (!mounted) return;
            final validPage = _pdfPage.clamp(1, document.pagesCount).toInt();
            final needsPageCorrection = validPage != _pdfPage;
            setState(() {
              _pdfPageCount = document.pagesCount;
              _pdfPage = validPage;
            });
            if (needsPageCorrection) {
              unawaited(
                controller.animateToPage(
                  pageNumber: validPage,
                  duration: Duration.zero,
                  curve: Curves.linear,
                ),
              );
            }
          },
          onDocumentError: (error) {
            if (mounted) setState(() => _error = _pdfOpenError(error));
          },
        ),
        ..._buildPdfSearchHighlights(controller),
        _buildPdfPageSlider(controller),
        if (_pdfSearchVisible)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: AnimatedPadding(
              duration: Duration.zero,
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: SafeArea(
                top: false,
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    color: Color(0xFF1D1E23),
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(28),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_pdfSearchError != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                _pdfSearchError!,
                                style: const TextStyle(
                                  color: Colors.orangeAccent,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _pdfSearchInput,
                                focusNode: _pdfSearchFocus,
                                textInputAction: TextInputAction.search,
                                onSubmitted: (_) =>
                                    unawaited(_runPdfTextSearch()),
                                onChanged: (_) => setState(() {
                                  _pdfSearchMatches = [];
                                  _pdfSelectedMatch = -1;
                                  _pdfSearchCompleted = false;
                                  _pdfSearchError = null;
                                }),
                                decoration: InputDecoration(
                                  hintText: 'Find in file',
                                  prefixIcon: const Icon(Icons.search),
                                  suffix:
                                      _pdfSearchCompleted &&
                                          _pdfSearchMatches.isNotEmpty
                                      ? Padding(
                                          padding: const EdgeInsets.only(
                                            left: 8,
                                            right: 12,
                                          ),
                                          child: Text(
                                            '${_pdfSelectedMatch + 1}/${_pdfSearchMatches.length}',
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        )
                                      : null,
                                  filled: true,
                                  fillColor: const Color(0xFF36373D),
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 18,
                                    vertical: 14,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(32),
                                    borderSide: BorderSide.none,
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(32),
                                    borderSide: BorderSide.none,
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(32),
                                    borderSide: BorderSide.none,
                                  ),
                                ),
                              ),
                            ),
                            if (_pdfSearchBusy)
                              const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 10),
                                child: SizedBox.square(
                                  dimension: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: _heroCyan,
                                  ),
                                ),
                              )
                            else ...[
                              IconButton(
                                tooltip: 'Previous match',
                                onPressed: _pdfSearchMatches.isEmpty
                                    ? null
                                    : () =>
                                          unawaited(_selectPdfSearchMatch(-1)),
                                icon: const Icon(Icons.keyboard_arrow_up),
                              ),
                              IconButton(
                                tooltip: 'Next match',
                                onPressed: _pdfSearchMatches.isEmpty
                                    ? null
                                    : () => unawaited(_selectPdfSearchMatch(1)),
                                icon: const Icon(Icons.keyboard_arrow_down),
                              ),
                            ],
                            IconButton(
                              tooltip: 'Close search',
                              onPressed: _closePdfTextSearch,
                              icon: const Icon(Icons.close),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildPdfLoading(PdfControllerPinch controller) {
    return Center(
      child: StreamBuilder<int>(
        stream: Stream<int>.periodic(
          const Duration(milliseconds: 120),
          (tick) => tick,
        ),
        builder: (context, snapshot) {
          final progress = controller.documentProgress;
          final isValid = progress.isFinite && progress > 0 && progress <= 1;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 220,
                child: LinearProgressIndicator(
                  value: isValid ? progress : null,
                  color: _heroCyan,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                isValid
                    ? 'Loading PDF · ${(progress * 100).round()}%'
                    : 'Loading PDF…',
                style: const TextStyle(color: Colors.white70),
              ),
            ],
          );
        },
      ),
    );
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
                  ? duration.inMilliseconds.toDouble()
                  : 1.0;
              return Stack(
                fit: StackFit.expand,
                alignment: Alignment.center,
                children: [
                  mkv.Video(
                    controller: videoController,
                    fit: _videoFill ? BoxFit.cover : BoxFit.contain,
                    controls: mkv.NoVideoControls,
                  ),
                  AnimatedOpacity(
                    opacity: _videoControlsVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 250),
                    child: SafeArea(
                      child: IgnorePointer(
                        ignoring: !_videoControlsVisible,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Align(
                              alignment: Alignment.topLeft,
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Row(
                                  children: [
                                    IconButton(
                                      onPressed: widget.onClose,
                                      icon: const Icon(Icons.arrow_back),
                                      color: Colors.white,
                                    ),
                                    Expanded(
                                      child: Text(
                                        widget.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 16,
                                        ),
                                      ),
                                    ),
                                    PopupMenuButton<String>(
                                      tooltip: 'More options',
                                      iconColor: Colors.white,
                                      onSelected: (action) async {
                                        if (action == 'info') {
                                          await _showMediaInfo();
                                        }
                                        if (action == 'delete') {
                                          await _confirmDeleteMedia();
                                        }
                                        if (action.startsWith('speed:')) {
                                          await player.setRate(
                                            double.parse(action.substring(6)),
                                          );
                                        }
                                      },
                                      itemBuilder: (context) => const [
                                        PopupMenuItem(
                                          value: 'speed:0.5',
                                          child: Text('0.5× speed'),
                                        ),
                                        PopupMenuItem(
                                          value: 'speed:0.75',
                                          child: Text('0.75× speed'),
                                        ),
                                        PopupMenuItem(
                                          value: 'speed:1',
                                          child: Text('Normal speed'),
                                        ),
                                        PopupMenuItem(
                                          value: 'speed:1.25',
                                          child: Text('1.25× speed'),
                                        ),
                                        PopupMenuItem(
                                          value: 'speed:1.5',
                                          child: Text('1.5× speed'),
                                        ),
                                        PopupMenuItem(
                                          value: 'speed:2',
                                          child: Text('2× speed'),
                                        ),
                                        PopupMenuDivider(),
                                        PopupMenuItem(
                                          value: 'info',
                                          child: ListTile(
                                            leading: Icon(Icons.info_outline),
                                            title: Text('Info'),
                                          ),
                                        ),
                                        PopupMenuItem(
                                          value: 'delete',
                                          child: ListTile(
                                            leading: Icon(Icons.delete_outline),
                                            title: Text('Delete'),
                                          ),
                                        ),
                                      ],
                                    ),
                                    IconButton(
                                      onPressed: _toggleVideoOrientation,
                                      tooltip: _videoLandscape
                                          ? 'Portrait'
                                          : 'Landscape',
                                      icon: const Icon(
                                        Icons.screen_rotation_outlined,
                                      ),
                                      color: Colors.white,
                                    ),
                                    IconButton(
                                      onPressed: () => setState(
                                        () => _videoFill = !_videoFill,
                                      ),
                                      tooltip: _videoFill
                                          ? 'Fit video'
                                          : 'Fill screen',
                                      icon: Icon(
                                        _videoFill
                                            ? Icons.fit_screen
                                            : Icons.aspect_ratio,
                                      ),
                                      color: Colors.white,
                                    ),
                                    IconButton(
                                      tooltip: 'Share',
                                      onPressed: _shareCurrentMedia,
                                      icon: const Icon(Icons.share_outlined),
                                      color: Colors.white,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    onPressed: () => player.seek(
                                      position - const Duration(seconds: 10) <
                                              Duration.zero
                                          ? Duration.zero
                                          : position -
                                                const Duration(seconds: 10),
                                    ),
                                    icon: const Icon(Icons.replay_10),
                                    color: Colors.white,
                                    iconSize: 44,
                                  ),
                                  const SizedBox(width: 26),
                                  IconButton.filled(
                                    onPressed: () {
                                      if (playing) {
                                        player.pause();
                                      } else {
                                        player.play();
                                        _scheduleVideoControlsHide();
                                      }
                                    },
                                    icon: Icon(
                                      playing ? Icons.pause : Icons.play_arrow,
                                    ),
                                    style: IconButton.styleFrom(
                                      backgroundColor: Colors.white,
                                      foregroundColor: Colors.black,
                                    ),
                                    iconSize: 50,
                                  ),
                                  const SizedBox(width: 26),
                                  IconButton(
                                    onPressed: () => player.seek(
                                      position + const Duration(seconds: 10) >
                                              duration
                                          ? duration
                                          : position +
                                                const Duration(seconds: 10),
                                    ),
                                    icon: const Icon(Icons.forward_10),
                                    color: Colors.white,
                                    iconSize: 44,
                                  ),
                                ],
                              ),
                            ),
                            Align(
                              alignment: Alignment.bottomCenter,
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(
                                  20,
                                  18,
                                  20,
                                  46,
                                ),
                                decoration: const BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      Color(0xCC000000),
                                    ],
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
                                        overlayColor: _heroCyan.withValues(
                                          alpha: 0.18,
                                        ),
                                      ),
                                      child: Slider(
                                        value: position.inMilliseconds
                                            .clamp(0, maxMilliseconds.toInt())
                                            .toDouble(),
                                        max: maxMilliseconds,
                                        onChanged: duration == Duration.zero
                                            ? null
                                            : (value) => player.seek(
                                                Duration(
                                                  milliseconds: value.round(),
                                                ),
                                              ),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          _formatPlaybackTime(position),
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 13,
                                          ),
                                        ),
                                        Text(
                                          '-${_formatPlaybackTime(duration - position)}',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 13,
                                          ),
                                        ),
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
    return LayoutBuilder(
      builder: (context, constraints) {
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
                  Center(
                    child: SizedBox.square(
                      dimension: coverSize,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0xFFD4F2E6),
                          borderRadius: BorderRadius.circular(28),
                        ),
                        child: const Icon(
                          Icons.music_note_rounded,
                          color: Color(0xFF285B4B),
                          size: 112,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 28),
                  Text(
                    widget.title,
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Audio file',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white60, fontSize: 14),
                  ),
                  const SizedBox(height: 26),
                  StreamBuilder<Duration>(
                    stream: player.positionStream,
                    initialData: Duration.zero,
                    builder: (context, snapshot) {
                      final position = snapshot.data ?? Duration.zero;
                      final duration = player.duration ?? Duration.zero;
                      final max = duration.inMilliseconds > 0
                          ? duration.inMilliseconds.toDouble()
                          : 1.0;
                      return Column(
                        children: [
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              activeTrackColor: const Color(0xFFA8DCC8),
                              inactiveTrackColor: Colors.white30,
                              thumbColor: const Color(0xFFA8DCC8),
                              overlayColor: const Color(0x33A8DCC8),
                            ),
                            child: Slider(
                              value: position.inMilliseconds
                                  .clamp(0, max.toInt())
                                  .toDouble(),
                              max: max,
                              onChanged: duration == Duration.zero
                                  ? null
                                  : (value) => player.seek(
                                      Duration(milliseconds: value.round()),
                                    ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  _formatPlaybackTime(position),
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                                Text(
                                  _formatPlaybackTime(duration),
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 16),
                  StreamBuilder<PlayerState>(
                    stream: player.playerStateStream,
                    initialData: player.playerState,
                    builder: (context, snapshot) {
                      final playing = snapshot.data?.playing ?? false;
                      return Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          IconButton(
                            tooltip: 'Shuffle',
                            onPressed: () async {
                              _shuffleEnabled = !_shuffleEnabled;
                              await player.setShuffleModeEnabled(
                                _shuffleEnabled,
                              );
                              if (mounted) setState(() {});
                            },
                            icon: const Icon(Icons.shuffle_rounded),
                            color: _shuffleEnabled
                                ? const Color(0xFFA8DCC8)
                                : Colors.white70,
                          ),
                          IconButton(
                            tooltip: 'Back 10 seconds',
                            onPressed: () =>
                                _seekAudioBy(const Duration(seconds: -10)),
                            icon: const Icon(Icons.replay_10_rounded),
                            color: Colors.white,
                            iconSize: 30,
                          ),
                          IconButton.filled(
                            onPressed: () =>
                                playing ? player.pause() : player.play(),
                            icon: Icon(
                              playing
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                            ),
                            style: IconButton.styleFrom(
                              backgroundColor: const Color(0xFFA8DCC8),
                              foregroundColor: const Color(0xFF14251E),
                              shape: const CircleBorder(),
                            ),
                            iconSize: 46,
                          ),
                          IconButton(
                            tooltip: 'Forward 10 seconds',
                            onPressed: () =>
                                _seekAudioBy(const Duration(seconds: 10)),
                            icon: const Icon(Icons.forward_10_rounded),
                            color: Colors.white,
                            iconSize: 30,
                          ),
                          IconButton(
                            tooltip: _audioLoopMode == LoopMode.one
                                ? 'Repeat off'
                                : 'Repeat track',
                            onPressed: () async {
                              _audioLoopMode = _audioLoopMode == LoopMode.off
                                  ? LoopMode.one
                                  : LoopMode.off;
                              await player.setLoopMode(_audioLoopMode);
                              if (mounted) setState(() {});
                            },
                            icon: Icon(
                              _audioLoopMode == LoopMode.one
                                  ? Icons.repeat_one_rounded
                                  : Icons.repeat_rounded,
                            ),
                            color: _audioLoopMode == LoopMode.one
                                ? const Color(0xFFA8DCC8)
                                : Colors.white70,
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  String _formatPlaybackTime(Duration duration) {
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    final hours = duration.inHours;
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}
