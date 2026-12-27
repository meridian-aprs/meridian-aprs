import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/ui/utils/confirm_dialog.dart';

void main() {
  for (final (platform, cupertino) in [
    (TargetPlatform.android, findsNothing),
    (TargetPlatform.iOS, findsOneWidget),
  ]) {
    testWidgets('asks in the style of ${platform.name}', (tester) async {
      final answers = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: platform),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => answers.add(
                await confirmDestructive(
                  context,
                  title: 'Delete it?',
                  message: 'It will be gone.',
                  action: 'Delete',
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );

      for (final answer in ['Delete', 'Cancel']) {
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(find.text('Delete it?'), findsOneWidget);
        expect(find.byType(CupertinoAlertDialog), cupertino);
        await tester.tap(find.text(answer));
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(answers, [true, false, false]);
    });
  }
}
