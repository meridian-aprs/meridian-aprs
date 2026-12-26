import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/ble_connection_impl.dart';
import 'package:meridian_aprs/core/transport/ble_constants.dart';

import '../helpers/fake_kiss_tnc_transport.dart';
import '../helpers/map_screen_harness.dart';

void main() {
  late FakeKissTncTransport transport;
  late BleConnection conn;

  final hint = find.textContaining('UV-PRO may need pairing');
  final pair = find.widgetWithText(TextButton, 'Pair');

  // One banner leaves before the next one enters. A banner changed during [run]
  // finishes leaving in real time.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  // Tearing down a connection needs real time to pass.
  Future<void> run(WidgetTester tester, Future<void> Function() body) async {
    await tester.runAsync(() async {
      await body();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await settle(tester);
  }

  Future<void> send() async {
    try {
      await conn.sendLine('W1AW>APMDN0:>Test');
    } on BlePairingNeededException catch (_) {}
  }

  /// Shows the map with a connected TNC that refused its first transmission.
  Future<void> pumpRefused(WidgetTester tester) async {
    transport = FakeKissTncTransport();
    conn = BleConnection()
      ..transportFactory = ((_) => transport)
      ..forgetPairing = (_) async => true;
    await pumpMapScreen(tester, ble: conn);
    await run(tester, () async {
      await conn.connectToDevice('AA:BB', deviceName: 'UV-PRO');
      transport.sendError = const BlePairingNeededException('link dropped');
      await send();
    });
  }

  testWidgets('stays through a reconnect, until sending works', (tester) async {
    await pumpRefused(tester);
    expect(hint, findsOneWidget);

    await run(tester, conn.doAttemptReconnect);
    expect(conn.isConnected, isTrue);
    expect(hint, findsOneWidget);

    transport.sendError = null;
    await run(tester, send);
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('stays away once dismissed', (tester) async {
    await pumpRefused(tester);
    await tester.tap(find.text('Dismiss'));
    await settle(tester);
    expect(hint, findsNothing);

    await run(tester, send);
    expect(hint, findsNothing);
  });

  testWidgets('goes away when the user disconnects', (tester) async {
    await pumpRefused(tester);
    await run(tester, conn.disconnect);
    expect(hint, findsNothing);
  });

  testWidgets('Pair pairs and connects', (tester) async {
    await pumpRefused(tester);
    await run(tester, () => tester.tap(pair));
    expect(conn.isConnected, isTrue);
    expect(conn.pairingIssue, isNull);
    expect(hint, findsNothing);
    expect(find.text('UV-PRO is connected'), findsOneWidget);
  });

  testWidgets('offers Pair again when pairing fails', (tester) async {
    await pumpRefused(tester);
    transport.connectThrows = true;
    await run(tester, () => tester.tap(pair));
    expect(find.textContaining("Pairing didn't finish"), findsOneWidget);
    expect(pair, findsOneWidget);

    transport.connectThrows = false;
    await run(tester, () => tester.tap(pair));
    expect(conn.isConnected, isTrue);
    expect(hint, findsNothing);
  });

  testWidgets('leaves a stale pairing to the Connection screen', (
    tester,
  ) async {
    transport = FakeKissTncTransport()
      ..connectError = const BleStalePairingException('link dropped');
    conn = BleConnection()..transportFactory = (_) => transport;
    await pumpMapScreen(tester, ble: conn);
    await run(tester, () async {
      try {
        await conn.connectToDevice('AA:BB', deviceName: 'UV-PRO');
      } on BleStalePairingException catch (_) {}
    });
    expect(conn.pairingIssue, isNotNull);
    expect(pair, findsNothing);
  });
}
