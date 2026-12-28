import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/config/app_version.dart';
import 'package:meridian_aprs/config/bundled_licenses.dart';
import 'package:meridian_aprs/screens/settings/category/about_screen.dart';

void main() {
  testWidgets('shows the version, where the source is, and who to credit', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: AboutSettingsContent())),
    );
    expect(find.text('Version $kAppVersion'), findsOneWidget);
    expect(find.text('github.com/meridian-aprs/meridian-aprs'), findsOneWidget);
    for (final credit in [
      'OpenStreetMap',
      'OpenMapTiles',
      'MapLibre',
      'CC BY-SA 2.0',
      'Inter Project Authors',
    ]) {
      expect(find.textContaining(credit), findsOneWidget, reason: credit);
    }
  });

  testWidgets('the licenses page includes the bundled font', (tester) async {
    registerBundledLicenses();
    final entries = await tester.runAsync(
      () => LicenseRegistry.licenses
          .where((entry) => entry.packages.contains('Inter typeface'))
          .toList(),
    );
    expect(
      entries!.single.paragraphs.map((p) => p.text).join(' '),
      contains('SIL OPEN FONT LICENSE'),
    );
  });

  // Fails after an update of the maplibre package, until
  // tool/update_map_licenses.dart is run.
  test('the map engine licenses are for the version in use', () {
    final version = RegExp(
      r'^  maplibre_native_ffi:\n(?: {4}.*\n)*? {4}version: "(.*)"',
      multiLine: true,
    ).firstMatch(File('pubspec.lock').readAsStringSync())!.group(1);
    expect(
      File('assets/licenses/map_engine.txt').readAsLinesSync().first,
      'maplibre_native_ffi $version',
    );
  });

  for (final (platform, packages) in [
    (
      TargetPlatform.android,
      {'Inter typeface', 'Map engine (MapLibre Native)', 'Android libraries'},
    ),
    (TargetPlatform.iOS, {'Inter typeface', 'Map engine (MapLibre Native)'}),
    (
      TargetPlatform.windows,
      {'Inter typeface', 'Map engine (MapLibre Native)', 'libserialport'},
    ),
  ]) {
    testWidgets('lists what is bundled on ${platform.name}', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      LicenseRegistry.reset();
      registerBundledLicenses();
      final entries = await tester.runAsync(LicenseRegistry.licenses.toList);
      debugDefaultTargetPlatformOverride = null;
      expect({for (final e in entries!) ...e.packages}, packages);
      for (final entry in entries) {
        expect(entry.paragraphs, isNotEmpty);
      }
      if (platform == TargetPlatform.windows) return;
      expect(
        entries.where((e) => e.packages.first.startsWith('Map engine')).length,
        greaterThan(100),
      );
    });
  }
}
