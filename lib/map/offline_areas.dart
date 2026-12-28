import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:maplibre/maplibre.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/connection/lat_lng_box.dart';
import 'open_free_map.dart';

/// How many map tiles cover [box], over all zoom levels. The box may pass ±180
/// where it crosses the antimeridian.
int offlineTileCount(LatLngBox box) {
  var total = 0;
  for (var z = 0; z <= OpenFreeMap.maxTileZoom; z++) {
    final n = 1 << z;
    int x(double lon) => ((lon + 180) / 360 * n).floor();
    int y(double lat) {
      final r = lat.clamp(-85.05, 85.05) * math.pi / 180;
      final m = math.log(math.tan(r) + 1 / math.cos(r));
      return ((1 - m / math.pi) / 2 * n).floor().clamp(0, n - 1);
    }

    final columns = math.min(n, x(box.east) - x(box.west) + 1);
    total += columns * (y(box.south) - y(box.north) + 1);
  }
  return total;
}

/// A part of the map that the user saved for use without a network.
@immutable
class OfflineArea {
  const OfflineArea({
    required this.id,
    required this.name,
    required this.box,
    required this.savedAt,
    required this.bytes,
    required this.ready,
  });

  final String id;
  final String name;
  final LatLngBox box;

  /// When it was last downloaded in full, or null if it never was.
  final DateTime? savedAt;

  /// The size of its map data.
  final int bytes;

  /// Whether all of it can be shown offline. An update that did not finish
  /// leaves it so, with some of the older data.
  final bool ready;

  /// Whether any of it lies within [other]. Either may pass ±180.
  bool overlaps(LatLngBox other) =>
      box.south < other.north &&
      box.north > other.south &&
      [-360, 0, 360].any(
        (turn) => box.west + turn < other.east && box.east + turn > other.west,
      );
}

/// A map area from a restored backup, which has only the name and the place.
/// The user has to start its download, as OpenFreeMap asks (ADR-078).
class AreaToSave {
  const AreaToSave({required this.name, required this.box});

  factory AreaToSave.fromJson(Map<String, Object?> json) => AreaToSave(
    name: json['name'] as String,
    box: LatLngBox(
      north: (json['north'] as num).toDouble(),
      south: (json['south'] as num).toDouble(),
      east: (json['east'] as num).toDouble(),
      west: (json['west'] as num).toDouble(),
    ),
  );

  final String name;
  final LatLngBox box;

  Map<String, Object> toJson() => {
    'name': name,
    'north': box.north,
    'south': box.south,
    'east': box.east,
    'west': box.west,
  };
}

/// The size of the file that MapLibre keeps all maps in.
Future<int> _databaseSize() async {
  final directory = await getApplicationSupportDirectory();
  var total = 0;
  await for (final entry in directory.list()) {
    if (entry is File &&
        entry.uri.pathSegments.last.startsWith('maplibre_native.db')) {
      total += await entry.length();
    }
  }
  return total;
}

enum OfflineAreaProblem {
  /// The network is gone. The download goes on when it is back.
  connection,

  /// The map server has a problem. The download tries again by itself.
  server,

  /// Stopped: the area is over a limit of OpenFreeMap.
  tooLarge,

  /// Stopped: nothing arrives, or it can't be stored.
  stalled,

  /// An update did not start because the map server can't be reached.
  updateUnavailable,
}

/// Downloads, lists, updates and deletes [OfflineArea]s.
///
/// Each area is two MapLibre regions, one per style, so that the theme can
/// change offline. They share their tiles. The regions' metadata says which
/// area they belong to.
class OfflineAreas extends ChangeNotifier {
  OfflineAreas({
    required Future<bool> Function() checkForNewData,
    Future<OfflineManager> Function() createManager =
        OfflineManager.createInstance,
    Future<int> Function() storageSize = _databaseSize,
    this.stallCheck = const Duration(seconds: 10),
    this.styles = const [OpenFreeMap.lightStyle, OpenFreeMap.darkStyle],
    DateTime Function() now = DateTime.now,
    SharedPreferences? prefs,
  }) : _prefs = prefs,
       _toSave = _readToSave(prefs),
       _checkForNewData = checkForNewData,
       _createManager = createManager,
       _storageSize = storageSize,
       _now = now;

  /// OpenFreeMap's limits for one download (ADR-078).
  static const maxTiles = 3000;
  static const maxBytes = 50 * 1000 * 1000;

  final Future<bool> Function() _checkForNewData;
  final Future<OfflineManager> Function() _createManager;
  final Future<int> Function() _storageSize;
  final List<String> styles;

