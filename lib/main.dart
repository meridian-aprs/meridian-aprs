import 'dart:async';
import 'dart:io' show Platform;

import 'package:dynamic_color/dynamic_color.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:maplibre/maplibre.dart' show OfflineManager;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'services/notification_service.dart';
import 'ui/widgets/in_app_banner_overlay.dart';

import 'config/bundled_licenses.dart';
import 'core/connection/aprs_is_connection.dart';
import 'core/connection/ble_connection.dart';
import 'core/connection/classic_bt_connection.dart';
import 'core/connection/connection_registry.dart';
import 'core/connection/serial_connection.dart';
import 'core/credentials/secure_credential_store.dart';
import 'core/packet/aprs_packet.dart' show PacketSource;
import 'core/packet/device_resolver.dart';
import 'core/transport/aprs_is_transport.dart';
import 'core/transport/ble_diagnostics.dart';
import 'database/daos/bulletin_dao.dart';
import 'database/daos/message_dao.dart';
import 'database/daos/packet_dao.dart';
import 'database/daos/station_dao.dart';
import 'database/daos/telemetry_definition_dao.dart';
import 'database/database_provider.dart';
import 'database/meridian_database.dart';
import 'map/offline_areas.dart';
import 'map/open_free_map.dart';
import 'screens/map_screen.dart';
import 'screens/onboarding/onboarding_screen.dart';
import 'services/background_service_manager.dart';
import 'services/backup_file.dart';
import 'services/beaconing_service.dart';
import 'services/bulletin_scheduler.dart';
import 'services/bulletin_service.dart';
import 'services/bulletin_subscription_service.dart';
import 'services/group_subscription_service.dart';
import 'services/ios_background_service.dart';
import 'services/message_service.dart';
import 'services/messaging_settings_service.dart';
import 'services/restore_check.dart';
import 'services/station_service.dart';
import 'services/station_settings_service.dart';
import 'services/telemetry_service.dart';
import 'services/tx_service.dart';
import 'theme/android_theme.dart';
import 'theme/desktop_theme.dart';
import 'theme/ios_theme.dart';
import 'screens/settings/advanced_mode_controller.dart';
import 'screens/settings/backup_section.dart';
import 'theme/theme_controller.dart';

/// Global navigator key so [NotificationService] can push routes from outside
/// the widget tree (notification taps, inline reply navigation).
final navigatorKey = GlobalKey<NavigatorState>();

