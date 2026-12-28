import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

/// Adds licenses of bundled things that aren't Dart packages, which Flutter
/// does not collect by itself, to the open source licenses page.
void registerBundledLicenses() => LicenseRegistry.addLicense(() async* {
  yield LicenseEntryWithLineBreaks([
    'Inter typeface',
  ], await rootBundle.loadString('assets/licenses/inter.txt'));
  if (kIsWeb) return;

  yield* _entries('Map engine (MapLibre Native)', 'map_engine');
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      yield* _entries('Android libraries', 'android');
    case TargetPlatform.linux || TargetPlatform.macOS || TargetPlatform.windows:
      yield* _entries('libserialport', 'libserialport');
    case TargetPlatform.iOS || TargetPlatform.fuchsia:
  }
});

/// The licenses in a file that holds several, each starting with the names of
/// what it applies to. The first part describes the file. The map engine's is
/// made by tool/update_map_licenses.dart.
Stream<LicenseEntry> _entries(String package, String file) async* {
  final text = await rootBundle.loadString('assets/licenses/$file.txt');
  for (final entry in text.split('\n${'-' * 80}\n').skip(1)) {
    yield LicenseEntryWithLineBreaks([package], entry);
  }
}
