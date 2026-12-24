import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'video_startup_trace.dart';
import '../protocols/storage_provider.dart';
import '../protocols/smb_storage_provider.dart';

/// A short lived loopback-only HTTP server used by native media decoders.
/// Each player receives an unguessable URL and a single provider/path session.
class RemoteMediaProxy {
  RemoteMediaProxy._(this._server, this._provider, this._path, this._sizeBytes,
      this._contentType, this._token, this._videoTrace);

  final HttpServer _server;
  final StorageProvider _provider;
  final String _path;
  final int _sizeBytes;
  final String _contentType;
  final String _token;
  final VideoStartupTrace? _videoTrace;
  bool _closed = false;

  Uri get uri => Uri(scheme: 'http', host: '127.0.0.1',
      port: _server.port, path: '/stream/$_token');

  static Future<RemoteMediaProxy> start({
    required StorageProvider provider,
    required String path,
    required int sizeBytes,
    required String fileName,
    VideoStartupTrace? videoTrace,
  }) async {
    if (!provider.supportsRangeRead && !provider.supportsProgressiveRead) {
      throw UnsupportedError('${provider.label} does not support streaming reads.');
    }
    if (sizeBytes < 0) throw ArgumentError.value(sizeBytes, 'sizeBytes');
    final random = Random.secure();
    final tokenBytes = List<int>.generate(24, (_) => random.nextInt(256));
    final token = base64Url.encode(tokenBytes).replaceAll('=', '');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0,
        shared: false);
    final proxy = RemoteMediaProxy._(server, provider, path, sizeBytes,
        _mimeType(fileName), token, videoTrace);
    server.listen(proxy._handle, onError: (_) {});
    return proxy;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.bufferOutput = false;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, _contentType)
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    if (_closed || request.uri.path != '/stream/$_token') {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await response.close();
      return;
    }
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final range = _parseRange(rangeHeader, _sizeBytes);
    if (range == null && rangeHeader != null) {
      _videoTrace?.proxyRequest(
        method: request.method,
        range: rangeHeader,
        statusCode: HttpStatus.requestedRangeNotSatisfiable,
        start: 0,
        length: 0,
      );
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_sizeBytes');
      response.headers.contentLength = 0;
      await response.close();
      return;
    }
    final start = range?.$1 ?? 0;
    final end = range?.$2 ?? (_sizeBytes - 1);
    final length = _sizeBytes == 0 ? 0 : end - start + 1;
    response.statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent;
    response.headers.contentLength = length;
    if (range != null) {
      response.headers.set(HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$_sizeBytes');
    }
    final traceRequestNumber = _videoTrace?.proxyRequest(
      method: request.method,
      range: rangeHeader,
      statusCode: response.statusCode,
      start: start,
      length: length,
    ) ?? 0;
    if (request.method == 'HEAD' || length == 0) {
      if (kDebugMode && _videoTrace == null) {
        debugPrint('FileSpace media proxy ${request.method}: HTTP ${response.statusCode}');
      }
      await response.close();
      return;
    }
    if (kDebugMode && _videoTrace == null) {
      debugPrint(
        'FileSpace media proxy ${request.method}: '
        '${rangeHeader ?? 'full response'} -> HTTP ${response.statusCode}',
      );
    }

    StreamSubscription<List<int>>? subscription;
    var finished = false;
    void cancelRead() {
      if (finished) return;
      finished = true;
      if (kDebugMode) {
        debugPrint(
          'FileSpace media proxy: client disconnected; backend cancellation requested.',
        );
      }
      unawaited(subscription?.cancel());
    }

    // A failed socket write means the decoder has closed the old request,
    // usually because it is seeking. Cancel the protocol read immediately.
    unawaited(response.done.then((_) => cancelRead(), onError: (_) => cancelRead()));
    try {
      final rangeStream = _provider is SmbStorageProvider && _videoTrace != null
          ? _provider.readRangeWithTiming(
              _path,
              start,
              length,
              knownSize: _sizeBytes,
              onTiming: (stage, offset, requested, actual, elapsed) =>
                  _videoTrace.smbRead(
                    requestNumber: traceRequestNumber,
                    stage: stage,
                    offset: offset,
                    requestedLength: requested,
                    actualLength: actual,
                    elapsedMilliseconds: elapsed,
                  ),
            )
          : _provider.readRange(_path, start, length);
      subscription = rangeStream.listen(
        (chunk) {
          if (finished) return;
          try {
            response.add(chunk);
          } on SocketException {
            cancelRead();
          } on HttpException {
            cancelRead();
          }
        },
        onError: (Object error, StackTrace stack) async {
          if (finished) return;
          finished = true;
          try {
            await response.close();
          } catch (_) {}
        },
        onDone: () async {
          if (finished) return;
          finished = true;
          try {
            await response.close();
          } catch (_) {}
        },
        cancelOnError: true,
      );
    } catch (_) {
      cancelRead();
      try {
        await response.close();
      } catch (_) {}
    }
  }

  static (int, int)? _parseRange(String? header, int size) {
    if (header == null) return null;
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null || size <= 0) return null;
    final startText = match.group(1)!;
    final endText = match.group(2)!;
    int start;
    int end;
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      start = max(0, size - suffix);
      end = size - 1;
    } else {
      start = int.tryParse(startText) ?? size;
      end = endText.isEmpty ? size - 1 : int.tryParse(endText) ?? -1;
      if (start >= size || end < start) return null;
      end = min(end, size - 1);
    }
    return (start, end);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close(force: true);
  }

  static String _mimeType(String fileName) {
    return switch (p.extension(fileName).toLowerCase()) {
      '.mp4' => 'video/mp4',
      '.m4v' => 'video/x-m4v',
      '.mkv' => 'video/x-matroska',
      '.webm' => 'video/webm',
      '.mov' => 'video/quicktime',
      '.avi' => 'video/x-msvideo',
      '.mp3' => 'audio/mpeg',
      '.m4a' => 'audio/mp4',
      '.aac' => 'audio/aac',
      '.flac' => 'audio/flac',
      '.ogg' || '.oga' => 'audio/ogg',
      '.wav' => 'audio/wav',
      _ => 'application/octet-stream',
    };
  }
}
