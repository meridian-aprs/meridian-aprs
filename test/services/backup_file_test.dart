import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/connection/lat_lng_box.dart';
import 'package:meridian_aprs/core/credentials/credential_key.dart';
import 'package:meridian_aprs/database/meridian_database.dart';
import 'package:meridian_aprs/map/offline_areas.dart';
import 'package:meridian_aprs/models/bulletin.dart';
import 'package:meridian_aprs/models/message_category.dart';
import 'package:meridian_aprs/models/message_status.dart';
import 'package:meridian_aprs/services/backup_file.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_secure_credential_store.dart';
import '../helpers/test_database.dart';

const _area = AreaToSave(
  name: 'Home',
  box: LatLngBox(north: 39.5, south: 39, east: -77, west: -77.5),
);

/// A phone in use, with something in every table that a backup includes.
Future<MeridianDatabase> _usedDatabase({String body = 'Hello ✓'}) async {
  final db = buildTestDatabase();
  addTearDown(db.close);
  await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(peerCallsign: 'W3ABC', lastMessageAt: 5),
      );
  await db
      .into(db.messageEntries)
      .insert(
        MessageEntriesCompanion.insert(
          id: 'm1',
          conversationPeer: 'W3ABC',
          body: body,
          timestamp: 5,
          isOutgoing: true,
          status: MessageStatus.acked,
          category: MessageCategory.direct,
        ),
      );
  await db
      .into(db.groupMessageEntries)
      .insert(
        GroupMessageEntriesCompanion.insert(
          id: 'g1',
          groupName: 'CQ',
          fromCallsign: 'W3ABC',
          body: 'Hi all',
          timestamp: 6,
        ),
      );
  await db
      .into(db.bulletins)
      .insert(
        BulletinsCompanion.insert(
          sourceCallsign: 'W3ABC',
          addressee: 'BLN0',
          body: 'Net',
          firstHeardAt: 1,
          lastHeardAt: 2,
          category: BulletinCategory.values.first,
          lineNumber: '0',
        ),
      );
  await db
      .into(db.outgoingBulletins)
      .insert(
        OutgoingBulletinsCompanion.insert(
          addressee: 'BLN1',
          body: 'Net tonight',
          intervalSeconds: 1800,
          createdAt: 3,
        ),
      );
  return db;
}

Future<SharedPreferences> _prefs(Map<String, Object> values) {
  SharedPreferences.setMockInitialValues(values);
  return SharedPreferences.getInstance();
}

/// A backup file with [change] applied to its JSON.
Uint8List _changed(
  Uint8List bytes,
  void Function(Map<String, dynamic>) change,
) {
  final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  change(json);
  return utf8.encode(jsonEncode(json));
}

Matcher _throws(BackupProblem problem) => throwsA(
  isA<BackupException>().having((e) => e.problem, 'problem', problem),
);

