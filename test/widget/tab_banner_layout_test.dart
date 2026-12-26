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

  testWidgets('the status bar area matches the app bar of its tab', (
    tester,
  ) async {
    final h = await pumpMapScreen(tester);
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        await h.service.ingestLine(
          'W1A${String.fromCharCode(65 + i % 26)}>'
          'APMDN0:>hello $i',
        );
      }
    });

    /// The colors of the app bars on [tab], which should all be the same.
    Future<Set<Color?>> colorsOn(String tab, {bool scroll = false}) async {
      await tester.tap(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.text(tab),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      if (scroll) {
        await tester.drag(find.byType(ListView).last, const Offset(0, -300));
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pump(const Duration(seconds: 1));
      return {
        for (final bar in find.byType(AppBar).evaluate())
          tester
              .widget<Material>(
                find
                    .descendant(
                      of: find.byWidget(bar.widget),
                      matching: find.byType(Material),
                    )
                    .first,
              )
              .color,
      };
    }

    final plain = await colorsOn('Log');
    expect(plain, hasLength(1));
    final scrolled = await colorsOn('Log', scroll: true);
    expect(scrolled, hasLength(1));
    expect(scrolled, isNot(plain));

    expect(await colorsOn('Messages'), plain);
    expect(await colorsOn('Map'), plain);
    expect(await colorsOn('Log'), scrolled);
  });
}
