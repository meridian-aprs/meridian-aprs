import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/connection/receive_only_login.dart';
import '../config/app_version.dart';
import '../core/credentials/credential_key.dart';
import '../core/credentials/secure_credential_store.dart';
import '../database/meridian_database.dart';
import '../map/offline_areas.dart';
import 'restore_check.dart';

/// Why a file can't be restored.
enum BackupProblem {
  /// Something else, or damaged.
  unreadable,

  /// Made by a newer version of the app.
  newer,
}

class BackupException implements Exception {
  const BackupException(this.problem);

  final BackupProblem problem;

  @override
  String toString() => 'BackupException(${problem.name})';
}

/// The contents of a backup file (ADR-080): settings, messages, bulletins and
/// the list of saved map areas, as JSON.
///
/// Stations and packets are left out, since they are heard again, and so is the
/// passcode.
class BackupFile {
  BackupFile._({
    required this.createdAt,
    required this.databaseVersion,
    required this.settings,
    required this.tables,
    required this.areas,
  });

  static const _app = 'meridian-aprs';

  /// Raise this when older versions of the app could not read the file.
  static const formatVersion = 1;

  /// Settings that belong to one phone. They are not put in a file, and a
  /// restore leaves them alone.
  static const _staysOnDevice = {
    // What the phone is doing, and was allowed to do.
    'beaconing_active',
    'bg_last_beacon_ts',
    'bg_activity_enabled',
    'map_offline_only',
    'notif_opted_in',
    'onboarding_complete',
    'onboarding_skipped',
    // Radios it is set up with.
    'classic_bt_address',
    'classic_bt_name',
    'tnc_port',
    // Internal.
    installIdKey,
    ReceiveOnlyLogin.prefsKey,
    'openfreemap_data_version',
    'ble_diagnostics_enabled_v1',
    'ble_diagnostics_log_v1',
    // Where the passcode was kept before v0.13.
    'user_passcode',
  };

  /// In an order that satisfies foreign keys.
  static List<TableInfo<Table, Object?>> _tablesOf(MeridianDatabase db) => [
    db.conversations,
    db.messageEntries,
    db.groupMessageEntries,
    db.bulletins,
    db.outgoingBulletins,
  ];

  final DateTime createdAt;
  final int databaseVersion;
  final Map<String, Object> settings;

  /// Rows by table name, each by column name.
  final Map<String, List<Map<String, Object?>>> tables;
  final List<AreaToSave> areas;

  String get callsign => settings['user_callsign'] as String? ?? '';
  int get messageCount => tables['message_entries']?.length ?? 0;

  static String nameFor(DateTime date) =>
      'meridian-backup-${date.toIso8601String().substring(0, 10)}.json';

  /// Reads the current data into the bytes of a file.
  static Future<Uint8List> create({
    required SharedPreferences prefs,
    required MeridianDatabase database,
    required List<AreaToSave> areas,
    DateTime? now,
  }) async {
    final tables = await database.transaction(
      () async => {
        for (final table in _tablesOf(database))
          table.actualTableName: [
            for (final row
                in await database
                    .customSelect('SELECT * FROM "${table.actualTableName}"')
                    .get())
              row.data,
          ],
      },
    );
    return utf8.encode(
      jsonEncode({
        'app': _app,
        'format': formatVersion,
        'appVersion': kAppVersion,
        'createdAt': (now ?? DateTime.now()).toUtc().toIso8601String(),
        'databaseVersion': database.schemaVersion,
        'settings': {
          for (final key in prefs.getKeys())
            if (!_staysOnDevice.contains(key)) key: prefs.get(key),
        },
        'tables': tables,
        'areas': [for (final area in areas) area.toJson()],
      }),
    );
  }

  /// Reads a file and makes sure that all of it can be restored. Throws a
  /// [BackupException] if not.
  static Future<BackupFile> read(
    Uint8List bytes, {
    MeridianDatabase Function() scratchDatabase = _memoryDatabase,
  }) async {
    final BackupFile file;
    try {
      file = _parse(bytes);
    } on BackupException {
      rethrow;
    } catch (e) {
      // Not the error itself, which quotes the file.
      debugPrint('BackupFile: could not read the file: ${e.runtimeType}');
      throw const BackupException(BackupProblem.unreadable);
    }

    final scratch = scratchDatabase();
    try {
      if (file.databaseVersion > scratch.schemaVersion) {
        throw const BackupException(BackupProblem.newer);
      }
      await file._writeTables(scratch);
      // Reading the rows back also checks values such as a message's status,
      // which would otherwise stop the app from starting.
      for (final table in _tablesOf(scratch)) {
        await scratch.select(table).get();
      }
    } on BackupException {
      rethrow;
    } catch (e) {
      debugPrint('BackupFile: could not use the data: ${e.runtimeType}');
      throw const BackupException(BackupProblem.unreadable);
    } finally {
      await scratch.close();
    }
    return file;
  }

