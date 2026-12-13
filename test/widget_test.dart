import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('FileSpace HTML contains the reference layout', () async {
    final html = await File('assets/solidcx_explorer.html').readAsString();

    expect(html, contains('<title>FileSpace — File Explorer'));
    expect(html, contains('+ Add NAS'));
    expect(html, contains('All Combined Free Space (Network + Local)'));
  });
}