  /// How often to look for a stalled download. Six quiet checks in a row stop
  /// it.
  final Duration stallCheck;
  final DateTime Function() _now;

  final SharedPreferences? _prefs;
  static const _toSaveKey = 'offline_areas_to_save';

  /// Areas from a restored backup that are not saved on this device yet.
  List<AreaToSave> get toSave => _toSave;
  List<AreaToSave> _toSave;

  static List<AreaToSave> _readToSave(SharedPreferences? prefs) {
    try {
      return [
        for (final area
            in jsonDecode(prefs?.getString(_toSaveKey) ?? '[]') as List)
          AreaToSave.fromJson(area as Map<String, Object?>),
      ];
    } on Object catch (e) {
      debugPrint('OfflineAreas: could not read the areas to save: $e');
      return const [];
    }
  }

  static Future<void> storeToSave(
    SharedPreferences prefs,
    List<AreaToSave> areas,
  ) => prefs.setString(
    _toSaveKey,
    jsonEncode([for (final area in areas) area.toJson()]),
  );

  /// What a backup file should list: all areas, saved or still to be saved.
  List<AreaToSave> get forBackup => [
    for (final area in _areas) AreaToSave(name: area.name, box: area.box),
    ..._toSave,
  ];

  /// Takes [area] off [toSave].
  Future<void> dismiss(AreaToSave area) async {
    _toSave = [
      for (final other in _toSave)
        if (!identical(other, area)) other,
    ];
    notifyListeners();
    if (_prefs case final prefs?) await storeToSave(prefs, _toSave);
  }

  /// Downloads [area], which leaves [toSave] once it is listed in [areas].
  Future<void> save(AreaToSave area, {required double pixelRatio}) async {
    final before = {for (final a in _areas) a.id};
    await download(name: area.name, box: area.box, pixelRatio: pixelRatio);
    if (_areas.any((a) => !before.contains(a.id))) await dismiss(area);
  }

  Future<OfflineManager>? _manager;
  Future<OfflineManager> get _offline => _manager ??= _createManager();

  /// The regions of each area, by area and then by style.
  Map<String, Map<String, OfflineRegion>> _regions = {};

  List<OfflineArea> get areas => _areas;
  List<OfflineArea> _areas = const [];

  /// Whether [areas] has been read from storage.
  bool get loaded => _loaded;
  bool _loaded = false;

  /// The disk space of all maps, saved and browsed, or null if not known.
  ///
  /// MapLibre keeps up to 50 MB from browsing. That can't be set here: its
  /// limit applies only to the manager that sets it, not to maps, as
  /// tool/map/map_cache_test.dart shows.
  int? get storageBytes => _storageBytes;
  int? _storageBytes;

  /// The area that is downloading. Only one does at a time.
  String? get activeId => _activeId;
  String? _activeId;

  /// The name of a new area that is downloading.
  String? get activeName => _activeName;
  String? _activeName;

  /// From 0 to 1, or null while the size is not known.
  double? get progress => _progress;
  double? _progress;

  /// The latest problem and the area that had it, until the next action.
  OfflineAreaProblem? get problem => _problem;
  OfflineAreaProblem? _problem;
  String? get problemId => _problemId;
  String? _problemId;

  _Run? _run;

  Future<void>? _firstLoad;

  /// Reads the areas for a first display on the map, where a failure is not
  /// worth a message.
  Future<void> loadOnce() => _firstLoad ??= load().catchError(
    (Object e) => debugPrint('OfflineAreas: could not read the areas: $e'),
  );

  Future<void> load() async {
    final manager = await _offline;
    final regions = <String, Map<String, OfflineRegion>>{};
    for (final region in await manager.listOfflineRegions()) {
      if (region.metadata['area'] case final String id) {
        (regions[id] ??= {})[region.definition.styleUrl] = region;
      }
    }
    final areas = <OfflineArea>[];
    for (final MapEntry(key: id, value: byStyle) in regions.entries) {
      final first = byStyle.values.first;
      final saved = [
        for (final r in byStyle.values)
          DateTime.tryParse(r.metadata['savedAt'] as String? ?? ''),
      ];
      final sizes = _Sizes();
      for (final MapEntry(key: style, value: r) in byStyle.entries) {
        sizes.add(style, await manager.getRegionStatus(regionId: r.id));
      }
      areas.add(
        OfflineArea(
          id: id,
          name: first.metadata['name'] as String? ?? '',
          box: _box(first),
          savedAt: saved.first,
          bytes: sizes.total,
          ready: !saved.contains(null) && styles.every(byStyle.containsKey),
        ),
      );
    }
    areas.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    await _readStorage();
    _regions = regions;
    _areas = areas;
    _loaded = true;
    notifyListeners();
  }

