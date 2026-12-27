import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_maplibre/flutter_map_maplibre.dart';
import 'package:maplibre/maplibre.dart' show MapStyle;
import 'package:material_ui/material_ui.dart' show Theme;

import 'open_free_map.dart';

/// The background map, for use in the `children` of a `FlutterMap`.
///
/// [overlays] are the `flutter_map` layers that belong to places on the map,
/// such as markers and tracks. The map image trails the camera by a frame or
/// two while it moves, so they are drawn with the image and not above it.
class BaseMap extends StatelessWidget {
  const BaseMap({super.key, this.overlays = const []});

  final List<Widget> overlays;

  /// Leaves out the map image and draws only the overlays. Tests have no
  /// renderer, and must not use the network.
  @visibleForTesting
  static bool debugOverlaysOnly = false;

  @override
  Widget build(BuildContext context) {
    if (debugOverlaysOnly) return Stack(children: overlays);
    return MapLibreLayer(
      style: MapStyle.url(OpenFreeMap.styleFor(Theme.of(context).brightness)),
      children: [for (final layer in overlays) FlutterMapAdapter(child: layer)],
    );
  }
}

/// The credit that OpenFreeMap and its data require on every map.
class MapAttribution extends StatelessWidget {
  const MapAttribution({super.key});

  @override
  Widget build(BuildContext context) => ExpandableAttributionLayer(
    expandedBuilder: (_) =>
        const Text('OpenFreeMap  © OpenMapTiles  Data from OpenStreetMap'),
  );
}
