import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../core/connection/aprs_is_connection.dart';
import '../core/connection/aprs_is_filter_config.dart';
import '../core/connection/ble_connection.dart';
import '../core/connection/connection_registry.dart';
import '../core/packet/station.dart';
import '../core/packet/symbol_resolver.dart';
import '../core/transport/ble_constants.dart';
import '../map/meridian_tile_provider.dart';
import '../services/beaconing_service.dart';
import '../services/station_service.dart';
import '../services/station_settings_service.dart';
import '../services/tx_service.dart';
import '../ui/layout/map_render_data.dart';
import '../ui/layout/responsive_layout.dart';
import '../ui/widgets/map_filter_panel.dart';
import '../theme/theme_controller.dart';
import '../ui/widgets/aprs_symbol_widget.dart';
import '../ui/utils/distance_formatter.dart';
import '../ui/utils/maidenhead.dart';
import '../ui/utils/map_bounds.dart';
import '../ui/utils/operator_location.dart';
import '../ui/utils/platform_route.dart';
import '../ui/widgets/meridian_bottom_sheet.dart';
import '../ui/widgets/station_info_sheet.dart';
import 'settings_screen.dart';

/// Root screen that owns the [StationService] lifecycle and builds the
/// adaptive layout.
///
/// Map tile URL is theme-aware: light mode uses Stadia `alidade_smooth` tiles,
/// dark mode uses `alidade_smooth_dark`. The theme is read from
/// [ThemeController] and the system brightness is used to resolve
/// [ThemeMode.system].
class MapScreen extends StatefulWidget {
  const MapScreen({
    super.key,
    required this.service,
    this.tileProvider,
    this.callsign = 'NOCALL',
    this.ssid = 0,
    this.initialLat = 39.0,
    this.initialLon = -77.0,
    this.initialZoom = 9.0,
  });

  final StationService service;

  /// Tile provider with disk cache. When null (e.g. from the onboarding path),
  /// a memory-only fallback is used for the session.
  final MeridianTileProvider? tileProvider;
  final String callsign;

  /// SSID suffix (0 = no suffix, 1–15 appended as `-N`).
  final int ssid;

  final double initialLat;
  final double initialLon;
  final double initialZoom;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  late final StationService _service;
  late final MeridianTileProvider _tileProvider;
  final _mapController = MapController();

  /// Per-packet-changing map render state (markers, polylines, counts, WX).
  /// Held in a notifier so [_rebuildMarkers] no longer calls `setState` — only
  /// the map's marker/polyline/overlay leaves rebuild on a station update, not
  /// this screen's whole subtree (scaffold, AppBar, FABs, filter chips). #51.
  final ValueNotifier<MapRenderData> _renderData = ValueNotifier(
    const MapRenderData(),
  );
  Timer? _filterDebounce;
  Timer? _markerDebounce;
  Timer? _reclusterDebounce;
  // Periodic tick so the display-age filter slides in real time even when no
  // new packets arrive. Fires every 60 s to fade/restore stations at the
  // current time-window boundary without deleting any underlying data.
  Timer? _slidingWindowTick;
  StreamSubscription<TxEvent>? _txEventSub;
  StreamSubscription<BeaconingEvent>? _beaconingEventSub;
  bool _northUpLocked = true;
  LatLng? _pinLocation;
  StationSettingsService? _settingsRef;

  /// Null when this platform has no BLE connection registered.
  BleConnection? _ble;

  /// The unpaired TNC the pairing banner is about, until the user dismisses it.
  BlePairingIssue? _unpairedTnc;
  bool _pairingDismissed = false;
  bool _pairing = false;

  // Last-seen display settings, so the StationService listener (which fires per
  // packet) rebuilds markers only when a display setting actually changed — not
  // on every packet. New-station rebuilds flow through the debounced
  // stationUpdates stream instead. #51 (clustering CPU).
  int? _lastMaxAge;
  Set<StationType> _lastHiddenTypes = const {};
  bool _lastShowTracks = true;
  // Weather-overlay settings feed _nearestWeatherStation(), so a change to any
  // of them must also force a marker rebuild to refresh the WX chip.
  bool _lastShowWeatherOverlay = false;
  int _lastWeatherRadiusKm = 0;
  int _lastWeatherMaxAgeMinutes = 0;

