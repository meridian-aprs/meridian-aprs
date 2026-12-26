import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/screens/connection_screen.dart';
import 'package:meridian_aprs/services/station_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_meridian_connection.dart';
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
}