  static MeridianDatabase _memoryDatabase() =>
      MeridianDatabase(NativeDatabase.memory());

  static BackupFile _parse(Uint8List bytes) {
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    if (json['app'] != _app) {
      throw const BackupException(BackupProblem.unreadable);
    }
    if (json['format'] as int > formatVersion) {
      throw const BackupException(BackupProblem.newer);
    }
    return BackupFile._(
      createdAt: DateTime.parse(json['createdAt'] as String),
      databaseVersion: json['databaseVersion'] as int,
      settings: {
        for (final MapEntry(:key, :value)
            in (json['settings'] as Map<String, Object?>).entries)
          if (!_staysOnDevice.contains(key))
            key: switch (value) {
              String() || int() || double() || bool() => value!,
              List() => value.cast<String>().toList(),
              _ => throw FormatException('setting $key'),
            },
      },
      tables: {
        for (final MapEntry(:key, :value)
            in (json['tables'] as Map<String, Object?>).entries)
          key: [
            for (final row in value as List)
              (row as Map).cast<String, Object?>(),
          ],
      },
      areas: [
        for (final area in json['areas'] as List)
          AreaToSave.fromJson(area as Map<String, Object?>),
      ],
    );
  }

  /// Replaces the rows of [database], or changes nothing if that fails.
  Future<void> _writeTables(MeridianDatabase database) =>
      database.transaction(() async {
        final targets = _tablesOf(database);
        for (final table in targets.reversed) {
          await database.customStatement(
            'DELETE FROM "${table.actualTableName}"',
          );
        }
        for (final table in targets) {
          final known = {for (final c in table.$columns) c.name};
          for (final row in tables[table.actualTableName] ?? const []) {
            final columns = row.keys.where(known.contains).toList();
            await database.customStatement(
              'INSERT INTO "${table.actualTableName}" '
              '(${columns.map((c) => '"$c"').join(', ')}) '
              'VALUES (${columns.map((_) => '?').join(', ')})',
              [for (final c in columns) row[c]],
            );
          }
        }
        await pauseBulletins(database);
      });

  Future<void> _writeSettings(SharedPreferences prefs) async {
    for (final key in prefs.getKeys()) {
      if (!_staysOnDevice.contains(key)) await prefs.remove(key);
    }
    for (final MapEntry(:key, :value) in settings.entries) {
      switch (value) {
        case final String v:
          await prefs.setString(key, v);
        case final int v:
          await prefs.setInt(key, v);
        case final double v:
          await prefs.setDouble(key, v);
        case final bool v:
          await prefs.setBool(key, v);
        case final List<String> v:
          await prefs.setStringList(key, v);
      }
    }
    await OfflineAreas.storeToSave(prefs, areas);
  }
}

File _pending(Directory directory) =>
    File('${directory.path}${Platform.pathSeparator}pending_restore.json');

/// Keeps a file that [BackupFile.read] accepted for the next start of the app,
/// when nothing else is using the data yet.
Future<void> scheduleRestore(Uint8List bytes, Directory directory) async {
  final file = _pending(directory);
  final partial = File('${file.path}.part');
  await partial.writeAsBytes(bytes, flush: true);
  await partial.rename(file.path);
}

enum RestoreOutcome { restored, failed }

/// Restores a scheduled file, if there is one. Call before the data is used.
///
/// If the app is closed halfway, the next start does it again.
Future<RestoreOutcome?> applyScheduledRestore({
  required SharedPreferences prefs,
  required MeridianDatabase database,
  required SecureCredentialStore credentials,
  required Directory directory,
}) async {
  final pending = _pending(directory);
  if (!await pending.exists()) return null;
  try {
    final file = await BackupFile.read(await pending.readAsBytes());
    await file._writeTables(database);
    // The passcode on this phone only fits its own callsign.
    if (file.callsign != (prefs.getString('user_callsign') ?? '')) {
      try {
        await credentials.delete(CredentialKey.aprsIsPasscode);
      } catch (e) {
        debugPrint('Restore: could not remove the passcode: $e');
      }
    }
    await file._writeSettings(prefs);
    await stopAutomaticActivity(prefs);
    await pending.delete();
    return RestoreOutcome.restored;
  } catch (e) {
    debugPrint('Restore failed: ${e.runtimeType}');
    // Don't try a file that doesn't work on every start.
    await pending.delete();
    return RestoreOutcome.failed;
  }
}
