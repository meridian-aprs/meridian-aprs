import 'package:drift_flutter/drift_flutter.dart';

import 'meridian_database.dart';

/// Opens the database in the browser's own storage.
///
/// The two files are in `web/`. They come from the drift release in
/// `pubspec.lock` and have to be replaced along with it.
Future<MeridianDatabase> openMeridianDatabase() async => MeridianDatabase(
  driftDatabase(
    name: 'meridian',
    web: DriftWebOptions(
      sqlite3Wasm: Uri.parse('sqlite3.wasm'),
      driftWorker: Uri.parse('drift_worker.js'),
    ),
  ),
);

/// There is no background isolate in the browser.
Future<MeridianDatabase?> lookupBackgroundDatabasePort() async => null;

/// Only used to check backup files, which the web app doesn't offer.
MeridianDatabase openMemoryDatabase() =>
    throw UnsupportedError('No backup files on the web');
