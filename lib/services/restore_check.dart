import 'dart:io';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../database/meridian_database.dart';
import '../map/open_free_map.dart';
import 'beaconing_service.dart';

const installIdKey = 'install_id';

/// Turns off what must not carry on by itself after a restore: beaconing, which
/// another phone may still be doing, and "Offline only", since saved map areas
/// are not in a backup.
Future<void> stopAutomaticActivity(SharedPreferences prefs) async {
  await prefs.remove(BeaconingService.keyActive);
  await prefs.remove(OpenFreeMap.offlineOnlyKey);
}

/// Turns off scheduled bulletins, which another phone may still be sending.
Future<void> pauseBulletins(MeridianDatabase database) =>
    database.customStatement('UPDATE outgoing_bulletins SET enabled = 0');

/// Detects that Android or iOS restored its own backup of the app, and then
/// stops anything that would transmit by itself.
///
/// The same ID is kept in the settings, which are backed up, and in a file in
/// [directory], which is not (see the Android backup rules and AppDelegate).
/// If only the settings have it, they came from a backup.
///
/// Returns whether a backup was restored. Call before the data is used.
Future<bool> settleRestoredBackup(
  SharedPreferences prefs,
  MeridianDatabase database,
  Directory directory,
) async {
  final file = File('${directory.path}${Platform.pathSeparator}install_id');
  final saved = prefs.getString(installIdKey);
  if (saved != null && await file.exists()) return false;

  if (saved != null) {
    await stopAutomaticActivity(prefs);
    await pauseBulletins(database);
  }
  final id =
      saved ??
      Random.secure().nextInt(1 << 32).toRadixString(16).padLeft(8, '0');
  await file.writeAsString(id, flush: true);
  await prefs.setString(installIdKey, id);
  return saved != null;
}