  @override
  void initState() {
    super.initState();
    _service = widget.service;
    _tileProvider = widget.tileProvider ?? _UncachedTileProvider();
    _service.stationUpdates.listen(_onStationsUpdated);
    // Seed the display-setting diff so the first per-packet notify is a no-op.
    _lastMaxAge = _service.stationMaxAgeMinutes;
    _lastHiddenTypes = _service.hiddenTypes;
    _lastShowTracks = _service.showTracks;
    _lastShowWeatherOverlay = _service.showWeatherOverlay;
    _lastWeatherRadiusKm = _service.weatherOverlayRadiusKm;
    _lastWeatherMaxAgeMinutes = _service.weatherOverlayMaxAgeMinutes;
    // Rebuild markers when a display filter setting changes. StationService
    // also notifies per packet, so _onServiceSettingChanged diffs the settings
    // and ignores packet-only notifies.
    _service.addListener(_onServiceSettingChanged);
    // Seed markers from persisted stations already loaded before runApp.
    _onStationsUpdated(_service.currentStations);
    // Sliding-window tick: re-evaluate visible stations every 60 s so stations
    // fade off (or pop back) as real time crosses the filter boundary.
    _slidingWindowTick = Timer.periodic(
      const Duration(seconds: 60),
      (_) => _rebuildMarkers(),
    );
    _txEventSub = context.read<TxService>().events.listen(_onTxEvent);
    _beaconingEventSub = context.read<BeaconingService>().events.listen(
      _onBeaconingEvent,
    );

    final ble = context.read<ConnectionRegistry>().byId('ble_tnc');
    if (ble is BleConnection) _ble = ble..addListener(_onBleChanged);

    // Push the persisted APRS-IS filter config into the connection once at
    // startup, before the first viewport update fires, so the initial
    // `#filter` line reflects the user's choice rather than the Regional
    // default. Then subscribe to further settings changes.
    final settings = context.read<StationSettingsService>();
    _settingsRef = settings;
    _pushFilterConfigToConnection();
    settings.addListener(_onFilterSettingsChanged);

    // APRS-IS filter update and prefs persistence: wait until the map fully
    // settles (momentum animation ends) before sending a new server filter.
    _mapController.mapEventStream
        .where((e) => e is MapEventMoveEnd)
        .cast<MapEventMoveEnd>()
        .listen(_onMapMoveEnd);

    // Recluster on any camera change (pan, pinch-zoom, scroll wheel).
    // MapEventMove fires every frame during a gesture, so we debounce it at
    // 120 ms — snappy enough to feel responsive, cheap enough not to thrash.
    _mapController.mapEventStream.where((e) => e is MapEventMove).listen((_) {
      _reclusterDebounce?.cancel();
      _reclusterDebounce = Timer(
        const Duration(milliseconds: 120),
        _rebuildMarkers,
      );
    });

    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowSkipNudge());
  }

  Future<void> _maybeShowSkipNudge() async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('onboarding_skipped') ?? false)) return;
    await prefs.remove('onboarding_skipped');
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text(
          'Setup skipped. Finish configuring Meridian in Settings.',
        ),
        action: SnackBarAction(
          label: 'Settings',
          onPressed: () {
            Navigator.push(
              context,
              buildPlatformRoute((_) => const SettingsScreen()),
            );
          },
        ),
        duration: const Duration(seconds: 6),
      ),
    );
  }

  @override
  void dispose() {
    _filterDebounce?.cancel();
    _markerDebounce?.cancel();
    _reclusterDebounce?.cancel();
    _slidingWindowTick?.cancel();
    _txEventSub?.cancel();
    _beaconingEventSub?.cancel();
    _ble?.removeListener(_onBleChanged);
    _service.removeListener(_onServiceSettingChanged);
    _renderData.dispose();
    _settingsRef?.removeListener(_onFilterSettingsChanged);
    _tileProvider.dispose();
    super.dispose();
  }

  /// Push the current persisted [AprsIsFilterConfig] into the active APRS-IS
  /// connection so the next `updateFilter(box)` call uses the user's values.
  void _pushFilterConfigToConnection() {
    if (!mounted) return;
    final aprsIsConn = context.read<ConnectionRegistry>().byId('aprs_is');
    if (aprsIsConn is! AprsIsConnection) return;
    aprsIsConn.setFilterConfig(
      context.read<StationSettingsService>().aprsIsFilter,
    );
  }

  /// Re-push the filter config whenever [StationSettingsService] notifies.
  /// Cheap — the connection just updates an internal field; no network I/O
  /// happens until the next viewport move fires.
  void _onFilterSettingsChanged() => _pushFilterConfigToConnection();

  /// Called on every [StationService] notify. Since that fires per packet, we
  /// rebuild markers here only when a display setting that affects the visible
  /// set actually changed (age window, hidden types, tracks) — packet-only
  /// notifies are ignored, and new-station rebuilds flow through the debounced
  /// [stationUpdates] stream instead (#51, clustering CPU).
  void _onServiceSettingChanged() {
    final maxAge = _service.stationMaxAgeMinutes;
    final hidden = _service.hiddenTypes;
    final showTracks = _service.showTracks;
    final showWeather = _service.showWeatherOverlay;
    final weatherRadiusKm = _service.weatherOverlayRadiusKm;
    final weatherMaxAge = _service.weatherOverlayMaxAgeMinutes;
    final changed =
        maxAge != _lastMaxAge ||
        showTracks != _lastShowTracks ||
        showWeather != _lastShowWeatherOverlay ||
        weatherRadiusKm != _lastWeatherRadiusKm ||
        weatherMaxAge != _lastWeatherMaxAgeMinutes ||
        !setEquals(hidden, _lastHiddenTypes);
    if (!changed) return;
    _lastMaxAge = maxAge;
    _lastHiddenTypes = hidden;
    _lastShowTracks = showTracks;
    _lastShowWeatherOverlay = showWeather;
    _lastWeatherRadiusKm = weatherRadiusKm;
    _lastWeatherMaxAgeMinutes = weatherMaxAge;
    _rebuildMarkers();
  }

  void _onTxEvent(TxEvent event) {
    if (!mounted) return;
    // A refused transmission drops the link and reconnects, which would
    // otherwise replace the pairing banner within seconds.
    if (event is! TxEventUnlicensed &&
        (_pairing || (_unpairedTnc != null && !_pairingDismissed))) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearMaterialBanners();

    // Routing is now unconditional Serial > BLE > APRS-IS; the banners just
    // surface the transition so the user knows which path is live.
    // TODO(ios): use Cupertino-styled banner
    switch (event) {
      case TxEventTncDisconnected():
        _showBanner(
          messenger,
          _aprsIsConnected()
              ? 'TNC disconnected — using APRS-IS'
              : 'TNC disconnected',
        );
      case TxEventTncReconnected():
        _showBanner(messenger, 'TNC connected — using RF');
      case TxEventUnlicensed():
        _showBanner(
          messenger,
          'Transmit blocked: receive-only mode is on. Enable it in '
          'Settings → My Station to send beacons and messages.',
          actionLabel: 'Settings',
          onAction: () {
            messenger.clearMaterialBanners();
            Navigator.push(
              context,
              buildPlatformRoute((_) => const SettingsScreen()),
            );
          },
        );
    }
  }

  /// Shows or removes the pairing banner as the BLE connection finds out that
  /// its TNC may need pairing. A pairing that stopped working is left to the
  /// Connection screen, which has more than one way out of it.
  void _onBleChanged() {
    if (!mounted || _pairing) return;
    final issue = _ble?.pairingIssue;
    final unpaired = issue?.kind == BlePairingIssueKind.missing ? issue : null;
    if (unpaired == _unpairedTnc) return;
    final wasShown = _unpairedTnc != null && !_pairingDismissed;
    _unpairedTnc = unpaired;
    _pairingDismissed = false;
    if (unpaired != null) {
      _showPairingBanner(unpaired);
    } else if (wasShown) {
      ScaffoldMessenger.of(context).clearMaterialBanners();
    }
  }

  void _showPairingBanner(BlePairingIssue tnc, {bool failed = false}) {
    final messenger = ScaffoldMessenger.of(context);
    final name = _tncName(tnc);
    messenger.clearMaterialBanners();
    _showBanner(
      messenger,
      "${failed ? "Pairing didn't finish. " : ''}"
      '$name may need pairing before it can transmit. Put it in pairing mode, '
      'then tap Pair.',
      actionLabel: 'Pair',
      onAction: () => _pairTnc(tnc),
      onDismiss: () => _pairingDismissed = true,
    );
  }

  Future<void> _pairTnc(BlePairingIssue tnc) async {
    final ble = _ble;
    if (ble == null || _pairing) return;
    final messenger = ScaffoldMessenger.of(context);
    _pairing = true;
    messenger.clearMaterialBanners();
    _showBanner(
      messenger,
      'Pairing with ${_tncName(tnc)}… Accept each prompt from your phone.',
    );
    var paired = false;
    try {
      await ble.repair();
      paired = ble.isConnected;
    } catch (e) {
      debugPrint('MapScreen: pairing failed: $e');
    } finally {
      _pairing = false;
    }
    if (!mounted) return;
    final issue = ble.pairingIssue;
    _unpairedTnc = issue?.kind == BlePairingIssueKind.missing ? issue : null;
    _pairingDismissed = false;
    if (_unpairedTnc case final unpaired?) {
      _showPairingBanner(unpaired, failed: true);
      return;
    }
    messenger.clearMaterialBanners();
    if (paired) _showBanner(messenger, '${_tncName(tnc)} is connected');
  }

  static String _tncName(BlePairingIssue tnc) =>
      (tnc.name ?? '').isEmpty ? 'Your TNC' : tnc.name!;

  void _onBeaconingEvent(BeaconingEvent event) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearMaterialBanners();
    switch (event) {
      case BeaconingEventGpsUnsupported():
        _showBanner(
          messenger,
          'GPS isn\'t available on this platform. Switch the position source '
          'to Manual in Settings → My Station to beacon.',
          actionLabel: 'Settings',
          onAction: () {
            messenger.clearMaterialBanners();
            Navigator.push(
              context,
              buildPlatformRoute((_) => const SettingsScreen()),
            );
          },
        );
    }
  }

  void _showBanner(
    ScaffoldMessengerState messenger,
    String content, {
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onDismiss,
  }) {
    messenger.showMaterialBanner(
      MaterialBanner(
        content: Text(content),
        actions: [
          if (actionLabel != null && onAction != null)
            TextButton(onPressed: onAction, child: Text(actionLabel)),
          TextButton(
            onPressed: () {
              onDismiss?.call();
              messenger.clearMaterialBanners();
            },
            child: const Text('Dismiss'),
          ),
        ],
      ),
    );
  }

  bool _aprsIsConnected() {
    final conn = context.read<ConnectionRegistry>().byId('aprs_is');
    return conn?.isConnected ?? false;
  }

  void _onMapMoveEnd(MapEventMoveEnd event) {
    _filterDebounce?.cancel();
    _filterDebounce = Timer(const Duration(milliseconds: 500), () {
      final camera = event.camera;
      final center = camera.center;
      final zoom = camera.zoom;
      debugPrint('Filter update: bounds=${camera.visibleBounds}');
      final aprsIsConn = context.read<ConnectionRegistry>().byId('aprs_is');
      if (aprsIsConn is AprsIsConnection) {
        aprsIsConn.updateFilter(unclippedBox(camera.visibleBounds));
      }
      SharedPreferences.getInstance().then((prefs) {
        prefs.setDouble('map_last_lat', center.latitude);
        prefs.setDouble('map_last_lon', center.longitude);
        prefs.setDouble('map_last_zoom', zoom);
      });
    });
  }

  void _onStationsUpdated(Map<String, Station> stations) {
    // Debounce data-arrival rebuilds — in a busy APRS-IS feed, packets arrive
    // faster than the render rate. We coalesce rapid updates into one rebuild.
    _markerDebounce?.cancel();
    _markerDebounce = Timer(const Duration(milliseconds: 300), _rebuildMarkers);
  }

  /// Immediately rebuilds cluster markers at the current camera zoom level.
  ///
  /// Called directly from zoom-change paths (_onMapMoveEnd, _zoomToCluster)
  /// so that cluster recalculation is not blocked by a pending data-arrival
  /// debounce that may never fire in a busy packet stream.
  void _rebuildMarkers() {
    if (!mounted) return;
    // Publish to the notifier instead of calling setState: only MeridianMap's
    // marker/polyline/overlay ValueListenableBuilders rebuild — not this
    // screen's scaffold, AppBar, FABs, or filter chips (#51).
    final visible = _visibleStations();
    final clusters = _clusterStations(visible);
    final markers = clusters
        .map(
          (g) => g.stations.length == 1
              ? _buildMarker(g.stations.first)
              : _buildClusterMarker(g),
        )
        .toList();
    _renderData.value = MapRenderData(
      markers: markers,
      trackPolylines: _buildTrackPolylines(visible),
      visibleStationCount: visible.length,
      totalStationCount: _service.currentStations.length,
      nearestWxStation: _nearestWeatherStation(),
    );
  }

  /// Returns the subset of stations that pass the current display filters,
  /// sorted ascending by [Station.lastHeard] so newest render on top.
  ///
  /// This is a **view filter only** — no station data is deleted.
  List<Station> _visibleStations() {
    final maxAge = _service.stationMaxAgeMinutes;
    final cutoff = maxAge != null
        ? DateTime.now().toUtc().subtract(Duration(minutes: maxAge))
        : null;
    final hidden = _service.hiddenTypes;
    return _service.currentStations.values
        .where((s) => cutoff == null || !s.lastHeard.toUtc().isBefore(cutoff))
        .where((s) => !hidden.contains(s.type))
        .toList()
      ..sort((a, b) => a.lastHeard.compareTo(b.lastHeard));
  }

  List<Polyline> _buildTrackPolylines(List<Station> visible) {
    const trackColor = Color(
      0xFFE040FB,
    ); // magenta (Material purple-accent-200)
    final maxAge = _service.stationMaxAgeMinutes;
    final cutoff = maxAge != null
        ? DateTime.now().toUtc().subtract(Duration(minutes: maxAge))
        : null;
    return visible
        .where((s) => s.positionHistory.isNotEmpty)
        .map((s) {
          final pts = cutoff == null
              ? s.positionHistory
              : s.positionHistory
                    .where((p) => !p.timestamp.toUtc().isBefore(cutoff))
                    .toList();
          if (pts.isEmpty) return null;
          return Polyline(
            points: [...pts.map((p) => p.position), LatLng(s.lat, s.lon)],
            color: trackColor,
            strokeWidth: 3.0,
          );
        })
        .whereType<Polyline>()
        .toList();
  }

  /// Returns the nearest weather [Station] within the configured radius of the
  /// current map center, or null if the overlay is disabled or no WX station
  /// is in range.
  Station? _nearestWeatherStation() {
    if (!_service.showWeatherOverlay) return null;
    LatLng center;
    try {
      center = _mapController.camera.center;
    } catch (_) {
      center = LatLng(widget.initialLat, widget.initialLon);
    }
    final cutoff = DateTime.now().toUtc().subtract(
      Duration(minutes: _service.weatherOverlayMaxAgeMinutes),
    );
    const dist = Distance();
    Station? nearest;
    double nearestKm = _service.weatherOverlayRadiusKm.toDouble();
    for (final s in _service.currentStations.values) {
      if (s.type != StationType.weather) continue;
      if (s.lastHeard.toUtc().isBefore(cutoff)) continue;
      final km = dist.as(LengthUnit.Kilometer, center, LatLng(s.lat, s.lon));
      if (km < nearestKm) {
        nearestKm = km;
        nearest = s;
      }
    }
    return nearest;
  }

  /// Returns a short label string when [maxAge] is non-default (not 60 min),
  /// or null when no chip should be shown.
  String? _activeFilterLabel(int? maxAge) {
    if (maxAge == 60) return null; // default — no chip
    if (maxAge == null) return 'No limit';
    if (maxAge < 60) return '$maxAge min';
    final hours = maxAge ~/ 60;
    return '${hours}h';
  }

  void _openFilterPanel() {
    final stationService = context.read<StationService>();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => MeridianBottomSheet(
        child: MapFilterPanel(
          currentMaxAgeMinutes: stationService.stationMaxAgeMinutes,
          showTracks: _service.showTracks,
          onMaxAgeChanged: (v) => stationService.setStationMaxAgeMinutes(v),
          onShowTracksChanged: (v) => _service.setShowTracks(v),
          visibleStationCount: _renderData.value.visibleStationCount,
          totalStationCount: _renderData.value.totalStationCount,
          currentHiddenTypes: stationService.hiddenTypes,
          onHiddenTypesChanged: (types) => stationService.setHiddenTypes(types),
        ),
      ),
    );
  }

  /// Opacity for a station marker: full for most of the filter window, fading
  /// to 30 % only in the last 10 % of the configured max-age window.
  double _markerOpacity(Station s) {
    final maxAge = _service.stationMaxAgeMinutes;
    if (maxAge == null) return 1.0;
    final ageMins =
        DateTime.now()
            .toUtc()
            .difference(s.lastHeard.toUtc())
            .inSeconds
            .toDouble() /
        60.0;
    final fadeStart = maxAge * 0.9;
    if (ageMins <= fadeStart) return 1.0;
    final t = (ageMins - fadeStart) / (maxAge - fadeStart);
    return (1.0 - t * 0.7).clamp(0.3, 1.0);
  }

  Marker _buildMarker(Station s) => Marker(
    point: LatLng(s.lat, s.lon),
    width: 44,
    height: 44,
    rotate: true,
    child: Semantics(
      button: true,
      label:
          '${s.callsign}, '
          '${SymbolResolver.symbolName(s.symbolTable, s.symbolCode)}',
      child: GestureDetector(
        onTap: () => showModalBottomSheet(
          context: context,
          builder: (_) => StationInfoSheet(station: s),
        ),
        child: Tooltip(
          message: s.callsign,
          excludeFromSemantics: true,
          child: Opacity(
            opacity: _markerOpacity(s),
            child: AprsSymbolWidget(
              symbolTable: s.symbolTable,
              symbolCode: s.symbolCode,
              size: 44,
            ),
          ),
        ),
      ),
    ),
  );

  // ---------------------------------------------------------------------------
  // Clustering
  // ---------------------------------------------------------------------------

  /// Geographic clustering radius in degrees, equivalent to ~26 screen pixels
  /// at the current zoom level — the 40 % linear overlap threshold for 44 px
  /// markers. Two markers cluster only when their centres are within
  /// 44 × (1 − 0.4) = 26.4 px of each other.
  ///
  /// Derived from the tile-pixel relationship: 1° ≈ 0.711 × 2^zoom pixels,
  /// so N px ≈ (N / 0.711) / 2^zoom degrees.
  /// 26.4 / 0.711 ≈ 37.1, rounded down to 37.
  ///
  /// Example values:
  ///   zoom 10 → ~0.036° (~4.0 km)
  ///   zoom 12 → ~0.009° (~1.0 km)
  ///   zoom 14 → ~0.002° (~250 m)
  double get _clusterRadiusDegrees {
    double zoom;
    try {
      zoom = _mapController.camera.zoom;
    } catch (_) {
      zoom = 9.0;
    }
    return 37.0 / math.pow(2, zoom);
  }

  /// Greedy O(n²) geographic cluster grouping.
  List<_ClusterGroup> _clusterStations(List<Station> stations) {
    final radius = _clusterRadiusDegrees;
    final groups = <_ClusterGroup>[];
    outer:
    for (final s in stations) {
      for (final g in groups) {
        final c = g.center;
        if ((s.lat - c.latitude).abs() + (s.lon - c.longitude).abs() < radius) {
          g.stations.add(s);
          continue outer;
        }
      }
      groups.add(_ClusterGroup([s]));
    }
    return groups;
  }

  Marker _buildClusterMarker(_ClusterGroup g) => Marker(
    point: g.center,
    width: 48,
    height: 48,
    rotate: true,
    child: Semantics(
      button: true,
      label: '${g.stations.length} stations',
      child: GestureDetector(
        onTapUp: (d) => _showClusterPopover(d.globalPosition, g.stations),
        child: ExcludeSemantics(
          child: _ClusterWidget(
            typeCounts: g.typeCounts,
            count: g.stations.length,
          ),
        ),
      ),
    ),
  );

  void _showClusterPopover(Offset globalPos, List<Station> stations) {
    final box = context.findRenderObject()! as RenderBox;
    final local = box.globalToLocal(globalPos);
    showMenu<Station>(
      context: context,
      position: RelativeRect.fromSize(
        Rect.fromLTWH(local.dx, local.dy, 1, 1),
        box.size,
      ),
      items: stations
          .map(
            (s) => PopupMenuItem<Station>(
              value: s,
              child: Row(
                children: [
                  AprsSymbolWidget(
                    symbolTable: s.symbolTable,
                    symbolCode: s.symbolCode,
                    size: 28,
                    semanticLabel: SymbolResolver.symbolName(
                      s.symbolTable,
                      s.symbolCode,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    s.callsign,
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ],
              ),
            ),
          )
          .toList(),
    ).then((selected) {
      if (selected != null && mounted) {
        showModalBottomSheet(
          context: context,
          builder: (_) => StationInfoSheet(station: selected),
        );
      }
    });
  }

  void _dropPin(LatLng location) {
    setState(() => _pinLocation = location);
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => _PinDropSheet(location: location),
    ).whenComplete(() {
      if (mounted) setState(() => _pinLocation = null);
    });
  }

  void _toggleNorthUp() {
    HapticFeedback.lightImpact();
    setState(() => _northUpLocked = !_northUpLocked);
    if (_northUpLocked) _mapController.rotate(0);
  }

  void _navigateToSettings() {
    Navigator.push(context, buildPlatformRoute((_) => const SettingsScreen()));
  }

  @override
  Widget build(BuildContext context) {
    final themeController = context.watch<ThemeController>();
    final brightness = switch (themeController.themeMode) {
      ThemeMode.light => Brightness.light,
      ThemeMode.dark => Brightness.dark,
      ThemeMode.system => MediaQuery.of(context).platformBrightness,
    };

    // select, not watch: this build() only needs three display settings to
    // label/badge the filter chrome. StationService notifies per packet, so a
    // watch here would re-run build() (and rebuild the whole scaffold) on every
    // packet. We select the derived *values* — never the hiddenTypes Set, whose
    // getter allocates a fresh `Set.unmodifiable` each call and would defeat the
    // record's value equality. The markers themselves flow through _renderData
    // (#51).
    final (maxAge, hasHiddenTypes, showTracks) = context
        .select<StationService, (int?, bool, bool)>(
          (s) =>
              (s.stationMaxAgeMinutes, s.hiddenTypes.isNotEmpty, s.showTracks),
        );

    // Show an active-filter chip when the time window is non-default (≠60 min).
    final activeFilterLabel = _activeFilterLabel(maxAge);

    // Badge the filter FAB when any filter deviates from defaults (60 min,
    // all types visible, tracks on).
    final isFilterActive = maxAge != 60 || hasHiddenTypes || !showTracks;

    // Pin marker: shown while a long-press pin sheet is open. Passed as a
    // transient overlay; the station markers are composed in MeridianMap from
    // _renderData so this screen does not rebuild them per packet.
    final overlayMarkers = _pinLocation != null
        ? [
            Marker(
              point: _pinLocation!,
              width: 40,
              height: 48,
              child: const Icon(
                Icons.location_pin,
                color: Colors.red,
                size: 40,
              ),
            ),
          ]
        : const <Marker>[];

    return ResponsiveLayout(
      service: _service,
      mapController: _mapController,
      renderData: _renderData,
      overlayMarkers: overlayMarkers,
      tileUrl: _tileProvider.tileUrl(brightness),
      meridianTileProvider: _tileProvider,
      onNavigateToSettings: _navigateToSettings,
      initialCenter: LatLng(widget.initialLat, widget.initialLon),
      initialZoom: widget.initialZoom,
      northUpLocked: _northUpLocked,
      onToggleNorthUp: _toggleNorthUp,
      showTracks: showTracks,
      onOpenFilterPanel: _openFilterPanel,
      activeFilterLabel: activeFilterLabel,
      isFilterActive: isFilterActive,
      onMapLongPress: _dropPin,
    );
  }
}

