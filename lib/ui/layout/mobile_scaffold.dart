import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../../map/meridian_tile_provider.dart';

import '../../core/connection/connection_registry.dart';
import '../../core/packet/station.dart';
import '../../screens/connection_screen.dart';
import '../../screens/messages_screen.dart';
import '../../screens/packet_log_screen.dart';
import '../../screens/station_list_screen.dart';
import '../../services/beaconing_service.dart';
import '../../services/message_service.dart';
import '../../services/station_service.dart';
import '../../services/station_settings_service.dart';
import '../widgets/beacon_fab.dart';
import '../widgets/connection_nav_icon.dart';
import '../widgets/meridian_status_pill.dart';
import '../widgets/meridian_wordmark.dart';
import '../widgets/station_info_sheet.dart';
import 'map_render_data.dart';
import 'meridian_map.dart';

// ---------------------------------------------------------------------------
// Provider-read convention (v0.19, Issue #57) — applies across the UI layer.
//
//  * `context.select<T, S>` / `Selector<T, S>` — when the widget only needs a
//    subset `S` of provider `T`. Rebuilds only when `S` changes by value, not
//    on every `T.notifyListeners()`. This is the DEFAULT for services that
//    notify frequently (e.g. StationService fires per packet; ConnectionRegistry
//    fires on every connection-state transition).
//  * `context.watch<T>` / `Consumer<T>` — only when the widget genuinely needs
//    to rebuild on ANY change to `T`.
//  * `context.read<T>` — for method calls / one-shot reads with no observation
//    (callbacks, initState). Never triggers a rebuild.
//
//  Selector equality is by value: the selected type must implement `==`
//  correctly. Primitives, records, and immutable value objects are safe;
//  mutable collections are only safe if the reference is stable between
//  notifies (do NOT allocate a fresh collection inside the selector).
// ---------------------------------------------------------------------------

/// Mobile (< 600 px) scaffold: full-screen map, FAB cluster, M3 Navigation Bar.
///
/// The [NavigationBar] at the bottom provides access to all primary
/// destinations. Content switches in-place via an [IndexedStack] so the
/// navigation bar remains visible on every tab.
class MobileScaffold extends StatefulWidget {
  const MobileScaffold({
    super.key,
    required this.service,
    required this.mapController,
    required this.renderData,
    required this.tileUrl,
    required this.meridianTileProvider,
    required this.onNavigateToSettings,
    this.overlayMarkers = const <Marker>[],
    this.initialCenter = const LatLng(39.0, -77.0),
    this.initialZoom = 9.0,
    this.northUpLocked = true,
    required this.onToggleNorthUp,
    this.showTracks = false,
    required this.onOpenFilterPanel,
    this.activeFilterLabel,
    this.isFilterActive = false,
    this.onMapLongPress,
  });

  final StationService service;
  final MapController mapController;
  final ValueListenable<MapRenderData> renderData;
  final List<Marker> overlayMarkers;
  final String tileUrl;
  final MeridianTileProvider meridianTileProvider;
  final VoidCallback onNavigateToSettings;
  final LatLng initialCenter;
  final double initialZoom;
  final bool northUpLocked;
  final VoidCallback onToggleNorthUp;
  final bool showTracks;
  final VoidCallback onOpenFilterPanel;
  final String? activeFilterLabel;
  final bool isFilterActive;
  final void Function(LatLng)? onMapLongPress;

  @override
  State<MobileScaffold> createState() => _MobileScaffoldState();
}

class _MobileScaffoldState extends State<MobileScaffold> {
  int _selectedIndex = 0;
  bool _locating = false;

  void _navigateToConnection() {
    setState(() => _selectedIndex = 4);
  }

  static String _aggregateLabel(ConnectionStatus s) => switch (s) {
    ConnectionStatus.connected => 'Connected',
    ConnectionStatus.connecting ||
    ConnectionStatus.reconnecting ||
    ConnectionStatus.waitingForDevice => 'Connecting\u2026',
    ConnectionStatus.error => 'Error',
    ConnectionStatus.disconnected => 'Not Connected',
  };

  void _onDestinationSelected(int index) {
    HapticFeedback.selectionClick();
    setState(() => _selectedIndex = index);
  }

