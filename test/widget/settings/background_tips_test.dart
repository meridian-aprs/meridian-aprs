import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:meridian_aprs/screens/settings/category/beaconing_screen.dart';

void main() {
  for (final exempt in [true, false]) {
    testWidgets('battery card ${exempt ? 'hidden' : 'shown'}, tips always', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: BackgroundTips(batteryChecker: () async => exempt),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Battery optimization is on'),
        exempt ? findsNothing : findsOneWidget,
      );
      expect(find.text('Meridian stops in the background?'), findsOneWidget);
    });
  }
}
