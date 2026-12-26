import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:meridian_aprs/core/connection/aprs_is_filter_builder.dart';
import 'package:meridian_aprs/core/connection/aprs_is_filter_config.dart';
import 'package:meridian_aprs/ui/utils/map_bounds.dart';

void main() {
  LatLngBounds visible(double lon) => MapCamera(
    crs: const Epsg3857(),
    center: LatLng(0, lon),
    zoom: 5,
    rotation: 0,
    nonRotatedSize: const Size(400, 400),
  ).visibleBounds;

  test('matches the visible bounds away from the antimeridian', () {
    final bounds = visible(-76);
    final box = unclippedBox(bounds);
    expect(box.west, closeTo(bounds.west, 1e-6));
    expect(box.east, closeTo(bounds.east, 1e-6));
    expect(box.north, bounds.north);
    expect(box.south, bounds.south);
  });

  test('keeps the part of the view beyond the antimeridian', () {
    final bounds = visible(175);
    expect(bounds.east, 180, reason: 'flutter_map clips here');

    final box = unclippedBox(bounds);
    expect(box.east, greaterThan(180));
    // The camera rounds to whole pixels, 0.04° each at this zoom.
    expect((box.east + box.west) / 2, closeTo(175, 0.05));

    final line = AprsIsFilterBuilder.buildFilterLine(
      box: box,
      config: AprsIsFilterConfig.defaultConfig,
    );
    expect('a/'.allMatches(line), hasLength(2));
  });
}
