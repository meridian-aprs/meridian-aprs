import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' show MapLibreNetwork;
import 'package:meridian_aprs/core/connection/lat_lng_box.dart';
import 'package:meridian_aprs/core/connection/meridian_connection.dart';
import 'package:meridian_aprs/map/offline_areas.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:meridian_aprs/ui/layout/meridian_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_meridian_connection.dart';
import '../helpers/fake_offline_manager.dart';
import '../helpers/map_screen_harness.dart';

const _label = 'Map offline, area not saved';

void main() {
  testWidgets('offline, the map outlines saved areas and says when it shows '
      'none', (tester) async {
    addTearDown(MapLibreNetwork.reset);
    SharedPreferences.setMockInitialValues({});
    var up = true;
    var now = DateTime(2026);
    final map = OpenFreeMap(
      prefs: await SharedPreferences.getInstance(),
      now: () => now,
      client: MockClient(
        (_) async => up
            ? http.Response('{"tiles":["x/planet/1/{z}"]}', 200)
            : http.Response('', 502),
      ),
    );
    final manager = FakeOfflineManager();
    final areas = OfflineAreas(
      createManager: () async => manager,
      checkForNewData: () async => true,
      storageSize: () async => 0,
    );
    addTearDown(areas.dispose);
    // Around the harness's first view, 39° N 77° W.
    const box = LatLngBox(north: 39.1, south: 38.9, east: -76.9, west: -77.1);
    final saving = areas.download(name: 'Home', box: box, pixelRatio: 1);
    await tester.pump();
    manager.report(10);
    await tester.pump();
    manager.report(10);
    await tester.pump();
    await saving;

    final screen = await pumpMapScreen(tester, map: map, offlineAreas: areas);
    await tester.pumpAndSettle();
    int outlines() =>
        tester.widget<PolygonLayer>(find.byType(PolygonLayer)).polygons.length;
    final controller = tester
        .widget<MeridianMap>(find.byType(MeridianMap))
        .mapController;
    expect(outlines(), 0);
    controller.move(const LatLng(50, 10), 9);
    await tester.pumpAndSettle();
    expect(find.text(_label), findsNothing);

    // The network goes away, which the next move of the map notices.
    up = false;
    now = now.add(const Duration(minutes: 2));
    controller.move(const LatLng(50, 10.1), 9);
    await tester.pumpAndSettle();
    expect(outlines(), 1);
    expect(find.text(_label), findsOneWidget);

    // The other notices at the top of the map leave it uncovered.
    await screen.service.setShowWeatherOverlay(true);
    unawaited(
      screen.service.ingestLine(
        'W1WX>APRS,TCPIP*:!5000.00N/01006.00E_090/010g015t045h50',
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    (screen.registry.all.first as FakeMeridianConnection).setStatus(
      ConnectionStatus.connecting,
    );
    await tester.pump(const Duration(seconds: 1));
    final notices = [
      find.text(_label),
      find.text('Not connected'),
      find.textContaining('45°F'),
      find.textContaining('Connecting to APRS-IS'),
    ].map(tester.getRect).toList();
    for (final (i, a) in notices.indexed) {
      for (final b in notices.skip(i + 1)) {
        expect(a.overlaps(b), isFalse, reason: '$notices');
      }
    }
    (screen.registry.all.first as FakeMeridianConnection).setStatus(
      ConnectionStatus.disconnected,
    );
    await tester.pumpAndSettle();

    controller.move(const LatLng(39, -77), 9);
    await tester.pumpAndSettle();
    expect(find.text(_label), findsNothing);

    up = true;
    now = now.add(const Duration(minutes: 2));
    controller.move(const LatLng(50, 10), 9);
    await tester.pumpAndSettle();
    expect(outlines(), 0);
    expect(find.text(_label), findsNothing);
    await tester.pump(const Duration(seconds: 1));
  });
}
