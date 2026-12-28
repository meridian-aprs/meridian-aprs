// Checks what the app relies on for the storage and network use of maps. Needs
// a Vulkan driver. Run it after upgrading maplibre:
//
//   flutter test tool/map/map_cache_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre/maplibre.dart';
// ignore_for_file: avoid_print, invalid_use_of_visible_for_testing_member, implementation_imports, depend_on_referenced_packages
import 'package:maplibre_native/src/database.dart';
import 'package:maplibre_native/src/map_snapshotter.dart';
import 'package:maplibre_native/src/maplibre_plugin.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  MapLibrePluginNative.registerWith();

  test('browsing data, saved areas and offline only', () async {
    final data = Directory.systemTemp.createTempSync('mapcache');
    addTearDown(() => data.deleteSync(recursive: true));
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => data.path,
    );
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xFF00FF00), ui.BlendMode.src);
    final image = await recorder.endRecording().toImage(8, 8);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    final random = Random(1);
    // A tile of about 200 kB: bytes after the end of a PNG are ignored.
    Uint8List tile() => Uint8List.fromList([
      ...png.buffer.asUint8List(),
      for (var i = 0; i < 200000; i++) random.nextInt(256),
    ]);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    var requests = 0;
    server.listen((request) async {
      final r = request.response;
      r.headers.set('cache-control', 'max-age=1000000');
      if (request.uri.path == '/style') {
        r.write(
          jsonEncode({
            'version': 8,
            'sources': {
              'map': {
                'type': 'raster',
                'tileSize': 256,
                'maxzoom': 14,
                'tiles': ['$base/{z}/{x}/{y}'],
              },
            },
            'layers': [
              {'id': 'map', 'type': 'raster', 'source': 'map'},
            ],
          }),
        );
      } else {
        requests++;
        r.headers.contentType = ContentType('image', 'png');
        r.add(tile());
      }
      await r.close();
    });

    Future<void> browse(double lon) => takeMapSnapshot(
      createRuntime: createRuntime,
      style: MapStyle.url('$base/style'),
      size: const ui.Size(1024, 1024),
      pixelRatio: 1,
      textLanguage: const ui.Locale('en'),
      timeout: const Duration(seconds: 5),
      camera: CameraUpdate.position(
        center: Geographic(lon: lon, lat: 40),
        zoom: 13,
      ),
    );
    double megabytes() =>
        data.listSync().whereType<File>().fold(
          0,
          (n, f) => n + f.lengthSync(),
        ) /
        1e6;
    Future<void> tour(double from, int stops) async {
      for (var i = 0; i < stops; i++) {
        await browse(from + i);
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    // The map ignores the limit of a manager. If this fails, the limit has
    // become useful, and the app could offer it as a setting.
    final manager = await OfflineManager.createInstance();
    await manager.setMaximumAmbientCacheSize(bytes: 5000000);
    await tour(0, 6);
    print('limit of 5 MB: ${megabytes()} MB');
    expect(megabytes(), greaterThan(20));

    // Its own limit is 50 MB.
    await tour(20, 8);
    print('after ${requests * 0.2} MB of browsing: ${megabytes()} MB');
    expect(requests * 0.2, greaterThan(65));
    expect(megabytes(), lessThan(60));

    // Clearing keeps saved areas, and gives the space back.
    final saved = await manager
        .downloadRegion(
          definition: OfflineTilePyramidRegionDefinition(
            bounds: const GeoBox(
              west: 60,
              south: 40,
              east: 60.03,
              north: 40.03,
            ),
            styleUrl: '$base/style',
            minZoom: 0,
            maxZoom: 14,
            pixelRatio: 1,
          ),
        )
        .last;
    await manager.clearAmbientCache();
    final size = saved.status.completedResourceSize / 1e6;
    print('saved area of $size MB; after clearing: ${megabytes()} MB');
    expect(megabytes(), closeTo(size, 0.5));
    final status = await manager.getRegionStatus(regionId: saved.region.id);
    expect(status.complete, isTrue);

    // Offline only sends nothing, also for places that are not saved.
    SharedPreferences.setMockInitialValues({'map_offline_only': true});
    OpenFreeMap(prefs: await SharedPreferences.getInstance()).configure();
    requests = 0;
    await browse(80).then<void>((_) {}, onError: (_) {});
    expect(requests, 0);
    MapLibreNetwork.reset();
    manager.dispose();
  }, timeout: const Timeout(Duration(seconds: 70)));
}
