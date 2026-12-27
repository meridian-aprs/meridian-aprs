import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/connection/lat_lng_box.dart';
import '../../map/base_map.dart';
import '../../map/offline_areas.dart';
import '../../ui/utils/map_bounds.dart';

/// Chooses an area to save for offline use: whatever the map shows.
class OfflineAreaPickerScreen extends StatefulWidget {
  const OfflineAreaPickerScreen({super.key});

  @override
  State<OfflineAreaPickerScreen> createState() =>
      _OfflineAreaPickerScreenState();
}

class _OfflineAreaPickerScreenState extends State<OfflineAreaPickerScreen> {
  final _box = ValueNotifier<LatLngBox?>(null);
  MapOptions? _options;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  /// Starts where the main map is, close enough for the area to be allowed on
  /// a phone.
  Future<void> _start() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _options = MapOptions(
        initialCenter: LatLng(
          prefs.getDouble('map_last_lat') ?? 39.0,
          prefs.getDouble('map_last_lon') ?? -77.0,
        ),
        initialZoom: math.max(prefs.getDouble('map_last_zoom') ?? 0, 10),
        // A turned map would show places outside the area.
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
        onMapEvent: (event) =>
            _box.value = unclippedBox(event.camera.visibleBounds),
      );
    });
  }

  @override
  void dispose() {
    _box.dispose();
    super.dispose();
  }

  Future<void> _save(LatLngBox box) async {
    final offline = context.read<OfflineAreas>();
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final navigator = Navigator.of(context);
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(initial: 'Area ${offline.areas.length + 1}'),
    );
    if (name == null) return;
    unawaited(offline.download(name: name, box: box, pixelRatio: pixelRatio));
    if (mounted) navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final options = _options;
    final offline = context.watch<OfflineAreas>();
    final color = Theme.of(context).colorScheme.primary;
    return Scaffold(
      appBar: AppBar(title: const Text('Save an area')),
      // The keyboard must not change the area.
      resizeToAvoidBottomInset: false,
      body: Column(
        children: [
          Expanded(
            child: options == null
                ? const SizedBox.expand()
                : FlutterMap(
                    options: options,
                    children: [
                      BaseMap(
                        overlays: [
                          PolygonLayer(
                            polygons: [
                              for (final area in offline.areas)
                                Polygon(
                                  points: [
                                    LatLng(area.box.north, area.box.west),
                                    LatLng(area.box.north, area.box.east),
                                    LatLng(area.box.south, area.box.east),
                                    LatLng(area.box.south, area.box.west),
                                  ],
                                  color: color.withValues(alpha: 0.1),
                                  borderColor: color,
                                  borderStrokeWidth: 2,
                                ),
                            ],
                          ),
                        ],
                      ),
                      const MapAttribution(),
                    ],
                  ),
          ),
          SafeArea(
            top: false,
            child: ValueListenableBuilder(
              valueListenable: _box,
              builder: (context, box, _) => _Footer(
                tiles: box == null ? null : offlineTileCount(box),
                onSave: box == null ? null : () => unawaited(_save(box)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer({required this.tiles, required this.onSave});

  final int? tiles;
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) {
    final tiles = this.tiles ?? 0;
    final tooLarge = tiles > OfflineAreas.maxTiles;
    final theme = Theme.of(context);
    final format = MaterialLocalizations.of(context).formatDecimal;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            tooLarge
                ? 'Too large. Zoom in, or save it as several areas.'
                : 'Saves everything the map shows here.',
            style: tooLarge ? TextStyle(color: theme.colorScheme.error) : null,
          ),
          const SizedBox(height: 4),
          Text(
            '${format(tiles)} of ${format(OfflineAreas.maxTiles)} map tiles',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: tooLarge ? null : onSave,
            child: const Text('Save this area'),
          ),
        ],
      ),
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.initial});

  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.initial)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.initial.length,
    );

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    Navigator.of(context).pop(name.isEmpty ? widget.initial : name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Name this area'),
    content: TextField(
      controller: _name,
      autofocus: true,
      maxLength: 40,
      textCapitalization: TextCapitalization.words,
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Download')),
    ],
  );
}
