import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/ble_connection.dart';
import 'package:meridian_aprs/core/transport/ble_constants.dart';
import 'package:meridian_aprs/ui/widgets/ble_pairing_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_kiss_tnc_transport.dart';

void main() {
  late FakeKissTncTransport transport;
  late BleConnection conn;
  late List<String> classic;
  late List<bool> finished;

  Future<void> pump(WidgetTester tester, {bool stale = true}) async {
    SharedPreferences.setMockInitialValues({});
    classic = [];
    finished = [];
    transport = FakeKissTncTransport();
    conn = BleConnection()..transportFactory = (_) => transport;
    if (stale) {
      transport.connectError = const BleStalePairingException('link dropped');
      try {
        await conn.connectToDevice('AA:BB', deviceName: 'UV-PRO');
      } on BleStalePairingException catch (_) {}
      transport.connectError = null;
    }
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BlePairingNotice(
            connection: conn,
            onUseClassic: (d) => classic.add(d.id),
            onRepairFinished: finished.add,
          ),
        ),
      ),
    );
  }

  final title = find.text("Pairing with UV-PRO isn't working");
  final pairAgain = find.text('Pair Again');

  // Tearing down a connection needs real time to pass.
  Future<void> tapPairAgain(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.tap(pairAgain);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pumpAndSettle();
  }

  testWidgets('shows nothing without a stale pairing', (tester) async {
    await pump(tester, stale: false);
    expect(find.byType(Card), findsNothing);
  });

  testWidgets('offers Classic Bluetooth', (tester) async {
    await pump(tester);
    expect(title, findsOneWidget);
    await tester.tap(find.text('Use Classic Bluetooth'));
    expect(classic, ['AA:BB']);
  });

  testWidgets('pairing again connects and hides the notice', (tester) async {
    await pump(tester);
    conn.forgetPairing = (_) async => true;
    await tapPairAgain(tester);
    expect(finished, [true]);
    expect(conn.isConnected, isTrue);
    expect(title, findsNothing);
  });

  testWidgets('reports a new pairing that fails', (tester) async {
    await pump(tester);
    conn.forgetPairing = (_) async => true;
    transport.connectThrows = true;
    await tapPairAgain(tester);
    expect(finished, [false]);
  });

  testWidgets('points to Bluetooth settings if the pairing stays', (
    tester,
  ) async {
    await pump(tester);
    conn.forgetPairing = (_) async => false;
    await tapPairAgain(tester);
    expect(find.textContaining('Forget UV-PRO in your'), findsOneWidget);
    expect(finished, isEmpty);
  });

  testWidgets('offers only pairing to a TNC that was never paired', (
    tester,
  ) async {
    await pump(tester, stale: false);
    transport.sendError = const BlePairingNeededException('link dropped');
    conn.forgetPairing = (_) async => true;
    await tester.runAsync(() async {
      await conn.connectToDevice('AA:BB', deviceName: 'UV-PRO');
      try {
        await conn.sendLine('W1AW>APMDN0:>Test');
      } on BlePairingNeededException catch (_) {}
    });
    await tester.pump();
    expect(find.text('UV-PRO may need pairing'), findsOneWidget);
    expect(find.textContaining('pairing mode'), findsOneWidget);
    expect(find.text('Use Classic Bluetooth'), findsNothing);

    await tester.runAsync(() async {
      await tester.tap(find.text('Pair'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pumpAndSettle();
    expect(finished, [true]);
    expect(find.byType(Card), findsNothing);
  });

  testWidgets('only Android offers pairing again', (tester) async {
    await pump(tester);
    expect(find.textContaining('Forget UV-PRO in your'), findsOneWidget);
    expect(pairAgain, findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
