import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:maplibre_native/src/notices.dart';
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
    expect(find.text('meridianaprs.com/privacy'), findsOneWidget);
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

  for (final (platform, packages) in [
    (TargetPlatform.android, {'Inter typeface', 'Android libraries'}),
    (TargetPlatform.iOS, {'Inter typeface'}),
    (TargetPlatform.windows, {'Inter typeface', 'libserialport'}),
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
    });
  }

  // One list that can't be read, such as a package's own, breaks the page.
  testWidgets('the licenses page opens, with the map engine', (tester) async {
    tester.view.physicalSize = const Size(400, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    LicenseRegistry.reset();
    registerNotices(windows: true);
    registerBundledLicenses();
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: AboutSettingsContent())),
    );
    await tester.tap(find.text('Open source licenses'));
    // The page shows a spinner while it reads the lists.
    for (
      var i = 0;
      i < 100 && find.text('Android libraries').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    for (final package in ['Android libraries', 'earcut', 'Inter typeface']) {
      await tester.scrollUntilVisible(
        find.text(package),
        500,
        scrollable: find.byType(Scrollable).last,
      );
    }
  });
}
