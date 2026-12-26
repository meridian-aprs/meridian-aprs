import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/screens/settings/advanced_mode_controller.dart';
import 'package:meridian_aprs/screens/settings_screen.dart';
import 'package:meridian_aprs/services/beaconing_service.dart';
import 'package:meridian_aprs/services/station_settings_service.dart';
import 'package:meridian_aprs/services/tx_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_geolocator_adapter.dart';
import '../../helpers/fake_secure_credential_store.dart';

void main() {
  Future<void> pump(WidgetTester tester, {required double width}) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'user_callsign': 'W1ABC',
      'user_is_licensed': true,
    });
    final settings = StationSettingsService(
      await SharedPreferences.getInstance(),
      store: FakeSecureCredentialStore(),
    );
    final beaconing = BeaconingService(
      settings,
      TxService(ConnectionRegistry(), settings),
      geo: FakeGeolocatorAdapter(),
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<StationSettingsService>.value(value: settings),
          ChangeNotifierProvider<BeaconingService>.value(value: beaconing),
          ChangeNotifierProvider<AdvancedModeController>.value(
            value: await AdvancedModeController.create(),
          ),
        ],
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
  }

  testWidgets('from 840 px: list and content side by side', (tester) async {
    await pump(tester, width: 840);
    expect(find.text('Callsign'), findsOneWidget); // My Station is selected.

    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('Advanced User Mode'), findsOneWidget);
    expect(find.text('My Station'), findsOneWidget); // The list stays.
  });

  testWidgets('below 840 px: a category opens as its own page', (tester) async {
    await pump(tester, width: 839);
    expect(find.text('Callsign'), findsNothing);

    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('Advanced User Mode'), findsOneWidget);
    expect(find.text('My Station'), findsNothing);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('My Station'), findsOneWidget);
  });

  testWidgets('advanced mode reveals its settings and marks the list', (
    tester,
  ) async {
    await pump(tester, width: 1000);
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('BLE Diagnostics'), findsNothing);
    expect(find.text('On'), findsNothing);

    await tester.tap(find.text('Advanced User Mode'));
    await tester.pumpAndSettle();
    expect(find.text('BLE Diagnostics'), findsOneWidget);
    expect(find.text('On'), findsOneWidget);
  });
}
