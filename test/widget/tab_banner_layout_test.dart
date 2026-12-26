import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/meridian_connection.dart';

import '../helpers/fake_meridian_connection.dart';
import '../helpers/map_screen_harness.dart';

void main() {
  const statusBar = 50.0;

  for (final tab in ['Log', 'Stations', 'Messages', 'Connection']) {
    testWidgets('$tab leaves no gap below a banner', (tester) async {
      tester.view.padding = const FakeViewPadding(top: statusBar);
      final ble = FakeMeridianConnection(
        id: 'ble_tnc',
        displayName: 'BLE TNC',
        type: ConnectionType.bleTnc,
      );
      await pumpMapScreen(tester, ble: ble);
      await tester.tap(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.text(tab),
        ),
      );
      await tester.pump(const Duration(seconds: 1));

      // The toolbar of the tab's own app bar. The layout's comes after it.
      final toolbar = find.byType(NavigationToolbar).first;
      expect(tester.getTopLeft(toolbar).dy, statusBar);

      ble.setStatus(ConnectionStatus.connected);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }
      final banner = tester.getRect(find.byType(MaterialBanner));
      expect(tester.getTopLeft(toolbar).dy, banner.bottom);
      expect(
        tester.getTopLeft(find.textContaining('TNC connected')).dy,
        greaterThan(statusBar),
      );
    });
  }
}
