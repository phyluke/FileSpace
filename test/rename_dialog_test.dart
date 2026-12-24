import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:filespace/widgets/rename_dialog.dart';

void main() {
  testWidgets('Rename dialog owns its controller through the exit animation', (
    tester,
  ) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showDialog<String>(
                  context: context,
                  builder: (_) => const RenameDialog(initialName: 'old.txt'),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'new.txt');
    await tester.tap(find.text('Rename').last);
    await tester.pump();
    expect(result, 'new.txt');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