  Future<void> _readStorage() async {
    try {
      _storageBytes = await _storageSize();
    } on Object catch (e) {
      debugPrint('OfflineAreas: could not read the storage size: $e');
      _storageBytes = null;
    }
  }

  /// Deletes what was kept from browsing, and no saved areas.
  Future<void> clearBrowsingData() async {
    await (await _offline).clearAmbientCache();
    await _readStorage();
    notifyListeners();
  }

  /// Saves [box] as a new area. Ends when the download does, for any reason.
  Future<void> download({
    required String name,
    required LatLngBox box,
    required double pixelRatio,
  }) async {
    final id = _now().microsecondsSinceEpoch.toRadixString(36);
    if (_run != null) return;
    _activeName = name;
    await _start(id, () async {
      if (offlineTileCount(box) > maxTiles) {
        return OfflineAreaProblem.tooLarge;
      }
      final problem = await _fetch(id, name, box, pixelRatio);
      if (problem == OfflineAreaProblem.tooLarge) await _deleteRegions(id);
      return problem;
    });
  }

  /// Finishes a download or an update that stopped.
  Future<void> resume(String id) => _start(id, () => _fetchAgain(id));

  /// Replaces the saved data of an area with the latest.
  Future<void> update(String id) => _start(id, () async {
    if (!await _checkForNewData()) return OfflineAreaProblem.updateUnavailable;
    final manager = await _offline;
    for (final region in _regions[id]!.values) {
      await manager.invalidateRegion(regionId: region.id);
    }
    return _fetchAgain(id);
  });

  /// Stops the download, which [resume] can continue.
  Future<void> stop() async {
    final run = _run;
    if (run == null) return;
    run.stop();
    await run.done.future;
  }

  Future<void> delete(String id) async {
    if (_activeId == id) await stop();
    if (_problemId == id) _setProblem(null, null);
    await _deleteRegions(id);
    await load();
  }

  Future<void> _deleteRegions(String id) async {
    final manager = await _offline;
    for (final region in await manager.listOfflineRegions()) {
      if (region.metadata['area'] == id) {
        await manager.deleteRegion(regionId: region.id);
      }
    }
  }

  Future<void> _start(
    String id,
    Future<OfflineAreaProblem?> Function() body,
  ) async {
    if (_run != null) return;
    final run = _run = _Run(stallCheck);
    _activeId = id;
    _progress = null;
    _setProblem(null, null);
    notifyListeners();
    OfflineAreaProblem? problem;
    try {
      problem = await body();
    } on Object catch (e) {
      debugPrint('OfflineAreas: download failed: $e');
      problem = OfflineAreaProblem.stalled;
    }
    _setProblem(problem, id);
    try {
      await load();
    } on Object catch (e) {
      debugPrint('OfflineAreas: could not read the areas: $e');
    }
    _run = null;
    _activeId = null;
    _activeName = null;
    run.done.complete();
    notifyListeners();
  }

  void _setProblem(OfflineAreaProblem? problem, String? id) {
    _problem = problem;
    _problemId = problem == null ? null : id;
  }

  Future<OfflineAreaProblem?> _fetchAgain(String id) {
    final region = _regions[id]!.values.first;
    return _fetch(
      id,
      region.metadata['name'] as String? ?? '',
      _box(region),
      region.definition.pixelRatio,
    );
  }

