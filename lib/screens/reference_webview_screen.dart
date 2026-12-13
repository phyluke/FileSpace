import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter/webview_flutter.dart';

class ReferenceWebViewScreen extends StatefulWidget {
  const ReferenceWebViewScreen({
    super.key,
    required this.onNativeCall,
    this.isPreviewOpen,
    this.onPageReady,
  });

  final Future<Object?> Function(
    String method,
    Map<String, dynamic> payload,
    void Function(double progress)? onProgress,
    void Function(Map<String, dynamic> event)? onEvent,
  ) onNativeCall;
  final bool Function()? isPreviewOpen;
  final VoidCallback? onPageReady;

  @override
  State<ReferenceWebViewScreen> createState() => ReferenceWebViewScreenState();
}

class ReferenceWebViewScreenState extends State<ReferenceWebViewScreen> {
  late final WebViewController _controller;

  Future<void> refreshAfterExternalChange() async {
    await _controller.runJavaScript(
      'window.__fileSpaceRefreshAfterExternalChange && window.__fileSpaceRefreshAfterExternalChange()',
    );
  }

  @override
  void initState() {
    super.initState();
    _controller = WebViewController();
    unawaited(_loadReferencePage());
  }

  Future<void> _loadReferencePage() async {
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.addJavaScriptChannel(
      'FileSpaceNative',
      onMessageReceived: _onMessage,
    );
    await _controller.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (request) =>
          request.url.startsWith('file:') || request.url == 'about:blank'
              ? NavigationDecision.navigate
              : NavigationDecision.prevent,
      onPageFinished: (_) => widget.onPageReady?.call(),
    ));
    final platform = _controller.platform;
    if (platform is AndroidWebViewController) {
      await platform.enableZoom(false);
      await platform.setTextZoom(100);
    }
    await _controller.loadFlutterAsset('assets/solidcx_explorer.html');
  }

  Future<void> _onMessage(JavaScriptMessage message) async {
    Map<String, dynamic>? request;
    final progressLabels = <String, String>{
      'delete': 'Deleting files…',
      'deleteBatch': 'Deleting files…',
      'transfer': 'Copying or moving files…',
      'transferBatch': 'Copying or moving files…',
      'extractZip': 'Extracting archive…',
      'compressFiles': 'Compressing files…',
    };
    var showProgress = false;
    try {
      request = jsonDecode(message.message) as Map<String, dynamic>;
      final label = progressLabels[request['method']];
      showProgress = label != null;
      if (showProgress) {
        final determinate = request['method'] == 'delete' ||
            request['method'] == 'deleteBatch' ||
            request['method'] == 'transfer' ||
            request['method'] == 'transferBatch';
        await _controller.runJavaScript(
          'window.__fileSpaceSetProgress(true, ${jsonEncode(label)}, ${determinate ? '0' : 'null'})',
        );
      }
      final result = await widget.onNativeCall(
        request['method'] as String,
        request,
        showProgress
            ? (progress) {
                unawaited(_controller.runJavaScript(
                  'window.__fileSpaceSetProgress(true, ${jsonEncode(progressLabels[request!['method']]!)}, $progress)',
                ));
              }
            : null,
        (event) {
          unawaited(_controller.runJavaScript(
            'window.__fileSpaceNativeEvent && window.__fileSpaceNativeEvent(${jsonEncode(event)})',
          ));
        },
      );
      await _respond(request['id'], true, result);
    } catch (error) {
      await _respond(request?['id'], false, null, error.toString());
    } finally {
      if (showProgress) {
        await _controller.runJavaScript(
          'window.__fileSpaceSetProgress(false)',
        );
      }
    }
  }

  Future<void> _respond(Object? id, bool ok, Object? result,
      [String? error]) async {
    if (id == null) return;
    final response = jsonEncode({'id': id, 'ok': ok, 'result': result, 'error': error});
    final literal = jsonEncode(response);
    await _controller.runJavaScript('window.__fileSpaceResolve($literal)');
  }

  Future<void> _handleBack() async {
    if (widget.isPreviewOpen?.call() == true) return;
    try {
      final handled = await _controller.runJavaScriptReturningResult(
          '!!(window.__fileSpaceHandleBack && window.__fileSpaceHandleBack())');
      if (handled.toString() == 'false' && mounted) SystemNavigator.pop();
    } catch (_) {
      if (mounted) SystemNavigator.pop();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) unawaited(_handleBack());
        },
        child: SafeArea(
          child: WebViewWidget(controller: _controller),
        ),
      );
}
