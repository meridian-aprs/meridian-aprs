import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/aprs_is_connection.dart';
import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/core/transport/aprs_is_transport.dart';
import 'package:meridian_aprs/screens/connection_screen.dart';
import 'package:meridian_aprs/screens/onboarding/pages/connection_page.dart';
import 'package:meridian_aprs/services/station_service.dart';
import 'package:meridian_aprs/services/station_settings_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_meridian_connection.dart';
import '../helpers/fake_secure_credential_store.dart';
import '../helpers/test_database.dart';

void main() {
  FakeMeridianConnection conn(
    String name,
    ConnectionType type, {
    bool available = true,
  }) => FakeMeridianConnection(
    id: type.name,
    displayName: name,
    type: type,
    available: available,
  );

  Future<void> pump(
    WidgetTester tester,
    List<FakeMeridianConnection> connections,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final db = buildTestDatabase();
    final service = StationService(
      stationDao: db.stationDao,
      packetDao: db.packetDao,
    );
    addTearDown(() async {
      await service.stop();
      await db.close();
    });
    final registry = ConnectionRegistry();
    connections.forEach(registry.register);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<StationService>.value(value: service),
          ChangeNotifierProvider<ConnectionRegistry>.value(value: registry),
        ],
        child: const MaterialApp(home: ConnectionScreen()),
      ),
    );
  }

  final tabs = find.byType(SegmentedButton<int>);
  Finder tab(String label) =>
      find.descendant(of: tabs, matching: find.text(label));

  testWidgets('one tab per available connection, Bluetooth merged', (
    tester,
  ) async {
    await pump(tester, [
      conn('APRS-IS', ConnectionType.aprsIs),
      conn('BLE TNC', ConnectionType.bleTnc),
      conn('Classic BT', ConnectionType.classicBtTnc),
      conn('Serial TNC', ConnectionType.serialTnc, available: false),
    ]);
    final button = tester.widget<SegmentedButton<int>>(tabs);
    expect(button.segments, hasLength(2));
    expect(tab('APRS-IS'), findsOneWidget);
    expect(tab('Bluetooth'), findsOneWidget);
  });

  testWidgets('selecting a tab shows that connection', (tester) async {
    await pump(tester, [
      conn('APRS-IS', ConnectionType.aprsIs),
      conn('Serial TNC', ConnectionType.serialTnc),
    ]);
    // Its tab label, plus the content that the screen shows for a fake.
    expect(find.text('APRS-IS'), findsNWidgets(2));
    expect(find.text('Serial TNC'), findsOneWidget);

    await tester.tap(tab('Serial TNC'));
    await tester.pumpAndSettle();
    expect(find.text('APRS-IS'), findsOneWidget);
    expect(find.text('Serial TNC'), findsNWidgets(2));
  });

  testWidgets('a live connection gets a card that can disconnect it', (
    tester,
  ) async {
    final aprsIs = conn('APRS-IS', ConnectionType.aprsIs);
    await pump(tester, [aprsIs, conn('Serial TNC', ConnectionType.serialTnc)]);
    expect(find.text('ACTIVE CONNECTIONS'), findsNothing);

    aprsIs.setStatus(ConnectionStatus.connected);
    await tester.pumpAndSettle();
    expect(find.text('ACTIVE CONNECTIONS'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('0 packets received'), findsOneWidget);

    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    expect(aprsIs.status, ConnectionStatus.disconnected);
    expect(find.text('ACTIVE CONNECTIONS'), findsNothing);
  });

  testWidgets('says why a login fails', (tester) async {
    SharedPreferences.setMockInitialValues({
      'user_callsign': 'W1AW',
      'user_is_licensed': true,
    });
    final settings = StationSettingsService(
      await SharedPreferences.getInstance(),
      store: FakeSecureCredentialStore(),
    );
    final transport = _LoginTransport();
    final aprsIs = AprsIsConnection(
      transport,
      credentials: settings.credentials,
    );
    final registry = ConnectionRegistry()..register(aprsIs);
    final db = buildTestDatabase();
    final service = StationService(
      stationDao: db.stationDao,
      packetDao: db.packetDao,
    );
    addTearDown(() async {
      await service.stop();
      await db.close();
    });
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<StationService>.value(value: service),
          ChangeNotifierProvider<ConnectionRegistry>.value(value: registry),
          ChangeNotifierProvider<StationSettingsService>.value(value: settings),
        ],
        child: const MaterialApp(home: ConnectionScreen()),
      ),
    );
    unawaited(aprsIs.connect());
    await tester.pump();
    transport.lineController.add('# logresp W1AW unverified, server T2TEST');
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('No passcode is saved'), findsOneWidget);

    await settings.setPasscode('12345');
    await tester.pump();
    expect(find.textContaining('did not accept your passcode'), findsOneWidget);

    unawaited(aprsIs.recycle());
    await tester.pump();
    transport.lineController.add('# Login by user not allowed');
    await tester.pump();
    await tester.pump();
    expect(find.text('Login failed'), findsOneWidget);
    expect(find.textContaining('server refused the login'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    unawaited(aprsIs.disconnect());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('APRS-IS needs a license and a valid callsign', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = StationSettingsService(
      await SharedPreferences.getInstance(),
      store: FakeSecureCredentialStore(),
    );
    final aprsIs = AprsIsConnection(
      _LoginTransport(),
      credentials: settings.credentials,
    );
    settings.addListener(() => aprsIs.setCredentials(settings.credentials));
    final registry = ConnectionRegistry()..register(aprsIs);
    final db = buildTestDatabase();
    final service = StationService(
      stationDao: db.stationDao,
      packetDao: db.packetDao,
    );
    addTearDown(() async {
      await service.stop();
      await db.close();
    });
    Future<void> show(Widget screen) => tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<StationService>.value(value: service),
          ChangeNotifierProvider<ConnectionRegistry>.value(value: registry),
          ChangeNotifierProvider<StationSettingsService>.value(value: settings),
        ],
        child: MaterialApp(home: screen),
      ),
    );
    bool canConnect() =>
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Connect APRS-IS'),
            )
            .onPressed !=
        null;

    await show(const ConnectionScreen());
    expect(find.textContaining('for licensed amateur'), findsOneWidget);
    expect(canConnect(), isFalse);

    await settings.setIsLicensed(true);
    await settings.setCallsign('N0CALL');
    await tester.pump();
    expect(find.textContaining('needs a valid callsign'), findsOneWidget);
    expect(canConnect(), isFalse);

    await settings.setCallsign('2E0ABC');
    await tester.pump();
    expect(find.textContaining('needs a valid callsign'), findsNothing);
    expect(canConnect(), isTrue);

    // The same during setup.
    await show(
      Scaffold(
        body: ConnectionPage(
          onNext: () {},
          onBack: () {},
          onConnectionResult: (_) {},
        ),
      ),
    );
    const blocked = 'For licensed operators with a callsign.';
    expect(find.text(blocked), findsNothing);
    await settings.setIsLicensed(false);
    await tester.pump();
    expect(find.text(blocked), findsOneWidget);
    await tester.tap(find.text('APRS-IS'));
    await tester.pump();
    expect(aprsIs.status, ConnectionStatus.disconnected);
  });
}

class _LoginTransport extends AprsIsTransport {
  _LoginTransport() : super(host: 'fake.host', port: 0, loginLine: '');

  final lineController = StreamController<String>.broadcast();
  final _states = StreamController<ConnectionStatus>.broadcast();

  @override
  ConnectionStatus currentStatus = ConnectionStatus.disconnected;

  @override
  Stream<String> get lines => lineController.stream;

  @override
  Stream<ConnectionStatus> get connectionState => _states.stream;

  @override
  Future<void> connect() async =>
      _states.add(currentStatus = ConnectionStatus.connected);

  @override
  Future<void> disconnect() async =>
      _states.add(currentStatus = ConnectionStatus.disconnected);

  @override
  Future<void> forceReset() => disconnect();

  @override
  Future<void> dispose() => disconnect();

  @override
  void sendLine(String line) {}
}