  /// Downloads what is missing of an area, and creates the regions that it
  /// does not have yet.
  Future<OfflineAreaProblem?> _fetch(
    String id,
    String name,
    LatLngBox box,
    double pixelRatio,
  ) async {
    final manager = await _offline;
    final run = _run!;
    final sizes = _Sizes();
    final done = <OfflineRegion>[];
    for (final (i, style) in styles.indexed) {
      if (run.stopped) return null;
      final existing = _regions[id]?[style];
      final stream = existing != null
          ? manager.resumeDownload(regionId: existing.id)
          : manager.downloadRegion(
              definition: OfflineTilePyramidRegionDefinition(
                bounds: GeoBox(
                  west: box.west,
                  south: box.south,
                  east: box.east,
                  north: box.north,
                ),
                styleUrl: style,
                minZoom: 0,
                maxZoom: OpenFreeMap.maxTileZoom.toDouble(),
                pixelRatio: pixelRatio,
              ),
              metadata: {'area': id, 'name': name},
            );
      var tooLarge = false;
      final region = await run.follow(
        stream,
        onProgress: (p) {
          sizes.add(style, p.status);
          if (sizes.total > maxBytes || p.status.requiredTileCount > maxTiles) {
            tooLarge = true;
            run.stop();
          }
          // The first style brings the tiles, so it is nearly all the work.
          final part = p.progress;
          _progress = part == null
              ? _progress
              : i == 0
              ? part * 0.9
              : 0.9 + part * 0.1 * i / (styles.length - 1);
          _setProblem(null, null);
          notifyListeners();
        },
        onRetry: (e) {
          _setProblem(
            e.reason == OfflineResourceErrorReason.connection
                ? OfflineAreaProblem.connection
                : OfflineAreaProblem.server,
            id,
          );
          notifyListeners();
        },
      );
      if (tooLarge) return OfflineAreaProblem.tooLarge;
      if (region == null) return null; // Stopped by the user.
      // The download also counts what it could not store.
      final stored = await manager.getRegionStatus(regionId: region.id);
      if (!stored.complete) return OfflineAreaProblem.stalled;
      done.add(region);
    }
    final savedAt = _now().toUtc().toIso8601String();
    for (final region in done) {
      await manager.updateRegionMetadata(
        regionId: region.id,
        metadata: {'area': id, 'name': name, 'savedAt': savedAt},
      );
    }
    return null;
  }

  @override
  void dispose() {
    unawaited(_manager?.then((m) => m.dispose()));
    super.dispose();
  }
}

/// GeoBox keeps longitudes within ±180, so east is less than west where the area
/// crosses the antimeridian.
LatLngBox _box(OfflineRegion region) {
  final b = region.definition.bounds;
  return LatLngBox(
    north: b.north,
    south: b.south,
    east: b.east < b.west ? b.east + 360 : b.east,
    west: b.west,
  );
}

/// Adds up the regions of one area, whose tiles are stored once.
class _Sizes {
  final _tiles = <String, int>{};
  final _other = <String, int>{};

  void add(String style, OfflineRegionStatus status) {
    _tiles[style] = status.completedTileSize;
    _other[style] = status.completedResourceSize - status.completedTileSize;
  }

  int get total =>
      _tiles.values.fold(0, math.max) + _other.values.fold(0, (a, b) => a + b);
}

/// One download, which can be stopped at any time.
class _Run {
  _Run(this.stallCheck);

  final Duration stallCheck;
  final done = Completer<void>();
  bool stopped = false;
  void Function()? _cancel;

  void stop() {
    stopped = true;
    _cancel?.call();
  }

  /// Follows [stream] to its end and returns the region, or null if it was
  /// stopped before.
  Future<OfflineRegion?> follow(
    Stream<DownloadProgress> stream, {
    required void Function(DownloadProgress) onProgress,
    required void Function(OfflineResourceException) onRetry,
  }) async {
    final result = Completer<OfflineRegion?>();
    late final StreamSubscription<DownloadProgress> subscription;
    void cancel() {
      if (result.isCompleted) return;
      result.complete(subscription.cancel().then((_) => null));
    }

    // MapLibre ignores a cancellation until the region exists, and would go on
    // downloading. Its first event says that it does.
    void started() {
      _cancel = cancel;
      if (stopped) cancel();
    }

    // MapLibre says nothing when the disk is full, and waits forever. Counting
    // checks instead of time ignores the time that the app was suspended.
    var quiet = 0;
    var retrying = false;
    final stall = Timer.periodic(stallCheck, (_) {
      if (retrying || result.isCompleted || ++quiet < 6) return;
      result.completeError(TimeoutException('The download stalled'));
      unawaited(subscription.cancel());
    });

    DownloadProgress? last;
    subscription = stream.listen(
      (p) {
        last = p;
        quiet = 0;
        retrying = false;
        onProgress(p);
        started();
      },
      onError: (Object e, StackTrace s) {
        if (e is OfflineResourceException) {
          retrying = true;
          onRetry(e);
          started();
        } else if (!result.isCompleted) {
          result.completeError(e, s);
        }
      },
      onDone: () {
        if (result.isCompleted) return;
        if (last?.downloadCompleted ?? false) {
          result.complete(last!.region);
        } else {
          result.completeError(StateError('The download ended early'));
        }
      },
    );
    try {
      return await result.future;
    } finally {
      stall.cancel();
      _cancel = null;
    }
  }
}
