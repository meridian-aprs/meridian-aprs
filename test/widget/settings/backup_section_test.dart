import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/database/meridian_database.dart';
import 'package:meridian_aprs/screens/settings/backup_section.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/test_database.dart';

class _FakePicker extends BackupFilePicker {
  Uint8List? file;
  String? name;

  @override
  Future<bool> save(String name, Uint8List bytes) async {
    this.name = name;
    file = bytes;
    return true;
  }

  @override
  Future<Uint8List?> open() async => file;
}

void main() {
  late _FakePicker picker;
  late Directory directory;
  late File pending;

  Future<void> pump(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({'user_callsign': 'W1AW'});
    picker = _FakePicker();
    directory = Directory.systemTemp.createTempSync('backup_section');
    addTearDown(() => directory.deleteSync(recursive: true));
    pending = File('${directory.path}/pending_restore.json');
    final db = buildTestDatabase();
    addTearDown(db.close);
    await tester.pumpWidget(
      Provider<MeridianDatabase>.value(
        value: db,
        child: MaterialApp(
          home: Scaffold(
            body: BackupSection(
              picker: picker,
              directory: () async => directory,
            ),
          ),
        ),
      ),
    );
  }

  /// Taps [text], and lets the files and the database do real work.
  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('backs up, then restores after a confirmation', (tester) async {
    await pump(tester);
    await tap(tester, 'Back up to a file');
    expect(picker.name, matches(r'^meridian-backup-\d{4}-\d\d-\d\d\.json$'));
    expect(find.textContaining('Backup saved'), findsOneWidget);

    await tap(tester, 'Restore from a file');
    expect(find.textContaining('W1AW backup from'), findsOneWidget);
    expect(find.textContaining('0 messages'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(pending.existsSync(), isFalse);

    await tap(tester, 'Restore from a file');
    await tap(tester, 'Replace');
    expect(find.text('Ready to restore'), findsOneWidget);
    expect(find.text('Close Meridian'), findsOneWidget);
    expect(pending.readAsBytesSync(), picker.file);
  });

  testWidgets('says why a file can not be restored', (tester) async {
    await pump(tester);
    picker.file = utf8.encode('hello');
    await tap(tester, 'Restore from a file');
    expect(find.textContaining('not a Meridian backup'), findsOneWidget);
    expect(find.text('Restore this backup?'), findsNothing);
    expect(pending.existsSync(), isFalse);
  });

  testWidgets('choosing no file changes nothing', (tester) async {
    await pump(tester);
    await tap(tester, 'Restore from a file');
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('on iOS, asks the user to close the app', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: const RestoreReadyScreen(),
      ),
    );
    expect(find.textContaining('open it again to finish'), findsOneWidget);
    expect(find.text('Close Meridian'), findsNothing);
  });
}
