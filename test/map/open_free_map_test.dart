import 'dart:convert';

import 'package:flutter/services.dart' show Brightness;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maplibre/maplibre.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _stable = 'https://tiles.openfreemap.org/planet/current/3/2/1.pbf';

String _planet(String version) => jsonEncode({
  'tiles': ['https://tiles.openfreemap.org/planet/$version/{z}/{x}/{y}.pbf'],
});

void main() {
  late SharedPreferences prefs;
  var requests = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    requests = 0;
  });

  OpenFreeMap map(http.Response Function() answer) => OpenFreeMap(
    prefs: prefs,
    client: MockClient((_) async {
      requests++;
      return answer();
    }),
  );

  Future<String?> tileUrl(OpenFreeMap map) async =>
      (await map.transform(_stable, MapResourceKind.tile))?.url;

  test('MapLibre sees a tile URL without the data version', () {
    final json = jsonDecode(utf8.decode(map(() => throw '').tileJson())) as Map;
    // Downloaded areas are saved under this URL, so it must never change.
    expect(json['tiles'], [
      'https://tiles.openfreemap.org/planet/current/{z}/{x}/{y}.pbf',
    ]);
    expect(json['maxzoom'], 14);
  });

  test('fills in the current version, asking for it once', () async {
    final m = map(() => http.Response(_planet('20261220_pt'), 200));
    const wanted = 'https://tiles.openfreemap.org/planet/20261220_pt/3/2/1.pbf';
    expect(await Future.wait([tileUrl(m), tileUrl(m)]), [wanted, wanted]);
    expect(requests, 1);
  });

  test('leaves other requests alone', () async {
    final m = map(() => http.Response(_planet('x'), 200));
    expect(
      await m.transform(OpenFreeMap.lightStyle, MapResourceKind.style),
      isNull,
    );
    expect(requests, 0);
  });

  test('falls back to the last version, and tries again', () async {
    await tileUrl(map(() => http.Response(_planet('old'), 200)));
    var up = false;
    final m = map(
      () => up
          ? http.Response(_planet('new'), 200)
          : http.Response('Bad gateway', 502),
    );
    expect(await tileUrl(m), contains('/planet/old/'));
    up = true;
    expect(await tileUrl(m), contains('/planet/new/'));
  });

  test('sends the URL as it is when no version was ever seen', () async {
    expect(await tileUrl(map(() => http.Response('', 502))), isNull);
  });

  test('has a style for each theme', () {
    expect(OpenFreeMap.styleFor(Brightness.light), endsWith('/positron'));
    expect(OpenFreeMap.styleFor(Brightness.dark), endsWith('/dark'));
  });
}
