import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:filespace/screens/home_screen.dart';
import 'package:filespace/protocols/storage_provider.dart';

class _TestStorage extends StorageProvider {
  @override
  String get id => 'test-sftp';

  @override
  String get label => 'Test SFTP';

  @override
  Future<void> connect() async {}

  @override
  Future<StorageSpace> getFreeSpace() async =>
      const StorageSpace(totalBytes: 100, freeBytes: 50);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('Home navigation selects each destination', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: HomeScreen(providers: [])));
    await tester.pumpAndSettle();

    Finder selectedDestination(String label) => find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          widget.properties.label == label &&
          widget.properties.selected == true,
    );

    expect(selectedDestination('Overview'), findsOneWidget);
    for (final destination in [
      'Explorer',
      'Dual Pane',
      'Mount',
      'Settings',
      'Overview',
    ]) {
      await tester.tap(find.text(destination).first);
      await tester.pumpAndSettle();
      expect(selectedDestination(destination), findsOneWidget);
    }
  });

  testWidgets('Operation results update overview and mount status', (tester) async {
    final storage = _TestStorage();
    await tester.pumpWidget(MaterialApp(home: HomeScreen(
      providers: [storage],
      endpointConfigs: {
        storage.id: {'protocol': 'SFTP', 'dialect': 'Auto (SMB 3.1.1 preferred)'},
      },
    )));
    await tester.pumpAndSettle();
    storage.reportOperationFailure(StateError('SFTP channel closed'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Test SFTP · Reconnecting'), findsOneWidget);
    await tester.tap(find.text('Mount').first);
    await tester.pumpAndSettle();
    expect(find.text('Reconnecting'), findsWidgets);
    expect(find.text('Auto (SMB 3.1.1 preferred)'), findsNothing);
    storage.reportOperationSuccess();
    await tester.pumpAndSettle();
    expect(find.text('Connected'), findsWidgets);
    storage.reportOperationFailure(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Operation failed'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    storage.reportOperationFailure(StateError('offline'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