  Future<void> _centerOnLocation() async {
    if (_locating) return;
    setState(() => _locating = true);
    try {
      // Try to check if location services work at all — desktop platforms
      // throw UnimplementedError if geolocator has no implementation.
      bool serviceEnabled;
      try {
        serviceEnabled = await Geolocator.isLocationServiceEnabled();
      } on UnimplementedError {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Location is not available on this platform.'),
          ),
        );
        return;
      }
      if (!serviceEnabled) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Location services are disabled.')),
        );
        return;
      }
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Location permission denied.')),
        );
        return;
      }
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      if (!mounted) return;
      widget.mapController.move(
        LatLng(position.latitude, position.longitude),
        13.0,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not get location: $e')));
    } finally {
      if (mounted) setState(() => _locating = false);
    }
  }

  void _showStationOnMap(Station station) {
    setState(() => _selectedIndex = 0);
    widget.mapController.move(LatLng(station.lat, station.lon), 13.0);
  }

  void _showOwnStation() {
    final settings = context.read<StationSettingsService>();
    final service = context.read<StationService>();

    if (settings.callsign.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Set your callsign in Settings first.')),
      );
      return;
    }

    final ownAddress = settings.fullAddress;
    final station = service.currentStations[ownAddress];

    if (station == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$ownAddress hasn\'t been heard yet.')),
      );
      return;
    }

    setState(() => _selectedIndex = 0);
    widget.mapController.move(LatLng(station.lat, station.lon), 13.0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showModalBottomSheet<void>(
        context: context,
        builder: (_) => StationInfoSheet(station: station),
      );
    });
  }

  /// Shows [mapAppBar] on the map. The other tabs bring their own app bar, so
  /// they get an empty one that fills the status bar area. Otherwise a banner
  /// and the tab's app bar would both leave room for it.
  PreferredSizeWidget _buildAppBar(AppBar mapAppBar) => PreferredSize(
    preferredSize: _selectedIndex == 0 ? mapAppBar.preferredSize : Size.zero,
    child: IndexedStack(
      index: _selectedIndex,
      children: [
        if (_selectedIndex == 0) mapAppBar else const SizedBox.shrink(),
        // One per tab, since each changes color when its own tab is scrolled.
        // Hidden tabs report scrolling too, for example when resized.
        for (var tab = 1; tab <= 4; tab++)
          AppBar(
            toolbarHeight: 0,
            notificationPredicate: (notification) =>
                defaultScrollNotificationPredicate(notification) &&
                notification.context
                        ?.findAncestorWidgetOfExactType<_Tab>()
                        ?.index ==
                    tab,
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    // Only the aggregate status + isAnyConnected drive this scaffold's chrome
    // and map — select them as a record so we rebuild on connection-state
    // transitions only, not on every ConnectionRegistry notify (#57).
    final (status, isAnyConnected, txRejected) = context
        .select<ConnectionRegistry, (ConnectionStatus, bool, bool)>(
          (r) => (r.aggregateStatus, r.isAnyConnected, r.isAnyTxRejected),
        );
    final settingsButton = [
      IconButton(
        icon: const Icon(Symbols.settings),
        tooltip: 'Settings',
        onPressed: widget.onNavigateToSettings,
      ),
      const SizedBox(width: 4),
    ];
    final statusPill = MeridianStatusPill(
      status: status,
      label: _aggregateLabel(status),
      warning: txRejected ? 'Login failed' : null,
      onTap: _navigateToConnection,
    );
    return Scaffold(
      appBar: _buildAppBar(
        AppBar(
          // The map doesn't scroll, but the hidden tabs do.
          notificationPredicate: (_) => false,
          title: const MeridianWordmark.horizontal(height: 40),
          actions: [statusPill, ...settingsButton],
        ),
      ),
      bottomNavigationBar: Builder(
        builder: (context) {
          final unread = context.watch<MessageService>().totalUnread;
          return NavigationBar(
            selectedIndex: _selectedIndex,
            onDestinationSelected: _onDestinationSelected,
            labelBehavior: NavigationDestinationLabelBehavior.onlyShowSelected,
            destinations: [
              const NavigationDestination(
                icon: Icon(Symbols.map),
                selectedIcon: Icon(Symbols.map),
                label: 'Map',
              ),
              const NavigationDestination(
                icon: Icon(Symbols.list_alt),
                selectedIcon: Icon(Symbols.list_alt),
                label: 'Log',
              ),
              const NavigationDestination(
                icon: Icon(Symbols.people),
                selectedIcon: Icon(Symbols.people),
                label: 'Stations',
              ),
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: unread > 0,
                  label: Text('$unread'),
                  child: const Icon(Symbols.chat),
                ),
                selectedIcon: Badge(
                  isLabelVisible: unread > 0,
                  label: Text('$unread'),
                  child: const Icon(Symbols.chat),
                ),
                label: 'Messages',
              ),
              const NavigationDestination(
                icon: ConnectionNavIcon(),
                selectedIcon: ConnectionNavIcon(),
                label: 'Connection',
              ),
            ],
          );
        },
      ),
      body: IndexedStack(
        index: _selectedIndex,
        children: [
          // Index 0 — Map with FAB cluster.
          Stack(
            children: [
              MeridianMap(
                mapController: widget.mapController,
                renderData: widget.renderData,
                overlayMarkers: widget.overlayMarkers,
                tileUrl: widget.tileUrl,
                tileProvider: widget.meridianTileProvider.buildTileProvider(),
                connectionStatus: status,
                initialCenter: widget.initialCenter,
                initialZoom: widget.initialZoom,
                northUpLocked: widget.northUpLocked,
                isAnyConnected: isAnyConnected,
                onNotConnectedTap: _navigateToConnection,
                showTracks: widget.showTracks,
                activeFilterLabel: widget.activeFilterLabel,
                onActiveFilterTap: widget.onOpenFilterPanel,
                showCountChip: false,
                onMapLongPress: widget.onMapLongPress,
              ),
              // FAB cluster — bottom-right above navigation bar.
              SafeArea(
                child: Align(
                  alignment: Alignment.bottomRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 16, bottom: 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        // Secondary FABs row.
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Badge(
                              isLabelVisible: widget.isFilterActive,
                              smallSize: 8,
                              child: FloatingActionButton.small(
                                heroTag: 'filter_fab',
                                onPressed: widget.onOpenFilterPanel,
                                tooltip: 'Map filters',
                                child: const Icon(Symbols.filter_list),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FloatingActionButton.small(
                              heroTag: 'north_up_fab',
                              onPressed: widget.onToggleNorthUp,
                              tooltip: widget.northUpLocked
                                  ? 'North Up (locked) — tap to unlock'
                                  : 'Free rotation — tap to lock North Up',
                              child: Icon(
                                widget.northUpLocked
                                    ? Symbols.navigation
                                    : Symbols.explore,
                              ),
                            ),
                            if (context.select<StationSettingsService, bool>(
                              (s) => s.isLicensed,
                            )) ...[
                              const SizedBox(width: 8),
                              FloatingActionButton.small(
                                heroTag: 'my_station_fab',
                                onPressed: _showOwnStation,
                                tooltip: 'Find my station',
                                child: const Icon(Symbols.person_pin),
                              ),
                            ],
                            const SizedBox(width: 8),
                            FloatingActionButton.small(
                              heroTag: 'center_fab',
                              onPressed: _locating ? null : _centerOnLocation,
                              tooltip: 'Center on my location',
                              child: _locating
                                  ? SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator.adaptive(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Symbols.my_location),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        // Primary beacon FAB — hidden in receive-only mode
                        // since every tap would be silently rejected at the
                        // TX gate.
                        Builder(
                          builder: (ctx) {
                            final isLicensed = ctx
                                .select<StationSettingsService, bool>(
                                  (s) => s.isLicensed,
                                );
                            if (!isLicensed) return const SizedBox.shrink();
                            final beaconing = ctx.watch<BeaconingService>();
                            final reg = ctx.watch<ConnectionRegistry>();
                            final noTarget =
                                beaconing.isActive &&
                                !reg.all.any(
                                  (c) => c.beaconingEnabled && c.isConnected,
                                );
                            final callbacks = beaconFabCallbacksFor(
                              ctx,
                              beaconing,
                            );
                            return BeaconFAB(
                              isBeaconing: beaconing.isActive,
                              mode: beaconing.mode,
                              lastBeaconAt: beaconing.lastBeaconAt,
                              noBeaconTarget: noTarget,
                              onTap: callbacks.onTap,
                              onLongPress: callbacks.onLongPress,
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),

          // Index 1 — Packet log.
          _Tab(
            index: 1,
            child: PacketLogScreen(
              service: widget.service,
              appBarActions: [statusPill, ...settingsButton],
            ),
          ),

          // Index 2 — Station list.
          _Tab(
            index: 2,
            child: StationListScreen(
              service: widget.service,
              onShowOnMap: _showStationOnMap,
              appBarStatus: statusPill,
              appBarActions: settingsButton,
            ),
          ),

          // Index 3 — Messages.
          _Tab(
            index: 3,
            child: MessagesScreen(
              appBarActions: [statusPill, ...settingsButton],
            ),
          ),

          // Index 4 — Connection.
          // It shows the status of each connection itself.
          _Tab(
            index: 4,
            child: ConnectionScreen(appBarActions: settingsButton),
          ),
        ],
      ),
    );
  }
}

/// Marks which tab a scroll notification comes from.
class _Tab extends StatelessWidget {
  const _Tab({required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}
