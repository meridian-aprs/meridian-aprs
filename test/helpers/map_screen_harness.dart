import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/map/base_map.dart';
import 'package:meridian_aprs/map/offline_areas.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:meridian_aprs/screens/map_screen.dart';
import 'package:meridian_aprs/services/background_service_manager.dart';
import 'package:meridian_aprs/services/beaconing_service.dart';
import 'package:meridian_aprs/services/bulletin_service.dart';
import 'package:meridian_aprs/services/bulletin_subscription_service.dart';
import 'package:meridian_aprs/services/group_subscription_service.dart';
import 'package:meridian_aprs/services/message_service.dart';
import 'package:meridian_aprs/services/messaging_settings_service.dart';
import 'package:meridian_aprs/services/station_service.dart';
import 'package:meridian_aprs/services/station_settings_service.dart';
import 'package:meridian_aprs/services/tx_service.dart';
import 'package:meridian_aprs/theme/theme_controller.dart';

import 'fake_meridian_connection.dart';
import 'fake_secure_credential_store.dart';
import 'test_database.dart';

/// Shows [MapScreen] at phone size, with one disconnected APRS-IS connection
/// (`aprs_is`, a [FakeMeridianConnection]) registered, and [ble] if given.
Future<({StationService service, ConnectionRegistry registry})> pumpMapScreen(
  WidgetTester tester, {
  MeridianConnection? ble,
  OpenFreeMap? map,
  OfflineAreas? offlineAreas,
}) async {
  // Below 600 px, so that MobileScaffold is selected.
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  BaseMap.debugOverlaysOnly = true;
  addTearDown(() => BaseMap.debugOverlaysOnly = false);

  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final themeController = await ThemeController.create();

  final registry = ConnectionRegistry();
  registry.register(
    FakeMeridianConnection(
      id: 'aprs_is',
      displayName: 'APRS-IS',
      type: ConnectionType.aprsIs,
    ),
  );

  if (ble != null) registry.register(ble);

  final db = buildTestDatabase();
  final service = StationService(
    stationDao: db.stationDao,
    packetDao: db.packetDao,
  );
  addTearDown(() async {
    await service.stop();
    await db.close();
  });
  final stationSettings = StationSettingsService(
    prefs,
    store: FakeSecureCredentialStore(),
  );
  final txService = TxService(registry, stationSettings);
  final beaconingService = BeaconingService(stationSettings, txService);
  final groupSubs = GroupSubscriptionService(prefs: prefs);
  await groupSubs.load();
  final bulletinSubs = BulletinSubscriptionService(prefs: prefs);
  await bulletinSubs.load();
  final bulletins = BulletinService(
    subscriptions: bulletinSubs,
    bulletinDao: db.bulletinDao,
    prefs: prefs,
  );
  await bulletins.load();
  final messageService = MessageService(
    stationSettings,
    txService,
    service,
    groupSubscriptions: groupSubs,
    bulletins: bulletins,
    messageDao: db.messageDao,
  );
  final bgServiceManager = BackgroundServiceManager(
    registry: registry,
    beaconing: beaconingService,
    tx: txService,
  );

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<ThemeController>.value(value: themeController),
        if (map != null) ChangeNotifierProvider<OpenFreeMap>.value(value: map),
        if (offlineAreas != null)
          ChangeNotifierProvider<OfflineAreas>.value(value: offlineAreas),
        ChangeNotifierProvider<StationService>.value(value: service),
        ChangeNotifierProvider<ConnectionRegistry>.value(value: registry),
        ChangeNotifierProvider<TxService>.value(value: txService),
        ChangeNotifierProvider<StationSettingsService>.value(
          value: stationSettings,
        ),
        ChangeNotifierProvider<BeaconingService>.value(value: beaconingService),
        ChangeNotifierProvider<MessageService>.value(value: messageService),
        ChangeNotifierProvider(
          create: (_) => MessagingSettingsService(prefs: prefs),
        ),
        ChangeNotifierProvider<BackgroundServiceManager>.value(
          value: bgServiceManager,
        ),
      ],
      child: MaterialApp(home: MapScreen(service: service)),
    ),
  );
  await tester.pump();

  return (service: service, registry: registry);
}
