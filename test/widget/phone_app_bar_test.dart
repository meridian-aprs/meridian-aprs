import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:meridian_aprs/screens/connection_screen.dart';
import 'package:meridian_aprs/screens/packet_log_screen.dart';
import 'package:meridian_aprs/ui/widgets/meridian_status_pill.dart';

import '../helpers/map_screen_harness.dart';

void main() {
  final settings = find.byTooltip('Settings');
  final status = find.descendant(
    of: find.byType(AppBar),
    matching: find.byType(MeridianStatusPill),
  );

  Future<void> open(WidgetTester tester, String tab) async {
    await tester.tap(
      find.ancestor(
        of: find.text(tab),
        matching: find.byType(NavigationDestination),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  for (final tab in ['Log', 'Stations', 'Messages']) {
    testWidgets('$tab has the status and Settings', (tester) async {
      await pumpMapScreen(tester);
      // A small phone. Anything that doesn't fit fails the test.
      tester.view.physicalSize = const Size(320, 640);
      await open(tester, tab);
      expect(settings.hitTestable(), findsOneWidget);

      await tester.tap(status);
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(ConnectionScreen).hitTestable(), findsOneWidget);
    });
  }

  testWidgets('Connection has Settings, but no second status', (tester) async {
    await pumpMapScreen(tester);
    await open(tester, 'Connection');
    expect(settings.hitTestable(), findsOneWidget);
    expect(status, findsNothing);
  });

  for (final textScale in [1.0, 1.3]) {
    testWidgets('nothing moves between tabs at ${textScale}x text', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = textScale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpMapScreen(tester);
      final settingsAt = tester.getRect(settings);
      final statusAt = tester.getRect(status);

      for (final (tab, title) in [
        ('Log', 'Packet Log'),
        ('Stations', 'Stations'),
        ('Messages', 'Messages'),
        ('Connection', 'Connection'),
      ]) {
        await open(tester, tab);
        expect(tester.getRect(settings), settingsAt, reason: tab);
        final titleText = find.descendant(
          of: find.byType(AppBar),
          matching: find.text(title),
        );
        expect(
          tester.getCenter(titleText).dy,
          settingsAt.center.dy,
          reason: tab,
        );
        if (tab == 'Connection') continue;
        expect(tester.getRect(status).top, statusAt.top, reason: tab);
      }
    });
  }

  testWidgets('Stations has search next to Settings', (tester) async {
    await pumpMapScreen(tester);
    await open(tester, 'Stations');
    final search = tester.getRect(find.byTooltip('Search stations'));
    expect(search.left, greaterThanOrEqualTo(tester.getRect(status).right));
    expect(search.right, lessThanOrEqualTo(tester.getRect(settings).left));
  });

  testWidgets('wider layouts do not repeat them', (tester) async {
    await pumpMapScreen(tester);
    tester.view.physicalSize = const Size(800, 1000);
    await tester.pump(const Duration(seconds: 1));
    // The rail hides its labels at this width.
    tester
        .widget<NavigationRail>(find.byType(NavigationRail))
        .onDestinationSelected!(1);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PacketLogScreen).hitTestable(), findsOneWidget);
    expect(status, findsOneWidget);
    expect(find.widgetWithIcon(AppBar, Symbols.settings), findsOneWidget);
  });
}