// ---------------------------------------------------------------------------
// Cluster support types
// ---------------------------------------------------------------------------

/// A group of nearby stations that should be rendered as a single cluster
/// marker.
class _ClusterGroup {
  _ClusterGroup(List<Station> initial) : stations = List.of(initial);

  final List<Station> stations;

  LatLng get center {
    final lat =
        stations.map((s) => s.lat).reduce((a, b) => a + b) / stations.length;
    final lon =
        stations.map((s) => s.lon).reduce((a, b) => a + b) / stations.length;
    return LatLng(lat, lon);
  }

  Map<StationType, int> get typeCounts => stations.fold({}, (m, s) {
    m[s.type] = (m[s.type] ?? 0) + 1;
    return m;
  });
}

/// Circular cluster bubble with a colored arc ring indicating type breakdown.
class _ClusterWidget extends StatelessWidget {
  const _ClusterWidget({required this.typeCounts, required this.count});

  final Map<StationType, int> typeCounts;
  final int count;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      foregroundPainter: _ClusterRingPainter(
        typeCounts: typeCounts,
        total: count,
      ),
      child: Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Theme.of(context).colorScheme.surface,
          boxShadow: const [BoxShadow(blurRadius: 4, color: Colors.black26)],
        ),
        alignment: Alignment.center,
        child: Text(
          '$count',
          style: Theme.of(
            context,
          ).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.bold),
        ),
      ),
    );
  }
}

