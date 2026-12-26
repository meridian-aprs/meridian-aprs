import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/screens/packet_log_screen.dart';
import 'package:meridian_aprs/services/station_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/test_database.dart';

void main() {
  const position = 'W1POS>APMDN0:!4903.50N/07201.75W>here';
  const status = 'W1STA>APMDN0:>on the air';

  Future<StationService> pump(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final db = buildTestDatabase();
    final service = StationService(
      stationDao: db.stationDao,
      packetDao: db.packetDao,
    );
    addTearDown(() async {
      await service.stop();
      await db.close();
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<StationService>.value(
        value: service,
        child: MaterialApp(home: PacketLogScreen(service: service)),
      ),
    );
    return service;
  }

  testWidgets('empty until a packet arrives', (tester) async {
    final service = await pump(tester);
    expect(find.text('No packets yet'), findsOneWidget);

    await service.ingestLine(position);
    await tester.pump();
    expect(find.text('No packets yet'), findsNothing);
    expect(find.text('W1POS'), findsOneWidget);
  });

  testWidgets('filter chips narrow the list', (tester) async {
    final service = await pump(tester);
    await service.ingestLine(position);
    await service.ingestLine(status);
    await tester.pumpAndSettle();
    expect(find.text('W1POS'), findsOneWidget);
    expect(find.text('W1STA'), findsOneWidget);

    Finder chip(String label) => find.widgetWithText(ChoiceChip, label);
    await tester.tap(chip('POS'));
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(chip('POS')).selected, isTrue);
    expect(tester.widget<ChoiceChip>(chip('ALL')).selected, isFalse);
    expect(find.text('W1POS'), findsOneWidget);
    expect(find.text('W1STA'), findsNothing);

    await tester.tap(chip('WX'));
    await tester.pumpAndSettle();
    expect(find.text('No packets yet'), findsOneWidget);

    await tester.tap(chip('ALL'));
    await tester.pumpAndSettle();
    expect(find.text('W1STA'), findsOneWidget);
  });

  testWidgets('tapping a packet shows its raw line', (tester) async {
    final service = await pump(tester);
    await service.ingestLine(position);
    await tester.pumpAndSettle();
    await tester.tap(find.text('W1POS'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SelectableText, position), findsOneWidget);
  });
}