/// Resolves the active [Brightness] from [ThemeMode] for [CupertinoApp].
///
/// [ThemeMode.system] reads [WidgetsBinding.instance.platformDispatcher.platformBrightness]
/// directly. Full reactive brightness for [ThemeMode.system] will be verified
/// during iOS simulator testing.
Brightness _resolveIosBrightness(ThemeMode mode) {
  if (mode == ThemeMode.light) return Brightness.light;
  if (mode == ThemeMode.dark) return Brightness.dark;
  return WidgetsBinding.instance.platformDispatcher.platformBrightness;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Load device identification database from bundled asset.
  final deviceJson = await rootBundle.loadString(
    'assets/aprs-deviceid/tocalls.dense.json',
  );
  DeviceResolver.loadFromJson(deviceJson);
  registerBundledLicenses();

  if (!kIsWeb) {
    // Initialise foreground task communication port before any isolates start.
    FlutterForegroundTask.initCommunicationPort();
    // Initialise Android notification channel options for the background service.
    BackgroundServiceManager.initOptions();
  }

  // Open the SQLite database (drift). On non-web platforms this spawns a
  // dedicated drift isolate and registers its connect port via
  // `IsolateNameServer` so the Android foreground-service isolate can share
  // the same database connection. See ADR-062.
  final database = await openMeridianDatabase();

  final prefs = await SharedPreferences.getInstance();

  // Before anything reads the settings or the database.
  final credentialStore = FlutterSecureCredentialStore();
  RestoreOutcome? restored;
  if (!kIsWeb) {
    final directory = await getApplicationSupportDirectory();
    if (Platform.isAndroid || Platform.isIOS) {
      await settleRestoredBackup(prefs, database, directory);
    }
    restored = await applyScheduledRestore(
      prefs: prefs,
      database: database,
      credentials: credentialStore,
      directory: directory,
    );
  }

  // Load theme preference and onboarding state before the first frame.
  final themeController = await ThemeController.create();
  final advancedModeController = await AdvancedModeController.create();

  // Restore the BLE diagnostics ring buffer from persistence so the user can
  // copy a session log even after a process restart.
  await BleDiagnostics.I.hydrate();
  var onboardingComplete = prefs.getBool('onboarding_complete') ?? false;

  // StationSettingsService is the canonical owner of all station identity
  // fields. Create it here so passcode and callsign can be read from it
  // rather than from raw SharedPreferences below. The passcode is backed by
  // the platform secure store (Keychain / Keystore) via [FlutterSecureCredentialStore];
  // [load] primes the in-memory cache before any connection reads credentials.
  final stationSettings = StationSettingsService(prefs, store: credentialStore);
  await stationSettings.load();

  // Migration guard: users who completed setup before v0.12 won't have
  // onboarding_complete set, but already have a callsign saved. Mark them
  // as done so they don't see onboarding on upgrade.
  if (!onboardingComplete && stationSettings.callsign.isNotEmpty) {
    await prefs.setBool('onboarding_complete', true);
    onboardingComplete = true;
  }

  final mapLat = prefs.getDouble('map_last_lat') ?? 39.0;
  final mapLon = prefs.getDouble('map_last_lon') ?? -77.0;
  final mapZoom = prefs.getDouble('map_last_zoom') ?? 9.0;

  final effectiveCallsign = stationSettings.callsign.isNotEmpty
      ? stationSettings.callsign
      : 'NOCALL';

  // ---------------------------------------------------------------------------
  // Build connections
  // ---------------------------------------------------------------------------

  final initialCredentials = stationSettings.credentials;
  final aprsIsTransport = AprsIsTransport(
    loginLine: initialCredentials.isLicensed
        ? initialCredentials.aprsIsLoginLine
        : 'user N0CALL pass -1 vers meridian-aprs\r\n',
  );
  final aprsIsConn = AprsIsConnection(
    aprsIsTransport,
    credentials: initialCredentials,
  )..setDefaultCenter(mapLat, mapLon);
  // Settings edits reach the filter at once and the login on the next connect.
  stationSettings.addListener(
    () => aprsIsConn.setCredentials(stationSettings.credentials),
  );

  // Platform-conditional TNC connections.
  BleConnection? bleConn;
  SerialConnection? serialConn;
  ClassicBtConnection? classicBtConn;

  if (!kIsWeb) {
    if (Platform.isAndroid || Platform.isIOS) {
      bleConn = BleConnection();
    }
    // Classic Bluetooth SPP is Android-only in v0.21 (ADR-069); iOS restricts
    // Classic BT to MFi accessories. Phase 3 widens this to desktop.
    if (Platform.isAndroid) {
      classicBtConn = ClassicBtConnection();
    }
    if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
      serialConn = SerialConnection();
    }
  }

  final registry = ConnectionRegistry();
  registry.register(aprsIsConn);
  if (bleConn != null) registry.register(bleConn);
  if (classicBtConn != null) registry.register(classicBtConn);
  if (serialConn != null) registry.register(serialConn);

  // Load persisted settings (beaconing toggles, serial config) for all
  // connections before the first frame.
  await registry.loadAllSettings();

  // ---------------------------------------------------------------------------
  // Build service layer
  // ---------------------------------------------------------------------------

  final service = StationService(
    stationDao: database.stationDao,
    packetDao: database.packetDao,
  );
  await service.loadPersistedSettings(prefs);
  service.attach(registry);

  // Reconnect APRS-IS only if the user chose to connect last session.
  // Defaults to off on first launch so the connection is always opt-in.
  if (aprsIsConn.autoConnect) {
    aprsIsConn.connect().catchError((Object e) {
      debugPrint('APRS-IS connection failed: $e');
    });
  }

  final txService = TxService(
    registry,
    stationSettings,
    onSent: (line, src) => service.recordOutgoing(line, source: src),
  );

  final beaconingService = BeaconingService(stationSettings, txService);
  await beaconingService.loadPersistedSettings();

  final groupSubscriptions = GroupSubscriptionService(prefs: prefs);
  await groupSubscriptions.load();

  // Ask APRS-IS for messages to the enabled groups from any distance (#141).
  void pushMessageGroups() => aprsIsConn.onMessageGroupsChanged([
    for (final g in groupSubscriptions.enabledSubscriptions) g.filterPattern,
  ]);
  pushMessageGroups();
  groupSubscriptions.addListener(pushMessageGroups);

  final bulletinSubscriptions = BulletinSubscriptionService(prefs: prefs);
  await bulletinSubscriptions.load();

  // Push the loaded subscription set into the APRS-IS connection so the
  // initial filter (composed before the first viewport update) includes the
  // operator's named-bulletin groups. Subsequent changes re-fire via the
  // listener registered below.
  aprsIsConn.onSubscriptionsChanged(
    bulletinSubscriptions.subscribedGroupNames.toList(),
  );
  bulletinSubscriptions.addListener(() {
    aprsIsConn.onSubscriptionsChanged(
      bulletinSubscriptions.subscribedGroupNames.toList(),
    );
  });

  final messagingSettings = MessagingSettingsService(prefs: prefs);
  await messagingSettings.load();

  final bulletinService = BulletinService(
    subscriptions: bulletinSubscriptions,
    bulletinDao: database.bulletinDao,
    messagingSettings: messagingSettings,
    prefs: prefs,
  );
  await bulletinService.load();

  // Push the operator's known-good position into BulletinService so the
  // client-side distance filter for general APRS-IS bulletins has an origin.
  // GPS positions are not pushed here — beaconing's location fix would be the
  // clean source, but wiring that adds a circular import. For v0.17 we use
  // the manual position only; GPS-mode operators simply don't get distance
  // filtering applied (bulletins pass through).
  void pushOperatorLocation() {
    bulletinService.setOperatorLocation(
      lat: stationSettings.hasManualPosition ? stationSettings.manualLat : null,
      lon: stationSettings.hasManualPosition ? stationSettings.manualLon : null,
    );
  }

  pushOperatorLocation();
  stationSettings.addListener(pushOperatorLocation);

  final bulletinScheduler = BulletinScheduler(
    bulletins: bulletinService,
    tx: txService,
    messagingSettings: messagingSettings,
    stationSettings: stationSettings,
  );
  bulletinScheduler.start();

  final messageService = MessageService(
    stationSettings,
    txService,
    service,
    groupSubscriptions: groupSubscriptions,
    bulletins: bulletinService,
    messageDao: database.messageDao,
    messagingSettings: messagingSettings,
  );
  await messageService.loadHistory();

  // Telemetry definitions (PARM/UNIT/EQNS/BITS) accumulate per station so
  // telemetry data reports render labelled, scaled channels (ADR-070). Listens
  // to the same packet stream as MessageService; definition packets are a
  // distinct type, so they never enter the conversation pipeline.
  final telemetryService = TelemetryService(
    stations: service,
    dao: database.telemetryDefinitionDao,
  );
  await telemetryService.load();

  final bannerController = InAppBannerController();
  final notificationService = NotificationService(
    messageService: messageService,
    prefs: prefs,
    navigatorKey: navigatorKey,
    bannerController: bannerController,
    bulletinService: bulletinService,
    groupSubscriptions: groupSubscriptions,
  );
  await notificationService.initialize();

  // Before the first map, which takes these settings when it starts.
  final openFreeMap = OpenFreeMap(prefs: prefs)..configure();
  final offlineAreas = OfflineManager.isSupported
      ? OfflineAreas(prefs: prefs, checkForNewData: openFreeMap.checkForNewData)
      : null;

  final bgServiceManager = BackgroundServiceManager(
    registry: registry,
    beaconing: beaconingService,
    tx: txService,
    onFallbackSent: (line) =>
        service.recordOutgoing(line, source: PacketSource.aprsIs),
    onResumed: bulletinService.refreshOutgoing,
  );
  await beaconingService.resumeLastSession();

  // ---------------------------------------------------------------------------
  // iOS background service (v0.9)
  // ---------------------------------------------------------------------------
  // iOS keeps the process alive via UIBackgroundModes (voip, bluetooth-central,
  // location) so no separate background isolate is needed. IosBackgroundService
  // manages the Live Activity and background location permission signalling.

  IosBackgroundService? iosBackgroundService;
  if (!kIsWeb && Platform.isIOS) {
    iosBackgroundService = IosBackgroundService();
    await iosBackgroundService.initialize();

    registry.addListener(() async {
      final content = LiveActivityContent.fromRegistryAndBeaconing(
        registry,
        beaconingService,
      );
      await iosBackgroundService!.onConnectionsChanged(content);
    });

    beaconingService.addListener(() async {
      final content = LiveActivityContent.fromRegistryAndBeaconing(
        registry,
        beaconingService,
      );
      await iosBackgroundService!.onBeaconingChanged(
        beaconingService.mode,
        content,
      );
    });
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<ThemeController>.value(value: themeController),
        ChangeNotifierProvider<AdvancedModeController>.value(
          value: advancedModeController,
        ),
        Provider<MeridianDatabase>.value(value: database),
        Provider<StationDao>.value(value: database.stationDao),
        Provider<PacketDao>.value(value: database.packetDao),
        Provider<MessageDao>.value(value: database.messageDao),
        Provider<BulletinDao>.value(value: database.bulletinDao),
        Provider<TelemetryDefinitionDao>.value(
          value: database.telemetryDefinitionDao,
        ),
        ChangeNotifierProvider<StationService>.value(value: service),
        ChangeNotifierProvider<ConnectionRegistry>.value(value: registry),
        ChangeNotifierProvider<StationSettingsService>.value(
          value: stationSettings,
        ),
        ChangeNotifierProvider<TxService>.value(value: txService),
        ChangeNotifierProvider<BeaconingService>.value(value: beaconingService),
        ChangeNotifierProvider<GroupSubscriptionService>.value(
          value: groupSubscriptions,
        ),
        ChangeNotifierProvider<BulletinSubscriptionService>.value(
          value: bulletinSubscriptions,
        ),
        ChangeNotifierProvider<BulletinService>.value(value: bulletinService),
        ChangeNotifierProvider<BulletinScheduler>.value(
          value: bulletinScheduler,
        ),
        ChangeNotifierProvider<MessagingSettingsService>.value(
          value: messagingSettings,
        ),
        ChangeNotifierProvider<MessageService>.value(value: messageService),
        ChangeNotifierProvider<TelemetryService>.value(value: telemetryService),
        ChangeNotifierProvider<BackgroundServiceManager>.value(
          value: bgServiceManager,
        ),
        ChangeNotifierProvider<NotificationService>.value(
          value: notificationService,
        ),
        ChangeNotifierProvider<InAppBannerController>.value(
          value: bannerController,
        ),
        ChangeNotifierProvider<OpenFreeMap>.value(value: openFreeMap),
        if (offlineAreas != null)
          ChangeNotifierProvider<OfflineAreas>.value(value: offlineAreas),
        if (iosBackgroundService != null)
          ChangeNotifierProvider<IosBackgroundService>.value(
            value: iosBackgroundService,
          ),
      ],
      child: MeridianApp(
        onboardingComplete: onboardingComplete,
        userCallsign: effectiveCallsign,
        userSsid: stationSettings.ssid,
        mapLat: mapLat,
        mapLon: mapLon,
        mapZoom: mapZoom,
        service: service,
        bannerController: bannerController,
      ),
    ),
  );

  if (restored != null) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = navigatorKey.currentContext;
      if (context != null) unawaited(showRestoreOutcome(context, restored!));
    });
  }
}