/// Draws colored arcs proportional to station type counts as a ring around
/// the cluster bubble.
class _ClusterRingPainter extends CustomPainter {
  const _ClusterRingPainter({required this.typeCounts, required this.total});

  final Map<StationType, int> typeCounts;
  final int total;

  static Color _colorFor(StationType t) => switch (t) {
    StationType.weather => Colors.blue,
    StationType.mobile => Colors.green,
    StationType.fixed => Colors.grey,
    StationType.object => Colors.orange,
    StationType.other => Colors.purple,
  };

  @override
  void paint(Canvas canvas, Size size) {
    const strokeWidth = 6.0;
    const gapFraction = 0.015; // fraction of full circle per gap
    final radius = (size.width / 2) - strokeWidth / 2;
    final center = Offset(size.width / 2, size.height / 2);
    final rect = Rect.fromCircle(center: center, radius: radius);

    final entries = typeCounts.entries.where((e) => e.value > 0).toList();
    if (entries.isEmpty) return;

    // Total gap reduces arc space proportionally.
    final totalGap = gapFraction * entries.length * 2 * math.pi;
    final arcSpace = 2 * math.pi - totalGap;
    final gapAngle = totalGap / entries.length;

    var startAngle = -math.pi / 2; // top of circle
    for (final entry in entries) {
      final sweepAngle = (entry.value / total) * arcSpace;
      final paint = Paint()
        ..color = _colorFor(entry.key)
        ..strokeWidth = strokeWidth
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(rect, startAngle, sweepAngle, false, paint);
      startAngle += sweepAngle + gapAngle;
    }
  }

