import 'package:flutter_map/flutter_map.dart';

import '../../core/connection/lat_lng_box.dart';

/// Converts a camera's visible bounds to a [LatLngBox] covering the whole view.
///
/// flutter_map clips `east` and `west` at ±180, which loses whatever is visible
/// beyond the antimeridian. The centre and width are not clipped, so longitudes
/// here can pass ±180.
LatLngBox unclippedBox(LatLngBounds bounds) {
  final half = bounds.longitudeWidth / 2;
  return LatLngBox(
    north: bounds.north,
    south: bounds.south,
    east: bounds.longitudeCenter + half,
    west: bounds.longitudeCenter - half,
  );
}
