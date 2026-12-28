import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/database/meridian_database.dart';
import 'package:meridian_aprs/map/open_free_map.dart';
import 'package:meridian_aprs/services/beaconing_service.dart';
import 'package:meridian_aprs/services/restore_check.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/test_database.dart';

void main() {
  late Directory phone;
  late SharedPreferences prefs;
  late MeridianDatabase db;

  setUp(() async {
    db = buildTestDatabase();
    addTearDown(db.close);
    await db
        .into(db.outgoingBulletins)
        .insert(
          OutgoingBulletinsCompanion.insert(
            addressee: 'BLN0',
            body: 'Net tonight',
            intervalSeconds: 1800,
            createdAt: 0,
          ),
        );
    phone = await Directory.systemTemp.createTemp('restore_check');
    addTearDown(() => phone.delete(recursive: true));
    SharedPreferences.setMockInitialValues({
      BeaconingService.keyActive: true,
      OpenFreeMap.offlineOnlyKey: true,
      'user_callsign': 'W1AW',
    });
    prefs = await SharedPreferences.getInstance();
  });

  Future<bool> bulletinOn() async =>
      (await db.select(db.outgoingBulletins).getSingle()).enabled;

  test('an update and normal launches change nothing', () async {
    expect(await settleRestoredBackup(prefs, db, phone), isFalse);
    expect(await settleRestoredBackup(prefs, db, phone), isFalse);
    expect(prefs.getBool(BeaconingService.keyActive), isTrue);
    expect(prefs.getBool(OpenFreeMap.offlineOnlyKey), isTrue);
    expect(await bulletinOn(), isTrue);
  });

  test('a restored backup starts with beaconing, bulletins and offline only '
      'off, once', () async {
    await settleRestoredBackup(prefs, db, phone);
    // The new phone gets the settings, but not the file.
    final newPhone = await Directory.systemTemp.createTemp('restore_check');
    addTearDown(() => newPhone.delete(recursive: true));

    expect(await settleRestoredBackup(prefs, db, newPhone), isTrue);
    expect(prefs.getBool(BeaconingService.keyActive), isNull);
    expect(prefs.getBool(OpenFreeMap.offlineOnlyKey), isNull);
    expect(await bulletinOn(), isFalse);
    expect(prefs.getString('user_callsign'), 'W1AW');

    await prefs.setBool(BeaconingService.keyActive, true);
    expect(await settleRestoredBackup(prefs, db, newPhone), isFalse);
    expect(prefs.getBool(BeaconingService.keyActive), isTrue);
  });

  test('Android backs up the same few files in every case', () {
    const res = 'android/app/src/main/res/xml';
    List<String> included(String text) => [
      for (final m in RegExp(
        r'<include domain="(\w+)" path="([^"]+)"',
      ).allMatches(text))
        '${m[1]}/${m[2]}',
    ];
    const expected = [
      'file/meridian.db',
      'file/meridian.db-journal',
      'file/meridian.db-wal',
      'sharedpref/FlutterSharedPreferences.xml',
    ];
    final old = File('$res/backup_rules.xml').readAsStringSync();
    final current = File('$res/data_extraction_rules.xml').readAsStringSync();
    final (cloud, transfer) = switch (current.split('</cloud-backup>')) {
      [final a, final b] => (a, b),
      _ => throw StateError('unexpected rules'),
    };
    expect(included(old), expected);
    expect(included(cloud), expected);
    expect(included(transfer), expected);
  });
}
