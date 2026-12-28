import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre/maplibre.dart';
import 'package:meridian_aprs/core/connection/lat_lng_box.dart';
import 'package:meridian_aprs/map/offline_areas.dart';

import '../helpers/fake_offline_manager.dart';

const _box = LatLngBox(north: 39.44, south: 39.39, east: -77.38, west: -77.44);

void main() {
  group('offlineTileCount', () {
    test('counts one tile per zoom level within a single tile', () {
      const point = LatLngBox(north: 39.4, south: 39.4, east: -77, west: -77);
      expect(offlineTileCount(point), 15);
    });

    test('counts the whole world', () {
      const world = LatLngBox(north: 90, south: -90, east: 180, west: -180);
      // 4^0 + 4^1 + … + 4^14
      expect(offlineTileCount(world), (1 << 30) ~/ 3);
    });

    test('is the same across the antimeridian as elsewhere', () {
      LatLngBox at(double lon) =>
          LatLngBox(north: -16.5, south: -17, east: lon + 0.2, west: lon - 0.2);
      // MapLibre downloads the same number: tool/map/offline_areas_test.dart.
      expect(offlineTileCount(at(180)), 721);
      expect(offlineTileCount(at(-180)), 721);
      expect(offlineTileCount(at(0)), 721);
    });
  });

  group('overlaps', () {
    bool overlaps(double west, double east, double viewWest, double viewEast) =>
        OfflineArea(
          id: '',
          name: '',
          box: LatLngBox(north: 10, south: 0, east: east, west: west),
          savedAt: null,
          bytes: 0,
          ready: true,
        ).overlaps(
          LatLngBox(north: 6, south: 5, east: viewEast, west: viewWest),
        );

    test('compares longitudes', () {
      expect(overlaps(0, 10, 9, 12), isTrue);
      expect(overlaps(0, 10, 11, 12), isFalse);
      expect(overlaps(0, 10, 3, 4), isTrue, reason: 'view inside the area');
    });

    test('works on both sides of the antimeridian', () {
      expect(overlaps(179, 181, -179.5, -178), isTrue);
      expect(overlaps(-179.5, -178, 179, 181), isTrue);
      expect(overlaps(179, 181, 170, 178), isFalse);
    });
  });

  group('OfflineAreas', () {
    late FakeOfflineManager manager;
    late OfflineAreas areas;
    var reachable = true;
    var now = DateTime.utc(2026, 12, 27);
    var stored = 60000000;

    setUp(() {
      manager = FakeOfflineManager();
      reachable = true;
      now = DateTime.utc(2026, 12, 27);
      areas = OfflineAreas(
        createManager: () async => manager,
        checkForNewData: () async => reachable,
        storageSize: () async => stored,
        stallCheck: const Duration(milliseconds: 5),
        now: () => now,
      );
      addTearDown(areas.dispose);
    });

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    Future<void> download([LatLngBox box = _box]) =>
        areas.download(name: 'Frederick', box: box, pixelRatio: 2);

    /// Saves an area with both styles.
    Future<OfflineArea> save() async {
      final done = download();
      await settle();
      manager.report(10);
      await settle();
      manager.report(10);
      await done;
      return areas.areas.single;
    }

    test('saves both styles as one area, counting shared tiles once', () async {
      final done = download();
      await settle();
      expect(areas.activeName, 'Frederick');
      expect(areas.progress, isNull);
      manager.report(5);
      await settle();
      expect(areas.progress, closeTo(0.45, 1e-9));
      manager.report(10);
      await settle();
      expect(areas.progress, closeTo(0.9, 1e-9));
      manager.report(10);
      await done;

      expect(areas.activeId, isNull);
      expect(areas.problem, isNull);
      final area = areas.areas.single;
      expect(area.name, 'Frederick');
      expect(area.box, _box);
      expect(area.savedAt, now);
      expect(area.bytes, 10000);
      expect(area.ready, isTrue);
      expect(manager.regions.values.map((r) => r.definition.styleUrl), [
        for (final s in areas.styles) s,
      ]);
    });

    test('refuses an area over the tile limit', () async {
      await download(
        const LatLngBox(north: 41, south: 38, east: -76, west: -79),
      );
      expect(areas.problem, OfflineAreaProblem.tooLarge);
      expect(manager.calls, isEmpty);
    });

    test('stops at 50 MB and deletes what it had', () async {
      final done = download();
      await settle();
      manager.report(6, bytesEach: 10000000);
      await done;
      expect(areas.problem, OfflineAreaProblem.tooLarge);
      expect(manager.regions, isEmpty);
      expect(areas.areas, isEmpty);
    });

    test('stops, and resumes with only what is missing', () async {
      final done = download();
      await settle();
      manager.report(4);
      await settle();
      await areas.stop();
      await done;
      expect(manager.calls, ['download 1', 'cancel 1']);
      expect(areas.problem, isNull);
      expect(areas.areas.single.ready, isFalse);

      final resumed = areas.resume(areas.areas.single.id);
      await settle();
      manager.report(10);
      await settle();
      manager.report(10);
      await resumed;
      expect(
        manager.calls.skip(2),
        containsAllInOrder(['resume 1', 'download 2']),
      );
      expect(areas.areas.single.ready, isTrue);
    });

    test('a stop waits until MapLibre can be cancelled', () async {
      final done = download();
      await settle();
      final stopped = areas.stop();
      await settle();
      expect(manager.calls, ['download 1']);
      manager.report(0);
      await stopped;
      await done;
      expect(manager.calls, ['download 1', 'cancel 1']);
    });

    test('waits for a lost connection and carries on', () async {
      final done = download();
      await settle();
      manager.report(3);
      manager.fail(OfflineResourceErrorReason.connection);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(areas.problem, OfflineAreaProblem.connection);
      expect(areas.activeId, isNotNull, reason: 'not taken for a stall');
      manager.report(10);
      await settle();
      expect(areas.problem, isNull);
      manager.report(10);
      await done;
      expect(areas.areas.single.ready, isTrue);
    });

    test('gives up when nothing arrives', () async {
      final done = download();
      await settle();
      manager.report(3);
      await done;
      expect(areas.problem, OfflineAreaProblem.stalled);
      expect(areas.areas.single.ready, isFalse);
    });

    test('notices data that was not stored', () async {
      final done = download();
      await settle();
      final id = manager.activeRegion!;
      manager.report(10);
      manager.statuses.remove(id);
      await done;
      expect(areas.problem, OfflineAreaProblem.stalled);
      expect(areas.areas.single.ready, isFalse);
    });

    test('updates an area and its date', () async {
      final area = await save();
      manager.calls.clear();
      now = DateTime.utc(2027, 1, 5);
      final done = areas.update(area.id);
      await settle();
      expect(manager.calls, ['invalidate 1', 'invalidate 2', 'resume 1']);
      manager.report(10);
      await settle();
      manager.report(10);
      await done;
      expect(areas.areas.single.savedAt, now);
    });

    test('an update without the server changes nothing', () async {
      final area = await save();
      manager.calls.clear();
      reachable = false;
      await areas.update(area.id);
      expect(areas.problem, OfflineAreaProblem.updateUnavailable);
      expect(manager.calls, isEmpty);
      expect(areas.areas.single.ready, isTrue);
    });

    test('deletes both styles', () async {
      final area = await save();
      await areas.delete(area.id);
      expect(manager.regions, isEmpty);
      expect(areas.areas, isEmpty);
    });

    test('deletes an area while it downloads', () async {
      final done = download();
      await settle();
      manager.report(3);
      await settle();
      await areas.delete(areas.activeId!);
      await done;
      expect(manager.calls, ['download 1', 'cancel 1', 'delete 1']);
      expect(areas.areas, isEmpty);
    });

    test('clears browsing data and reads the size again', () async {
      await areas.load();
      expect(areas.storageBytes, 60000000);
      stored = 16000000;
      await areas.clearBrowsingData();
      expect(manager.calls, ['clear']);
      expect(areas.storageBytes, 16000000);
    });

    test('ignores a second download', () async {
      final done = download();
      await settle();
      await download();
      expect(manager.calls, ['download 1']);
      manager.report(1);
      await settle();
      await areas.stop();
      await done;
    });
  });
}
