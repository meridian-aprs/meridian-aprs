import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/ui/widgets/message_actions.dart';

void main() {
  Future<void> pump(
    WidgetTester tester, {
    VoidCallback? onCancel,
    VoidCallback? onResend,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: MessageActions(
            onCancel: onCancel,
            onResend: onResend,
            child: const Text('bubble'),
          ),
        ),
      ),
    ),
  );

  testWidgets('long press offers only the given action and runs it', (
    tester,
  ) async {
    var resent = 0;
    await pump(tester, onResend: () => resent++);
    await tester.longPress(find.text('bubble'));
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsNothing);

    await tester.tap(find.text('Resend'));
    await tester.pumpAndSettle();
    expect(resent, 1);
  });

  testWidgets('no menu without an action', (tester) async {
    await pump(tester);
    await tester.longPress(find.text('bubble'));
    await tester.pumpAndSettle();
    expect(find.byType(PopupMenuItem<VoidCallback>), findsNothing);
  });
}