class MeridianApp extends StatelessWidget {
  const MeridianApp({
    super.key,
    required this.onboardingComplete,
    this.userCallsign = '',
    this.userSsid = 0,
    this.mapLat = 39.0,
    this.mapLon = -77.0,
    this.mapZoom = 9.0,
    required this.service,
    required this.bannerController,
  });

  final bool onboardingComplete;
  final String userCallsign;
  final int userSsid;
  final double mapLat;
  final double mapLon;
  final double mapZoom;
  final StationService service;
  final InAppBannerController bannerController;

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ThemeController>();

    Widget homeWidget() => InAppBannerOverlay(
      controller: bannerController,
      child: onboardingComplete
          ? MapScreen(
              service: service,
              callsign: userCallsign,
              ssid: userSsid,
              initialLat: mapLat,
              initialLon: mapLon,
              initialZoom: mapZoom,
            )
          : const OnboardingScreen(),
    );

    if (!kIsWeb && Platform.isIOS) {
      final brightness = _resolveIosBrightness(controller.themeMode);
      return CupertinoApp(
        title: 'Meridian APRS',
        navigatorKey: navigatorKey,
        theme: buildIosTheme(
          brightness: brightness,
          primaryColor: controller.seedColor,
        ),
        debugShowCheckedModeBanner: false,
        // CupertinoApp does not provide ScaffoldMessenger; add one so that
        // Material SnackBars work on all routes under this navigator.
        builder: (context, child) => ScaffoldMessenger(child: child!),
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: const [Locale('en', 'US')],
        home: homeWidget(),
      );
    }

    if (!kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      final themes = buildDesktopTheme(seedColor: controller.seedColor);
      return MaterialApp(
        title: 'Meridian APRS',
        navigatorKey: navigatorKey,
        themeMode: controller.themeMode,
        theme: themes.light,
        darkTheme: themes.dark,
        debugShowCheckedModeBanner: false,
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: const [Locale('en', 'US')],
        home: homeWidget(),
      );
    }

    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        if (lightDynamic != null) controller.reportDynamicColorAvailable();

        final themes = buildAndroidTheme(
          dynamicLight: controller.useDynamicColor ? lightDynamic : null,
          dynamicDark: controller.useDynamicColor ? darkDynamic : null,
          seedColor: controller.seedColor,
        );

        return MaterialApp(
          title: 'Meridian APRS',
          navigatorKey: navigatorKey,
          themeMode: controller.themeMode,
          theme: themes.light,
          darkTheme: themes.dark,
          home: homeWidget(),
        );
      },
    );
  }
}
