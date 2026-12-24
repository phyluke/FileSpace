import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Per-open diagnostics for measuring SMB video tap-to-first-frame latency.
/// Output is debug-only and intentionally excludes endpoint credentials.
class VideoStartupTrace {
  VideoStartupTrace({required this.fileSizeBytes, required this.endpointId})
    : _watch = Stopwatch()..start() {
    _log('T0 tap endpoint=$endpointId size=$fileSizeBytes');
  }

  final int fileSizeBytes;
  final String endpointId;
  final Stopwatch _watch;
  int _proxyRequests = 0;
  bool _firstFrameRendered = false;
  bool _sawTailRange = false;
  bool _firstPlayingLogged = false;

  int get elapsedMilliseconds => _watch.elapsedMilliseconds;

  void log(String message) => _log(message);

  int proxyRequest({
    required String method,
    required String? range,
    required int statusCode,
    required int start,
    required int length,
  }) {
    _proxyRequests++;
    final tailThreshold = math.max(0, fileSizeBytes - 1024 * 1024);
    final isTailRange = fileSizeBytes > 0 && start >= tailThreshold;
    if (isTailRange && start > 0) _sawTailRange = true;
    _log(
      'T2 request=$_proxyRequests $method range=${range ?? '-'} '
      'status=$statusCode offset=$start length=$length'
      '${isTailRange && start > 0 ? ' tail-range=true' : ''}'
      '${_firstFrameRendered ? ' after-first-frame=true' : ''}',
    );
    return _proxyRequests;
  }

  void smbRead({
    required int requestNumber,
    required String stage,
    required int offset,
    required int requestedLength,
    required int actualLength,
    required int elapsedMilliseconds,
  }) {
    _log(
      'T3 SMB request=$requestNumber $stage offset=$offset requested=$requestedLength '
      'actual=$actualLength readElapsed=${elapsedMilliseconds}ms',
    );
  }

  void firstFrameRendered() {
    if (_firstFrameRendered) return;
    _firstFrameRendered = true;
    _log(
      'T4 first-frame-rendered requestsBeforeFrame=$_proxyRequests '
      'tailRangeBeforeFrame=$_sawTailRange total=${_watch.elapsedMilliseconds}ms',
    );
  }

  void firstPlayingTransition() {
    if (_firstPlayingLogged) return;
    _firstPlayingLogged = true;
    _log('media_kit playing=true elapsed=${_watch.elapsedMilliseconds}ms');
  }

  void _log(String message) {
    if (kDebugMode) {
      debugPrint('FileSpace video startup [$endpointId] +${_watch.elapsedMilliseconds}ms $message');
    }
  }
}
