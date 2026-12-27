// Checks offline areas against MapLibre itself, with a local server in place of
// OpenFreeMap. Run it after upgrading maplibre:
//
//   flutter test tool/map/offline_areas_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre/maplibre.dart';
// ignore_for_file: avoid_print, implementation_imports, depend_on_referenced_packages
import 'package:maplibre_native/src/maplibre_plugin.dart';
import 'package:meridian_aprs/core/connection/lat_lng_box.dart';
import 'package:meridian_aprs/map/offline_areas.dart';

const _home = LatLngBox(north: 39.44, south: 39.39, east: -77.38, west: -77.44);

// MapLibre compresses what it stores, so equal bytes would take no space.
Uint8List randomBytes(int n) {
  final random = Random(1);
  return Uint8List.fromList([for (var i = 0; i < n; i++) random.nextInt(256)]);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  MapLibrePluginNative.registerWith();
  late HttpServer server;
  late String base;
  late OfflineAreas areas;
  final tiles = <String>[];
  // Slow answers go out one at a time, so that a download takes a while.
  var delay = Duration.zero;
  var queue = Future<void>.value();
  var tile = randomBytes(100);
  var reachable = true;

  setUpAll(() async {
    final data = Directory(
      Platform.environment['OFFLINE_AREAS_DATA'] ??
          Directory.systemTemp.createTempSync('offlineareas').path,
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => data.path,
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final r = request.response;
      if (request.uri.path.startsWith('/style')) {
        r.write(
          jsonEncode({
            'version': 8,
            'sources': {
              'map': {
                'type': 'raster',
                'tileSize': 512,
                'maxzoom': 14,
                'tiles': ['$base/planet/{z}/{x}/{y}'],
              },
            },
            'layers': [
              {'id': 'map', 'type': 'raster', 'source': 'map'},
            ],
          }),
        );
      } else {
        tiles.add(request.uri.path);
        if (delay > Duration.zero) {
          await (queue = queue.then((_) => Future<void>.delayed(delay)));
        }
        r.headers.set('cache-control', 'max-age=315360000');
        r.add(tile);
      }
      await r.close();
    });
  });
  tearDownAll(() => server.close(force: true));

  setUp(() async {
    tiles.clear();
    delay = Duration.zero;
    tile = randomBytes(100);
    reachable = true;
    areas = OfflineAreas(
      stallCheck: const Duration(seconds: 1),
      checkForNewData: () async => reachable,
      styles: ['$base/style/light', '$base/style/dark'],
    );
  });
  tearDown(() async {
    areas.dispose();
    MapLibreNetwork.reset();
    final manager = await OfflineManager.createInstance();
    await manager.resetDatabase();
    manager.dispose();
  });

  Future<void> download(LatLngBox box) =>
      areas.download(name: 'Test', box: box, pixelRatio: 1);

  test('downloads, updates and deletes', () async {
    await download(_home);
    expect(areas.problem, isNull);
    final area = areas.areas.single;
    expect(area.ready, isTrue);
    expect(tiles.toSet(), hasLength(offlineTileCount(_home)));
    expect(tiles, hasLength(offlineTileCount(_home)), reason: 'shared');
    print('${tiles.length} tiles, ${area.bytes} bytes');

    tiles.clear();
    await areas.update(area.id);
    expect(tiles.toSet(), hasLength(offlineTileCount(_home)));
    expect(areas.areas.single.ready, isTrue);

    await areas.delete(area.id);
    expect(areas.areas, isEmpty);
  });

  // Early, MapLibre is still creating the region.
  for (final ms in [0, 1, 5, 20, 500]) {
    test('stops after $ms ms and resumes', () async {
      delay = const Duration(milliseconds: 40);
      final downloading = download(_home);
      if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
      await areas.stop();
      await downloading;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final n = tiles.length;
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(tiles, hasLength(n), reason: 'nothing more is requested');
      expect(n, lessThan(offlineTileCount(_home)));
      print('after $ms ms: $n tiles, ${areas.areas.length} areas');
      if (areas.areas.isEmpty) return; // Stopped before it began.
      expect(areas.areas.single.ready, isFalse);

      delay = Duration.zero;
      await areas.resume(areas.areas.single.id);
      expect(areas.areas.single.ready, isTrue);
      expect(tiles.toSet(), hasLength(offlineTileCount(_home)));
    });
  }

  test('an update that stops midway leaves the area usable', () async {
    await download(_home);
    final OfflineArea(:id, :savedAt) = areas.areas.single;
    delay = const Duration(milliseconds: 40);
    final updating = areas.update(id);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await areas.stop();
    await updating;
    expect(areas.areas.single.ready, isTrue);
    expect(areas.areas.single.savedAt, savedAt);
  });

  test('an update without a server leaves the area alone', () async {
    await download(_home);
    reachable = false;
    await areas.update(areas.areas.single.id);
    expect(areas.problem, OfflineAreaProblem.updateUnavailable);
    expect(areas.areas.single.ready, isTrue);
  });

  test('crosses the antimeridian', () async {
    const box = LatLngBox(north: -16.5, south: -17, east: 180.2, west: 179.8);
    await download(box);
    print('antimeridian: ${tiles.toSet().length} tiles');
    expect(tiles.toSet(), hasLength(offlineTileCount(box)));
    expect(areas.areas.single.box.east, closeTo(180.2, 1e-6));
    await areas.resume(areas.areas.single.id);
    expect(tiles.toSet(), hasLength(offlineTileCount(box)));
  });

  test('stops at 50 MB and keeps nothing', () async {
    tile = randomBytes(4000000);
    await download(_home);
    expect(areas.problem, OfflineAreaProblem.tooLarge);
    expect(areas.areas, isEmpty);
  });

  test('says when the disk is full', () async {
    tile = randomBytes(1000000);
    await download(_home).timeout(const Duration(seconds: 15));
    print(
      'full disk: ${areas.problem}, ready ${areas.areas.map((a) => a.ready)}',
    );
    expect(areas.problem, OfflineAreaProblem.stalled);
  }, skip: Platform.environment['OFFLINE_AREAS_DATA'] == null);
}
