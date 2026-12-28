import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'offline_areas.dart';
import 'open_free_map.dart';

/// A map layer that outlines saved areas.
class OfflineAreaOutlines extends StatelessWidget {
  const OfflineAreaOutlines({super.key, required List<OfflineArea> this.areas});

  /// Outlines the areas that work offline, while the map is offline.
  const OfflineAreaOutlines.whenOffline({super.key}) : areas = null;

  final List<OfflineArea>? areas;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return PolygonLayer(
      polygons: [
        for (final OfflineArea(:box)
            in areas ?? readyAreasWhenOffline(context) ?? const [])
          Polygon(
            points: [
              LatLng(box.north, box.west),
              LatLng(box.north, box.east),
              LatLng(box.south, box.east),
              LatLng(box.south, box.west),
            ],
            color: color.withValues(alpha: 0.05),
            borderColor: color,
            borderStrokeWidth: 2,
          ),
      ],
    );
  }
}

/// The areas that work offline, for use in a `build` method. Null while the map
/// is online, before the areas are known, and where maps can't be saved.
List<OfflineArea>? readyAreasWhenOffline(BuildContext context) {
  final offline = context.select<OpenFreeMap?, bool>(
    (map) => map?.offline ?? false,
  );
  final areas = context.watch<OfflineAreas?>();
  if (!offline || areas == null) return null;
  if (!areas.loaded) {
    unawaited(areas.loadOnce());
    return null;
  }
  return [
    for (final area in areas.areas)
      if (area.ready) area,
  ];
}
