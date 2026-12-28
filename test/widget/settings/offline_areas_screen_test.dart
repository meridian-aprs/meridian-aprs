import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maplibre/maplibre.dart'
    show MapLibreNetwork, OfflineResourceErrorReason;
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/lat_lng_box.dart';
import 'package:meridian_aprs/map/base_map.dart';
import 'package:meridian_aprs/map/offline_areas.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:meridian_aprs/screens/settings/offline_areas_screen.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_offline_manager.dart';

void main() {
  late FakeOfflineManager manager;

  Future<void> pump(
    WidgetTester tester, {
    double zoom = 11,
    List<AreaToSave> toSave = const [],
  }) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    BaseMap.debugOverlaysOnly = true;
    addTearDown(() => BaseMap.debugOverlaysOnly = false);
    SharedPreferences.setMockInitialValues({
      'map_last_lat': 39.4,
      'map_last_lon': -77.4,
      'map_last_zoom': zoom,
    });
    final prefs = await SharedPreferences.getInstance();
    await OfflineAreas.storeToSave(prefs, toSave);
    manager = FakeOfflineManager();
    final areas = OfflineAreas(
      prefs: prefs,
      createManager: () async => manager,
      checkForNewData: () async => true,
      storageSize: () async => 42000000,
      now: () => DateTime(2026, 12, 27),
    );
    addTearDown(areas.dispose);
    addTearDown(MapLibreNetwork.reset);
    final map = OpenFreeMap(
      prefs: await SharedPreferences.getInstance(),
      client: MockClient((_) async => http.Response('', 502)),
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<OfflineAreas>.value(value: areas),
          ChangeNotifierProvider<OpenFreeMap>.value(value: map),
        ],
        child: const MaterialApp(home: OfflineAreasScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Chooses the area on screen, names it, and starts the download.
  Future<void> choose(WidgetTester tester) async {
    await tester.tap(find.text('Save an area'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save this area'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Frederick');
    await tester.tap(find.text('Download'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('offers the areas from a backup, and downloads or drops them', (
    tester,
  ) async {
    const box = LatLngBox(north: 39.1, south: 39, east: -77, west: -77.1);
    await pump(
      tester,
      toSave: const [
        AreaToSave(name: 'Home', box: box),
        AreaToSave(name: 'Cabin', box: box),
      ],
    );
    expect(find.text('FROM YOUR BACKUP'), findsOneWidget);
    await tester.tap(find.byTooltip('Remove Cabin from this list'));
    await tester.pumpAndSettle();
    expect(find.text('Cabin'), findsNothing);

    await tester.tap(find.text('Home'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Home'), findsOneWidget);
    manager.report(10);
    await tester.pump();
    manager.report(10);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(find.textContaining('MB, saved'), findsOneWidget);
    expect(find.text('FROM YOUR BACKUP'), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('offline_areas_to_save'), '[]');
  });

  testWidgets('saves an area, then deletes it', (tester) async {
    await pump(tester);
    expect(find.text('No saved areas'), findsOneWidget);
    await choose(tester);
    manager.report(5);
    await tester.pump();
    await tester.pump();
    expect(find.text('Frederick'), findsOneWidget);
    expect(find.text('Downloading, 45%'), findsOneWidget);

    manager.report(10, bytesEach: 500000);
    await tester.pump();
    await tester.pump();
    manager.report(10, bytesEach: 500000);
    await tester.pumpAndSettle();
    expect(find.textContaining('5.0 MB, saved'), findsOneWidget);
    expect(find.textContaining('Dec 27'), findsOneWidget);

    await tester.tap(find.byTooltip('Show menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete Frederick?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('No saved areas'), findsOneWidget);
    expect(manager.regions, isEmpty);
  });

  testWidgets('shows a lost connection, stops and offers to resume', (
    tester,
  ) async {
    await pump(tester);
    await choose(tester);
    manager.report(3);
    manager.fail(OfflineResourceErrorReason.connection);
    await tester.pump();
    await tester.pump();
    expect(find.text('Waiting for a connection'), findsOneWidget);

    await tester.tap(find.byTooltip('Stop'));
    await tester.pumpAndSettle();
    expect(find.textContaining('not finished'), findsOneWidget);

    await tester.tap(find.byTooltip('Resume'));
    await tester.pump();
    await tester.pump();
    expect(manager.calls.last, 'resume 1');
    manager.report(3);
    await tester.pump();
    await tester.tap(find.byTooltip('Stop'));
    await tester.pumpAndSettle();
  });

  testWidgets('offline only stops a download and allows no other', (
    tester,
  ) async {
    await pump(tester);
    await choose(tester);
    manager.report(3);
    await tester.pump();
    await tester.tap(find.text('Offline only'));
    await tester.pumpAndSettle();
    expect(MapLibreNetwork.offline, isTrue);
    expect(manager.calls.last, 'cancel 1');
    IconButton resume() => tester.widget(
      find.ancestor(
        of: find.byTooltip('Resume'),
        matching: find.byType(IconButton),
      ),
    );
    expect(resume().onPressed, isNull);
    await tester.tap(find.text('Save an area'));
    await tester.pumpAndSettle();
    expect(find.text('Save this area'), findsNothing);

    await tester.tap(find.text('Offline only'));
    await tester.pumpAndSettle();
    expect(resume().onPressed, isNotNull);
  });

  testWidgets('shows the storage used and clears browsing data', (
    tester,
  ) async {
    await pump(tester);
    expect(find.textContaining('42.0 MB'), findsOneWidget);
    await tester.tap(find.text('Clear browsing'));
    await tester.pumpAndSettle();
    expect(manager.calls, ['clear']);
    expect(find.text('Cleared. Saved areas are kept.'), findsOneWidget);
  });

  testWidgets('does not save an area over the limit', (tester) async {
    await pump(tester);
    await tester.tap(find.text('Save an area'));
    await tester.pumpAndSettle();
    FilledButton button() => tester.widget(find.byType(FilledButton));
    expect(button().onPressed, isNotNull);

    // Pinch to zoom out.
    final center = tester.getCenter(find.byType(BaseMap));
    final a = await tester.startGesture(center - const Offset(180, 0));
    final b = await tester.startGesture(center + const Offset(180, 0));
    for (var i = 0; i < 8; i++) {
      await a.moveBy(const Offset(20, 0));
      await b.moveBy(const Offset(-20, 0));
      await tester.pump();
    }
    await a.up();
    await b.up();
    await tester.pumpAndSettle();
    expect(find.textContaining('Too large'), findsOneWidget);
    expect(button().onPressed, isNull);
  });
}
