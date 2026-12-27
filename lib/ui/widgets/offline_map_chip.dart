import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../core/connection/lat_lng_box.dart';
import '../../map/offline_area_outlines.dart';
import '../../map/open_free_map.dart';
import '../../screens/settings/offline_areas_screen.dart';
import '../utils/map_bounds.dart';
import '../utils/platform_route.dart';

/// Says that the map is offline and shows no saved area, so that a coarse map
/// is not taken for all there is. Tapping it opens the offline maps.
class OfflineMapChip extends StatefulWidget {
  const OfflineMapChip({super.key, required this.mapController});

  final MapController mapController;

  @override
  State<OfflineMapChip> createState() => _OfflineMapChipState();
}

class _OfflineMapChipState extends State<OfflineMapChip> {
  final _view = ValueNotifier<LatLngBox?>(null);
  StreamSubscription<MapEvent>? _events;

  @override
  void initState() {
    super.initState();
    _events = widget.mapController.mapEventStream.listen(
      (event) => _onCamera(event.camera),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _onCamera(widget.mapController.camera);
    });
  }

  void _onCamera(MapCamera camera) {
    _view.value = unclippedBox(camera.visibleBounds);
    final map = context.read<OpenFreeMap?>();
    if (map != null) unawaited(map.checkConnection());
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    _view.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final areas = readyAreasWhenOffline(context);
    if (areas == null) return const SizedBox.shrink();
    return ValueListenableBuilder(
      valueListenable: _view,
      builder: (context, view, chip) =>
          view == null || areas.any((area) => area.overlaps(view))
          ? const SizedBox.shrink()
          : chip!,
      child: ActionChip(
        avatar: const Icon(Symbols.cloud_off, size: 16),
        label: const Text('Map offline, area not saved'),
        onPressed: () => Navigator.of(
          context,
        ).push(buildPlatformRoute((_) => const OfflineAreasScreen())),
        visualDensity: VisualDensity.compact,
      ),
    );
  }
}
