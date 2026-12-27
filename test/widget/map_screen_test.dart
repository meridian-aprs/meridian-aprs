import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/meridian_connection.dart';
import 'package:meridian_aprs/ui/widgets/aprs_symbol_widget.dart';
import 'package:meridian_aprs/ui/widgets/station_info_sheet.dart';

import '../helpers/fake_meridian_connection.dart';
import '../helpers/map_screen_harness.dart';

void main() {
  testWidgets('"Not connected" shows until a connection is up', (tester) async {
    final h = await pumpMapScreen(tester);
    expect(find.text('Not connected').hitTestable(), findsOneWidget);

    (h.registry.byId('aprs_is')! as FakeMeridianConnection).setStatus(
      ConnectionStatus.connected,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Not connected').hitTestable(), findsNothing);
  });

  testWidgets('tapping a station opens its details', (tester) async {
    final h = await pumpMapScreen(tester);
    // The centre of the default view.
    await h.service.ingestLine('W1AW>APMDN0:!3900.00N/07700.00W>hello');
    await tester.pump(const Duration(milliseconds: 350));

    await tester.tap(
      find.descendant(
        of: find.byWidgetPredicate((w) => w is Tooltip && w.message == 'W1AW'),
        matching: find.byType(AprsSymbolWidget),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.descendant(
        of: find.byType(StationInfoSheet),
        matching: find.text('W1AW'),
      ),
      findsOneWidget,
    );
  });
}
