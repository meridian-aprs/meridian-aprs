import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/transport/aprs_transport.dart';
import 'package:meridian_aprs/ui/widgets/meridian_status_pill.dart';

void main() {
  testWidgets('a warning replaces the label', (tester) async {
    Future<void> pump(String? warning) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeridianStatusPill(
            status: ConnectionStatus.connected,
            label: 'Connected',
            warning: warning,
          ),
        ),
      ),
    );

    await pump(null);
    expect(find.text('Connected'), findsOneWidget);
    await pump('Login failed');
    expect(find.text('Connected'), findsNothing);
    expect(find.text('Login failed'), findsOneWidget);
  });
}
