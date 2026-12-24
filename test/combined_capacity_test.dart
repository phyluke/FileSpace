import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:filespace/protocols/storage_provider.dart';
import 'package:filespace/screens/home_screen.dart';

class _TestStorage extends StorageProvider {
  _TestStorage(this.id, this.label, {this.space, this.offline = false});

  @override
  final String id;
  @override
  final String label;
  final StorageSpace? space;
  final bool offline;

  @override
  Future<void> connect() async {
    if (offline) throw StateError('Offline');
  }

  @override
  Future<StorageSpace> getFreeSpace() async =>
      space ?? const StorageSpace(totalBytes: 0, freeBytes: 0);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PendingStorage extends _TestStorage {
  _PendingStorage() : super('nas-pending', 'Pending NAS');

  final ready = Completer<void>();

  @override
  Future<void> connect() async {
    await ready.future;
    throw StateError('Offline');
  }
}

void main() {
  testWidgets('Shows checking status until a storage responds', (tester) async {
    final nas = _PendingStorage();
    await tester.pumpWidget(MaterialApp(home: HomeScreen(providers: [nas])));
    await tester.pump();
    expect(find.textContaining('Pending NAS · Checking'), findsOneWidget);
    nas.ready.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Pending NAS · Connection unavailable'), findsOneWidget);
  });

  testWidgets('Combined capacity excludes unavailable storage and names it', (
    tester,
  ) async {
    const gb = 1024 * 1024 * 1024;
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          providers: [
            _TestStorage(
              'local-internal',
              'Local',
              space: const StorageSpace(
                totalBytes: 100 * gb,
                freeBytes: 40 * gb,
              ),
            ),
            _TestStorage(
              'nas-online',
              'Online NAS',
              space: const StorageSpace(
                totalBytes: 200 * gb,
                freeBytes: 80 * gb,
              ),
            ),
            _TestStorage('nas-offline', 'Offline NAS', offline: true),
            _TestStorage('nas-unknown', 'Unknown NAS'),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Totals include available storage only.'), findsOneWidget);
    expect(find.textContaining('Offline NAS'), findsWidgets);
    expect(find.textContaining('Connection unavailable'), findsOneWidget);
    expect(find.textContaining('Capacity unavailable'), findsOneWidget);
    expect(find.textContaining('120.00 Gb'), findsOneWidget);
    expect(find.textContaining('300.00 Gb'), findsOneWidget);
    expect(find.byTooltip('Local · Available'), findsOneWidget);
    expect(find.byTooltip('Online NAS · Available'), findsOneWidget);
    expect(find.byTooltip('Offline NAS · Unavailable'), findsOneWidget);
    expect(find.byTooltip('Unknown NAS · Unavailable'), findsOneWidget);
    expect(find.byTooltip('Network · Partially available'), findsOneWidget);
    expect(find.byTooltip('All Combined · Partially available'), findsOneWidget);
  });
}