void main() {
  late Uint8List backup;
  late Directory directory;
  late FakeSecureCredentialStore credentials;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('backup_file');
    addTearDown(() => directory.delete(recursive: true));
    credentials = FakeSecureCredentialStore();
    backup = await BackupFile.create(
      prefs: await _prefs({
        'user_callsign': 'W1AW',
        'user_ssid': 7,
        'user_manual_lat': 39.0,
        'show_tracks': true,
        'station_hidden_types': ['weather'],
        'beaconing_active': true,
        'classic_bt_address': '00:11:22:33:44:55',
        'user_passcode': '12345',
      }),
      database: await _usedDatabase(),
      areas: const [_area],
      now: DateTime.utc(2026, 12, 28),
    );
  });

  Future<RestoreOutcome?> restoreTo(
    MeridianDatabase db,
    SharedPreferences prefs,
  ) => applyScheduledRestore(
    prefs: prefs,
    database: db,
    credentials: credentials,
    directory: directory,
  );

  test('says what is in it, without anything private to the phone', () async {
    final file = await BackupFile.read(backup);
    expect(file.callsign, 'W1AW');
    expect(file.messageCount, 1);
    expect(file.createdAt, DateTime.utc(2026, 12, 28));
    final text = utf8.decode(backup);
    expect(text, isNot(contains('12345')));
    expect(text, isNot(contains('00:11:22')));
    expect(text, isNot(contains('beaconing_active')));
  });

  test('replaces everything on another phone, and stays off the air', () async {
    final db = await _usedDatabase(body: 'Old message');
    final prefs = await _prefs({
      'user_callsign': 'N0OLD',
      'user_comment': 'Old comment',
      'beaconing_active': true,
      'map_offline_only': true,
      'classic_bt_address': 'this phone',
      'onboarding_complete': true,
    });
    await credentials.write(CredentialKey.aprsIsPasscode, '999');
    await scheduleRestore(backup, directory);

    expect(await restoreTo(db, prefs), RestoreOutcome.restored);

    expect(prefs.getString('user_callsign'), 'W1AW');
    expect(prefs.getInt('user_ssid'), 7);
    expect(prefs.getDouble('user_manual_lat'), 39.0);
    expect(prefs.getBool('show_tracks'), isTrue);
    expect(prefs.getStringList('station_hidden_types'), ['weather']);
    expect(prefs.getString('user_comment'), isNull);
    expect(prefs.getBool('beaconing_active'), isNull);
    expect(prefs.getBool('map_offline_only'), isNull);
    expect(prefs.getString('classic_bt_address'), 'this phone');
    expect(prefs.getBool('onboarding_complete'), isTrue);
    // It belonged to N0OLD.
    expect(await credentials.read(CredentialKey.aprsIsPasscode), isNull);

    expect((await db.select(db.messageEntries).getSingle()).body, 'Hello ✓');
    expect(await db.select(db.conversations).get(), hasLength(1));
    expect(await db.select(db.groupMessageEntries).get(), hasLength(1));
    expect(await db.select(db.bulletins).get(), hasLength(1));
    final outgoing = await db.select(db.outgoingBulletins).getSingle();
    expect(outgoing.body, 'Net tonight');
    expect(outgoing.enabled, isFalse);

    final areas = OfflineAreas(checkForNewData: () async => true, prefs: prefs);
    addTearDown(areas.dispose);
    expect(areas.toSave.single.name, 'Home');
    expect(areas.toSave.single.box, _area.box);

    // It is done once.
    expect(await restoreTo(db, prefs), isNull);
  });

  test('keeps the passcode for the same callsign', () async {
    await credentials.write(CredentialKey.aprsIsPasscode, '999');
    await scheduleRestore(backup, directory);
    await restoreTo(
      await _usedDatabase(),
      await _prefs({'user_callsign': 'W1AW'}),
    );
    expect(await credentials.read(CredentialKey.aprsIsPasscode), '999');
  });

  test('refuses other and damaged files', () async {
    final bad = {
      'text': utf8.encode('hello'),
      'an image': Uint8List.fromList([0x89, 0x50, 0xff, 0x00]),
      'empty': Uint8List(0),
      'other JSON': utf8.encode('{"app":"other"}'),
      'a list': utf8.encode('[1]'),
      'cut off': backup.sublist(0, backup.length ~/ 2),
      'no tables': _changed(backup, (j) => j.remove('tables')),
      'an unknown message status': _changed(
        backup,
        (j) => j['tables']['message_entries'][0]['status'] = 'none',
      ),
      'a message without a conversation': _changed(
        backup,
        (j) => j['tables']['conversations'] = <Object>[],
      ),
      'a missing body': _changed(
        backup,
        (j) => (j['tables']['message_entries'][0] as Map).remove('body'),
      ),
    };
    for (final MapEntry(:key, :value) in bad.entries) {
      await expectLater(
        BackupFile.read(value),
        _throws(BackupProblem.unreadable),
        reason: key,
      );
    }
  });

  test('refuses files from a newer version', () async {
    for (final field in ['format', 'databaseVersion']) {
      await expectLater(
        BackupFile.read(_changed(backup, (j) => j[field] = 999)),
        _throws(BackupProblem.newer),
        reason: field,
      );
    }
  });

  test('reads an older file that lacks a newer column', () async {
    final file = await BackupFile.read(
      _changed(backup, (j) {
        j['databaseVersion'] = 1;
        (j['tables']['message_entries'][0] as Map).remove('retry_count');
      }),
    );
    expect(file.messageCount, 1);
  });

  test('a restore that fails changes nothing and is not tried again', () async {
    final db = await _usedDatabase(body: 'Old message');
    final prefs = await _prefs({'user_callsign': 'N0OLD'});
    await scheduleRestore(
      _changed(
        backup,
        (j) => j['tables']['outgoing_bulletins'][0]['body'] = null,
      ),
      directory,
    );
    expect(await restoreTo(db, prefs), RestoreOutcome.failed);
    expect(prefs.getString('user_callsign'), 'N0OLD');
    expect(
      (await db.select(db.messageEntries).getSingle()).body,
      'Old message',
    );
    expect(await restoreTo(db, prefs), isNull);
  });

  test('a restore cut short is finished on the next start', () async {
    final db = await _usedDatabase(body: 'Old message');
    // Closed after the messages, before the settings and the clean-up.
    await scheduleRestore(backup, directory);
    await restoreTo(db, await _prefs({}));
    await scheduleRestore(backup, directory);

    final again = await _prefs({'user_callsign': 'N0OLD'});
    expect(await restoreTo(db, again), RestoreOutcome.restored);
    expect(again.getString('user_callsign'), 'W1AW');
    expect(await db.select(db.messageEntries).get(), hasLength(1));
  });
}
