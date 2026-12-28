import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

/// Adds licenses of bundled files that aren't Dart packages, which Flutter
/// does not collect by itself, to the open source licenses page.
void registerBundledLicenses() => LicenseRegistry.addLicense(() async* {
  yield LicenseEntryWithLineBreaks([
    'Inter typeface',
  ], await rootBundle.loadString('assets/licenses/inter.txt'));
});
