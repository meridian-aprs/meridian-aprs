import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/meridian_connection.dart';
import 'package:meridian_aprs/services/beaconing_service.dart';
import 'package:meridian_aprs/ui/widgets/beacon_fab.dart';
import 'package:meridian_aprs/ui/widgets/station_info_sheet.dart';

import '../helpers/fake_meridian_connection.dart';
import '../helpers/map_screen_harness.dart';

/// What a screen reader is told about the app's own controls (#61).
void main() {
  for (final tab in ['Map', 'Log', 'Stations', 'Messages', 'Connection']) {
    testWidgets('everything that can be tapped on $tab has a label', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final h = await pumpMapScreen(tester);
      await h.service.ingestLine('W1AW>APMDN0:!3900.00N/07700.00W>hello');
      await tester.tap(
        find.ancestor(
          of: find.text(tab),
          matching: find.byType(NavigationDestination),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      semantics.dispose();
    });
  }

  testWidgets('map markers say what they are and can be opened', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final h = await pumpMapScreen(tester);
    await h.service.ingestLine('W1AW>APMDN0:!3900.00N/07700.00W>hello');
    await tester.pump(const Duration(milliseconds: 350));

    final marker = find.semantics.byLabel('W1AW, Car');
    expect(marker, findsOne);
    tester.semantics.tap(marker);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(StationInfoSheet), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a cluster says how many stations it has', (tester) async {
    final semantics = tester.ensureSemantics();
    final h = await pumpMapScreen(tester);
    await h.service.ingestLine('W1AW>APMDN0:!3900.00N/07700.00W>a');
    await h.service.ingestLine('W2AW>APMDN0:!3900.00N/07700.00W>b');
    await tester.pump(const Duration(milliseconds: 350));

    final cluster = find.semantics.byLabel('2 stations');
    expect(cluster, findsOne);
    tester.semantics.tap(cluster);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('W2AW'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('the connection status is said once', (tester) async {
    final semantics = tester.ensureSemantics();
    final h = await pumpMapScreen(tester);
    (h.registry.byId('aprs_is')! as FakeMeridianConnection).setStatus(
      ConnectionStatus.connected,
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.semantics.byLabel('Connection status: Connected'), findsOne);
    // The navigation icon only shows it as a color.
    expect(find.semantics.byLabel(RegExp(r'^Connected\nConnection')), findsOne);
    semantics.dispose();
  });

  testWidgets('the beacon button says what a tap does', (tester) async {
    final semantics = tester.ensureSemantics();
    var taps = 0;
    Future<void> pump(BeaconMode mode, {bool active = false}) =>
        tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BeaconFAB(
                isBeaconing: active,
                mode: mode,
                noBeaconTarget: true,
                lastBeaconAt: DateTime.now().subtract(
                  const Duration(minutes: 5),
                ),
                onTap: () async => taps++,
              ),
            ),
          ),
        );

    SemanticsNode button() =>
        tester.getSemantics(find.byType(FloatingActionButton));

    await pump(BeaconMode.manual);
    expect(button().label, 'Send beacon');
    expect(button().value, 'Last beacon 5m ago');
    tester.semantics.tap(find.semantics.byLabel('Send beacon'));
    await tester.pumpAndSettle();
    expect(taps, 1);

    await pump(BeaconMode.auto);
    expect(button().label, 'Start beaconing');
    await pump(BeaconMode.auto, active: true);
    expect(button().label, 'Stop beaconing');
    expect(button().value, startsWith('Not sending'));
    semantics.dispose();
  });
}
