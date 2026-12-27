import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:maplibre/maplibre.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_version.dart';

/// Loads map styles and tiles from OpenFreeMap (ADR-078).
///
/// OpenFreeMap puts the data version in its tile URLs, and MapLibre saves tiles
/// by URL, so an area downloaded for offline use would disappear when the map
/// picked up a newer version (#189). MapLibre therefore only ever sees
/// [stableTiles]; the version is filled in when a tile is requested.
class OpenFreeMap extends ChangeNotifier {
  OpenFreeMap({
    required SharedPreferences prefs,
    http.Client? client,
    this.host = 'https://tiles.openfreemap.org',
    DateTime Function() now = DateTime.now,
  }) : _prefs = prefs,
       _now = now,
       _client = client;

  static const lightStyle = 'https://tiles.openfreemap.org/styles/positron';
  static const darkStyle = 'https://tiles.openfreemap.org/styles/dark';

  /// The deepest zoom level that has tiles. Closer views stretch it.
  static const maxTileZoom = 14;

  static const _versionKey = 'openfreemap_data_version';
  static const _offlineOnlyKey = 'map_offline_only';

  static String styleFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkStyle : lightStyle;

  final SharedPreferences _prefs;
  final http.Client? _client;
  final DateTime Function() _now;
  final String host;

  String get _planet => '$host/planet';
  String get _stablePrefix => '$_planet/current/';

  /// The tile URL that MapLibre sees and saves tiles under. Changing it hides
  /// every area that users have downloaded.
  String get stableTiles => '$_stablePrefix{z}/{x}/{y}.pbf';

  Future<String?>? _version;

  /// The user's choice that maps use no data, only what is saved.
  bool get offlineOnly => _prefs.getBool(_offlineOnlyKey) ?? false;
  set offlineOnly(bool value) {
    if (value == offlineOnly) return;
    unawaited(_prefs.setBool(_offlineOnlyKey, value));
    MapLibreNetwork.offline = value;
    notifyListeners();
  }

  /// Whether maps can show only what is saved, by choice or because the map
  /// server could not be reached.
  bool get offline => offlineOnly || !_reachable;
  bool _reachable = true;

  void _setReachable(bool value) {
    if (value == _reachable) return;
    _reachable = value;
    notifyListeners();
  }

  DateTime? _checkedAt;

  /// Finds out whether the server can be reached, unless that was done
  /// recently. Meant to be called while the user moves the map: a timer would
  /// drain the battery of someone away from any network.
  Future<void> checkConnection() async {
    if (offlineOnly) return;
    final wait = _reachable
        ? const Duration(minutes: 1)
        : const Duration(seconds: 10);
    final last = _checkedAt;
    if (last != null && _now().difference(last).abs() < wait) return;
    await checkForNewData();
  }

  /// Applies to every map and offline download. Call before the first map,
  /// which takes the user agent when it starts.
  void configure() {
    MapLibreNetwork.userAgent =
        'MeridianAPRS/$kAppVersion (+https://meridianaprs.com)';
    MapLibreNetwork.resourceProvider = ResourceProvider(
      routes: [
        ResourceRoute(
          urlPrefix: _planet,
          kinds: const {MapResourceKind.source},
        ),
      ],
      callback: (_) => ResourceResponse.bytes(tileJson()),
    );
    MapLibreNetwork.requestTransform = transform;
    MapLibreNetwork.offline = offlineOnly;
  }

  /// Describes the tiles to MapLibre, in place of OpenFreeMap's own TileJSON.
  @visibleForTesting
  Uint8List tileJson() => utf8.encode(
    jsonEncode({
      'tilejson': '3.0.0',
      'tiles': [stableTiles],
      'minzoom': 0,
      'maxzoom': maxTileZoom,
    }),
  );

  /// Fills in the data version. Without one the URL goes out as it is, which
  /// OpenFreeMap answers with its current data.
  @visibleForTesting
  Future<RequestChange?> transform(String url, MapResourceKind kind) async {
    if (!url.startsWith(_stablePrefix)) return null;
    final version = await (_version ??= _loadVersion());
    if (version == null) return null;
    return RequestChange(
      url: '$_planet/$version/${url.substring(_stablePrefix.length)}',
    );
  }

  /// Has downloads from now on use the latest data. Returns false if the server
  /// can't be reached.
  Future<bool> checkForNewData() async {
    await (_version = _loadVersion());
    return _version != null; // Cleared when loading fails.
  }

  /// The current data version, or the last one seen when it can't be loaded.
  Future<String?> _loadVersion() async {
    _checkedAt = _now();
    final last = _prefs.getString(_versionKey);
    final client = _client ?? http.Client();
    try {
      final response = await client
          .get(Uri.parse(_planet))
          .timeout(const Duration(seconds: 5));
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      final tiles = (json['tiles'] as List).first as String;
      _setReachable(true);
      final version = RegExp(r'/planet/([^/{}]+)/\{z\}').firstMatch(tiles)?[1];
      if (version == null) return last;
      if (version != last) {
        await _prefs.setString(_versionKey, version);
        if (last != null) unawaited(_refreshBrowsedTiles());
      }
      return version;
    } on Object catch (e) {
      debugPrint('OpenFreeMap: could not load the data version: $e');
      _version = null; // Try again with the next tile.
      _setReachable(false);
      return last;
    } finally {
      if (_client == null) client.close();
    }
  }

  /// Has tiles kept from browsing checked again as they are shown. Tiles are
  /// served as valid for ten years, and the stable URL hides that they changed.
  Future<void> _refreshBrowsedTiles() async {
    try {
      if (!OfflineManager.isSupported) return;
      final manager = await OfflineManager.createInstance();
      try {
        await manager.invalidateAmbientCache();
      } finally {
        manager.dispose();
      }
    } on Object catch (e) {
      debugPrint('OpenFreeMap: could not refresh saved tiles: $e');
    }
  }
}