  @override
  bool shouldRepaint(_ClusterRingPainter old) =>
      old.typeCounts != typeCounts || old.total != total;
}

/// Bottom sheet shown when the user long-presses on the map to drop a pin.
/// Displays coordinates, Maidenhead grid square, and distance from the
/// operator's location (manual coords or GPS fix).
class _PinDropSheet extends StatelessWidget {
  const _PinDropSheet({required this.location});

  final LatLng location;

  String get _decimalCoordText {
    final lat = location.latitude.toStringAsFixed(5);
    final lon = location.longitude.toStringAsFixed(5);
    return '$lat, $lon';
  }

  /// Formats a decimal degree value as DMS with compass direction.
  static String _dms(double deg, {required bool isLat}) {
    final d = deg.abs().floor();
    final mFull = (deg.abs() - d) * 60;
    final m = mFull.floor();
    final s = ((mFull - m) * 60).round();
    final dir = isLat ? (deg >= 0 ? 'N' : 'S') : (deg >= 0 ? 'E' : 'W');
    return '$d° $m\' $s" $dir';
  }

  String get _dmsText {
    final lat = _dms(location.latitude, isLat: true);
    final lon = _dms(location.longitude, isLat: false);
    return '$lat  $lon';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final imperial = context.watch<StationService>().useImperialUnits;

    final grid = maidenheadLocator(location.latitude, location.longitude);
    final operatorPosition = resolveOperatorLocation(context);

    double? distKm;
    if (operatorPosition != null) {
      distKm = const Distance().as(
        LengthUnit.Kilometer,
        operatorPosition,
        location,
      );
    }

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Drag handle
            Center(
              child: Container(
                width: 32,
                height: 4,
                margin: const EdgeInsets.only(bottom: 20),
                decoration: BoxDecoration(
                  color: colorScheme.onSurfaceVariant.withAlpha(80),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // Title row
            Row(
              children: [
                const Icon(Icons.location_pin, color: Colors.red, size: 20),
                const SizedBox(width: 8),
                Text(
                  'Dropped Pin',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            // Decimal coordinates
            _InfoRow(
              icon: Icons.my_location,
              label: _decimalCoordText,
              colorScheme: colorScheme,
              textTheme: theme.textTheme,
              mono: true,
            ),

            const SizedBox(height: 4),

            // DMS coordinates
            _InfoRow(
              icon: Icons.explore,
              label: _dmsText,
              colorScheme: colorScheme,
              textTheme: theme.textTheme,
              mono: true,
            ),

            const SizedBox(height: 4),

            // Maidenhead grid square
            _InfoRow(
              icon: Icons.grid_on,
              label: 'Grid $grid',
              colorScheme: colorScheme,
              textTheme: theme.textTheme,
            ),

            // Distance from map center
            if (distKm != null) ...[
              const SizedBox(height: 4),
              _InfoRow(
                icon: Icons.straighten,
                label: formatDistance(distKm, imperial: imperial),
                colorScheme: colorScheme,
                textTheme: theme.textTheme,
              ),
            ],

            const SizedBox(height: 16),

            // Copy button
            SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                icon: const Icon(Icons.copy),
                label: const Text('Copy coordinates'),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: _decimalCoordText));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Coordinates copied'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                  Navigator.of(context).pop();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.icon,
    required this.label,
    required this.colorScheme,
    required this.textTheme,
    this.mono = false,
  });

  final IconData icon;
  final String label;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: colorScheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Text(
          label,
          style:
              (mono
                      ? textTheme.bodyMedium?.copyWith(fontFamily: 'monospace')
                      : textTheme.bodyMedium)
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// Fallback tile provider used when no cached provider is supplied
/// (e.g. the onboarding path or tests). Uses flutter_map's built-in
/// NetworkTileProvider — no Dio client, no lingering timers.
class _UncachedTileProvider implements MeridianTileProvider {
  @override
  String tileUrl(Brightness brightness) {
    final style = brightness == Brightness.dark
        ? 'alidade_smooth_dark'
        : 'alidade_smooth';
    return 'https://tiles.stadiamaps.com/tiles/$style/{z}/{x}/{y}.png'
        '?api_key=${AppConfig.stadiaMapsApiKey}';
  }

  @override
  TileProvider buildTileProvider() => NetworkTileProvider();

  @override
  void dispose() {}
}
