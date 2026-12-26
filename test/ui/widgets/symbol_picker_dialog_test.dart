import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/ui/widgets/symbol_picker_dialog.dart';

void main() {
  for (final (size, keyboard, scale) in const [
    (Size(412, 915), 340.0, 1.0),
    (Size(412, 915), 340.0, 2.0),
    (Size(360, 640), 280.0, 1.0),
    (Size(360, 640), 280.0, 2.0),
  ]) {
    testWidgets('fits above the keyboard: $size, font scale $scale (#152)', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearAllTestValues);

      // An overflow fails the test by itself.
      await tester.pumpWidget(
        const MaterialApp(
          home: SymbolPickerDialog(currentTable: '/', currentCode: '>'),
        ),
      );
      final cancel = tester.getRect(find.text('Cancel'));
      expect(cancel.bottom, lessThanOrEqualTo(size.height - keyboard));

      await tester.enterText(find.byType(TextField), 'no such symbol');
      await tester.pump();
      expect(find.text('No symbols found.'), findsOneWidget);
    });
  }
}
