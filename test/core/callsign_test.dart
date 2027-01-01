import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/callsign.dart';

void main() {
  test('accepts callsign formats from around the world', () {
    for (final callsign in [
      'W1A', 'K1ABC', 'KM4XYZ', 'w1abc-9', 'W1ABC-15', // United States
      'M0ABC', '2E0ABC', // United Kingdom
      'S57ABC', '9A1AA', 'E71AA', '4X1AB', '3DA0XX', 'VP2EAB', 'R1ABCD',
    ]) {
      expect(isValidCallsign(callsign), isTrue, reason: callsign);
    }
  });

  test('rejects everything else', () {
    for (final value in [
      '', 'NOCALL', 'N0CALL', 'n0call-9', 'HELLO', 'W1', 'ABC', '12345', //
      'W1ABC-', 'W1ABC-9-7', 'W1ABC-123', 'WB4ABCD', 'W1 ABC', ' W1ABC',
      'W1ABC\r\n', 'WIDE1-1',
    ]) {
      expect(isValidCallsign(value), isFalse, reason: '"$value"');
    }
  });
}
