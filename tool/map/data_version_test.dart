// Checks that a downloaded area survives the map server publishing a new data
// version (#189), by drawing it with the network off. Needs a Vulkan driver, so
// it is not part of the normal test run. Run it after upgrading maplibre:
//
//   flutter test tool/map/data_version_test.dart
//
// A local server stands in for OpenFreeMap: its TileJSON names tiles by version,
// and each zoom level has its own color.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maplibre/maplibre.dart';
// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'package:maplibre_native/src/database.dart';
import 'package:maplibre_native/src/map_snapshotter.dart';
import 'package:maplibre_native/src/maplibre_plugin.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _here = Geographic(lon: -77.41, lat: 39.414);
const _elsewhere = Geographic(lon: 10, lat: 50);
const _bounds = GeoBox(west: -77.44, south: 39.39, east: -77.38, north: 39.44);
const _maxZoom = OpenFreeMap.maxTileZoom;

// Red at zoom 0, up to green at the deepest zoom.
ui.Color _color(int z) => z == _maxZoom
    ? const ui.Color(0xFF00FF00)
    : ui.Color.fromARGB(255, 255, 0, z * 10);

Future<Uint8List> _tile(int z) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(_color(z), ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(8, 8);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  return png!.buffer.asUint8List();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  MapLibrePluginNative.registerWith();

  late HttpServer server;
  late String base;
  late Directory data;
  var version = 'v1';
  final requests = <String>[];

  setUpAll(() async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    data = Directory.systemTemp.createTempSync('dataversion');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => data.path,
    );
    final tiles = [for (var z = 0; z <= _maxZoom; z++) await _tile(z)];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final path = request.uri.path;
      requests.add(path);
      final r = request.response;
      if (path == '/style') {
        r.headers.set('cache-control', 'max-age=1');
        r.write(
          jsonEncode({
            'version': 8,
            'sources': {
              'map': {'type': 'raster', 'tileSize': 256, 'url': '$base/planet'},
            },
            'layers': [
              {
                'id': 'bg',
                'type': 'background',
                'paint': {'background-color': '#ffffff'},
              },
              {
                'id': 'map',
                'type': 'raster',
                'source': 'map',
                'paint': {'raster-fade-duration': 0},
              },
            ],
          }),
        );
      } else if (path == '/planet') {
        r.headers.set('cache-control', 'max-age=1');
        r.write(jsonEncode(_tileJson('$base/planet/$version')));
      } else {
        final z = int.parse(request.uri.pathSegments[2]);
        r.headers.set('cache-control', 'max-age=315360000');
        r.headers.contentType = ContentType('image', 'png');
        r.add(tiles[z]);
      }
      await r.close();
    });
  });

  tearDownAll(() => server.close(force: true));

  tearDown(() async {
    MapLibreNetwork.reset();
    final manager = await OfflineManager.createInstance();
    await manager.resetDatabase();
    manager.dispose();
    version = 'v1';
  });

  /// The app's own setup, pointed at the local server.
  Future<void> configure() async => OpenFreeMap(
    prefs: await SharedPreferences.getInstance(),
    host: base,
    client: MockClient(
      (_) async =>
          http.Response(jsonEncode(_tileJson('$base/planet/$version')), 200),
    ),
  ).configure();

  Future<String> render(Geographic center) async {
    final png = await takeMapSnapshot(
      createRuntime: createRuntime,
      style: MapStyle.url('$base/style'),
      size: const ui.Size(64, 64),
      pixelRatio: 1,
      textLanguage: const ui.Locale('en'),
      timeout: const Duration(seconds: 5),
      camera: CameraUpdate.position(center: center, zoom: 14),
    );
    final codec = await ui.instantiateImageCodec(png);
    final image = (await codec.getNextFrame()).image;
    final rgba = (await image.toByteData())!;
    final i = (32 * image.width + 32) * 4;
    final (r, g, b) = (
      rgba.getUint8(i),
      rgba.getUint8(i + 1),
      rgba.getUint8(i + 2),
    );
    if (g > 200 && r < 50) return 'detail';
    if (r > 200 && g < 50) return 'coarse (zoom ${b ~/ 10})';
    return 'blank';
  }

  Future<int> download(OfflineManager manager) async {
    final last = await manager
        .downloadRegion(
          definition: OfflineTilePyramidRegionDefinition(
            bounds: _bounds,
            styleUrl: '$base/style',
            minZoom: 0,
            maxZoom: _maxZoom.toDouble(),
            pixelRatio: 1,
          ),
        )
        .last;
    expect(last.downloadCompleted, isTrue);
    return last.region.id;
  }

  Future<String> renderOffline(OfflineManager manager) async {
    await manager.clearAmbientCache();
    MapLibreNetwork.offline = true;
    try {
      return await render(_here).catchError((Object e) => 'failed: $e');
    } finally {
      MapLibreNetwork.offline = false;
    }
  }

  for (final fixed in [false, true]) {
    test(
      fixed
          ? 'an area survives a new version'
          : 'without OpenFreeMap it is lost',
      () async {
        if (fixed) await configure();
        final manager = await OfflineManager.createInstance();
        final id = await download(manager);
        expect(await renderOffline(manager), 'detail');

        version = 'v2';
        // As after restarting the app, which asks for the version again.
        if (fixed) await configure();
        // Lets the saved style and TileJSON expire.
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        requests.clear();
        await render(_elsewhere);
        expect(requests.where((r) => r.contains('/v2/')), isNotEmpty);
        expect(
          await renderOffline(manager),
          fixed ? 'detail' : startsWith('failed'),
        );

        // The user can still ask for the newer data.
        requests.clear();
        await manager.invalidateRegion(regionId: id);
        await manager.resumeDownload(regionId: id).last;
        expect(requests.where((r) => r.contains('/v2/')), isNotEmpty);
        expect(await renderOffline(manager), 'detail');
        manager.dispose();
      },
      timeout: const Timeout(Duration(seconds: 40)),
    );
  }
}

Map<String, Object> _tileJson(String prefix) => {
  'tilejson': '3.0.0',
  'tiles': ['$prefix/{z}/{x}/{y}.pbf'],
  'minzoom': 0,
  'maxzoom': _maxZoom,
};
