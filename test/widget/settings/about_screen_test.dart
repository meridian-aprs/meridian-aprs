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
}
