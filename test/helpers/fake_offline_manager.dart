import 'dart:async';

import 'package:maplibre/maplibre.dart';

/// Keeps regions in memory. Tests drive the download through [active].
class FakeOfflineManager implements OfflineManager {
  final regions = <int, OfflineRegion>{};
  final statuses = <int, OfflineRegionStatus>{};
  final calls = <String>[];
  var _nextId = 1;

  /// The download in progress, and its region.
  StreamController<DownloadProgress>? active;
  int? activeRegion;

  void report(int done, {int of = 10, int bytesEach = 1000}) {
    final id = activeRegion!;
    final complete = done == of;
    final status = OfflineRegionStatus(
      downloadState: OfflineRegionDownloadState.active,
      completedResourceCount: done,
      completedResourceSize: done * bytesEach,
      completedTileCount: done,
      completedTileSize: done * bytesEach,
      requiredResourceCount: of,
      requiredTileCount: of,
      requiredResourceCountIsPrecise: true,
      complete: complete,
    );
    statuses[id] = status;
    active!.add(DownloadProgress(region: regions[id]!, status: status));
    if (complete) unawaited(active!.close());
  }

  void fail(OfflineResourceErrorReason reason) => active!.addError(
    OfflineResourceException(regionId: activeRegion!, reason: reason),
  );

  Stream<DownloadProgress> _start(int id) {
    activeRegion = id;
    final controller = active = StreamController<DownloadProgress>(
      onCancel: () async => calls.add('cancel $id'),
    );
    return controller.stream;
  }

  @override
  Stream<DownloadProgress> downloadRegion({
    required OfflineRegionDefinition definition,
    Map<String, Object?> metadata = const {},
  }) {
    final id = _nextId++;
    calls.add('download $id');
    regions[id] = OfflineRegion(
      id: id,
      definition: definition,
      metadata: metadata,
    );
    return _start(id);
  }

  @override
  Stream<DownloadProgress> resumeDownload({required int regionId}) {
    calls.add('resume $regionId');
    return _start(regionId);
  }

  @override
  Future<List<OfflineRegion>> listOfflineRegions() async =>
      regions.values.toList();

  @override
  Future<OfflineRegionStatus> getRegionStatus({required int regionId}) async =>
      statuses[regionId] ??
      const OfflineRegionStatus(
        downloadState: OfflineRegionDownloadState.inactive,
        completedResourceCount: 0,
        completedResourceSize: 0,
        completedTileCount: 0,
        completedTileSize: 0,
        requiredResourceCount: 1,
        requiredTileCount: 0,
        requiredResourceCountIsPrecise: false,
        complete: false,
      );

  @override
  Future<OfflineRegion> updateRegionMetadata({
    required int regionId,
    required Map<String, Object?> metadata,
  }) async => regions[regionId] = OfflineRegion(
    id: regionId,
    definition: regions[regionId]!.definition,
    metadata: metadata,
  );

  @override
  Future<void> invalidateRegion({required int regionId}) async =>
      calls.add('invalidate $regionId');

  @override
  Future<void> deleteRegion({required int regionId}) async {
    calls.add('delete $regionId');
    regions.remove(regionId);
  }

  @override
  Future<void> clearAmbientCache() async => calls.add('clear');

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
