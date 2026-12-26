import 'package:flutter_test/flutter_test.dart';

import 'package:meridian_aprs/core/ax25/ax25_encoder.dart';
import 'package:meridian_aprs/core/ax25/ax25_frame.dart';
import 'package:meridian_aprs/core/packet/aprs_packet.dart';
import 'package:meridian_aprs/core/packet/aprs_parser.dart';
import 'package:meridian_aprs/core/ax25/ax25_parser.dart';

void main() {
  group('Ax25Encoder.buildAprsFrame', () {
    test('sets destination to APMDN0', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 9,
        infoField: '!3910.00N/07700.00W>',
      );
      expect(frame.destination.callsign, equals('APMDN0'));
      expect(frame.destination.ssid, equals(0));
    });

    test('sets source callsign and SSID', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'kb1xyz',
        sourceSsid: 3,
        infoField: '>Status',
      );
      expect(frame.source.callsign, equals('KB1XYZ'));
      expect(frame.source.ssid, equals(3));
    });

    test('default digipeaters are WIDE1-1 and WIDE2-1', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!test',
      );
      expect(frame.digipeaters.length, equals(2));
      expect(frame.digipeaters[0].callsign, equals('WIDE1'));
      expect(frame.digipeaters[0].ssid, equals(1));
      expect(frame.digipeaters[1].callsign, equals('WIDE2'));
      expect(frame.digipeaters[1].ssid, equals(1));
    });

    test('stores info field as code units', () {
      const info = '!3910.00N/07700.00W>';
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: info,
      );
      expect(String.fromCharCodes(frame.info), equals(info));
    });

    test('control byte is 0x03 (UI frame)', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
      );
      expect(frame.control, equals(0x03));
    });

    test('PID byte is 0xF0 (no layer 3)', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
      );
      expect(frame.pid, equals(0xF0));
    });
  });

  group('Ax25Encoder.encodeUiFrame', () {
    test('produces byte sequence parseable by Ax25Parser round-trip', () {
      const sourceCallsign = 'W1AW';
      const sourceSsid = 9;
      const info = '!3910.00N/07700.00W>';

      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: sourceCallsign,
        sourceSsid: sourceSsid,
        infoField: info,
      );
      final bytes = Ax25Encoder.encodeUiFrame(frame);
      expect(bytes, isNotEmpty);

      // Round-trip: decode with Ax25Parser.
      final parser = Ax25Parser();
      final result = parser.parseFrame(bytes);
      switch (result) {
        case Ax25Ok(:final frame):
          expect(frame.source.callsign, equals(sourceCallsign));
          expect(frame.source.ssid, equals(sourceSsid));
          expect(frame.destination.callsign, equals('APMDN0'));
          expect(String.fromCharCodes(frame.info), equals(info));
        case Ax25Err(:final reason):
          fail('Expected Ax25Ok but got Ax25Err: $reason');
      }
    });

    test('end-of-address-list bit set on last address byte', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
        digipeaterAliases: [], // no digipeaters → source is last address
      );
      final bytes = Ax25Encoder.encodeUiFrame(frame);
      // Source ends at byte index 13 (dest 7 bytes + source 7 bytes = 14 bytes)
      // The end-bit (LSB) of the last address SSID byte should be 1.
      final sourceSsidByte = bytes[13];
      expect(
        sourceSsidByte & 0x01,
        equals(1),
        reason: 'End-of-address-list bit must be 1 on last address',
      );
    });

    test('destination address bytes are correctly shifted', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
        digipeaterAliases: [],
      );
      final bytes = Ax25Encoder.encodeUiFrame(frame);
      // First 6 bytes are the destination callsign shifted left.
      // Destination is APMDN0: 'A' = 0x41 → 0x82, 'P' = 0x50 → 0xA0,
      // 'M' = 0x4D → 0x9A, etc.
      expect(bytes[0], equals('A'.codeUnitAt(0) << 1));
      expect(bytes[1], equals('P'.codeUnitAt(0) << 1));
      expect(bytes[2], equals('M'.codeUnitAt(0) << 1));
    });

    // -------------------------------------------------------------------------
    // B2: C/H-bit correctness (AX.25 v2.2 §3.12.4)
    // -------------------------------------------------------------------------

    test('destination SSID byte has C-bit (bit 7) set', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
        digipeaterAliases: [],
      );
      final bytes = Ax25Encoder.encodeUiFrame(frame);
      // Destination SSID byte is at index 6.
      final destSsidByte = bytes[6];
      expect(
        destSsidByte & 0x80,
        equals(0x80),
        reason: 'Destination C-bit (bit 7) must be 1 (command frame)',
      );
    });

    test('source SSID byte has C/H-bit (bit 7) clear', () {
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
        digipeaterAliases: [],
      );
      final bytes = Ax25Encoder.encodeUiFrame(frame);
      // Source SSID byte is at index 13.
      final srcSsidByte = bytes[13];
      expect(
        srcSsidByte & 0x80,
        equals(0),
        reason: 'Source H-bit (bit 7) must be 0 on a newly transmitted frame',
      );
    });

    test('digipeater SSID bytes have H-bit (bit 7) clear', () {
      // Two digipeaters: WIDE1-1 and WIDE2-1.
      final frame = Ax25Encoder.buildAprsFrame(
        sourceCallsign: 'W1AW',
        sourceSsid: 0,
        infoField: '!',
        // Uses the default ['WIDE1-1', 'WIDE2-1']
      );
      final bytes = Ax25Encoder.encodeUiFrame(frame);
      // Layout: dest(7) + src(7) + digi0(7) + digi1(7) = 28 address bytes.
      // Digi0 SSID byte at index 20; digi1 SSID byte at index 27.
      final digi0SsidByte = bytes[20];
      final digi1SsidByte = bytes[27];
      expect(
        digi0SsidByte & 0x80,
        equals(0),
        reason: 'Digipeater 0 H-bit (bit 7) must be 0 on a new frame',
      );
      expect(
        digi1SsidByte & 0x80,
        equals(0),
        reason: 'Digipeater 1 H-bit (bit 7) must be 0 on a new frame',
      );
    });
  });

  group('Ax25Encoder.fromTnc2Line', () {
    Ax25Frame decode(String line, {List<String>? path}) {
      final bytes = Ax25Encoder.fromTnc2Line(line, digipeaterPath: path)!;
      return (const Ax25Parser().parseFrame(bytes) as Ax25Ok).frame;
    }

    test('takes the source and info field from the line', () {
      final frame = decode('w1aw-9>APRS,TCPIP*:>a:b>c');
      expect('${frame.source}', 'W1AW-9');
      expect('${frame.destination}', 'APMDN0');
      expect(String.fromCharCodes(frame.info), '>a:b>c');
      expect(decode('W1AW>APRS:>x').source.ssid, 0);
    });

    test('uses the given path, or the default one', () {
      expect(decode('W1AW>APRS:>x').pathString, 'WIDE1-1,WIDE2-1');
      expect(decode('W1AW>APRS:>x', path: []).pathString, 'WIDE1-1,WIDE2-1');
      expect(decode('W1AW>APRS:>x', path: ['WIDE2-2']).pathString, 'WIDE2-2');
    });

    test('returns null for a line without a header', () {
      for (final line in ['', 'W1AW', 'W1AW>APRS', 'W1AW:>x', ':a>b']) {
        expect(Ax25Encoder.fromTnc2Line(line), isNull, reason: line);
      }
    });
  });

  test('addresses that would go out as another one are refused (#144)', () {
    for (final (source, path) in [
      ('W1AWXYZ', 'WIDE1-1'),
      ('W1AW-16', 'WIDE1-1'),
      ('W1AW-A', 'WIDE1-1'),
      ('', 'WIDE1-1'),
      ('W1 AW', 'WIDE1-1'),
      ('W1AW', 'WIDE2-22'),
      ('W1AW', 'WIDE2-2*'),
      ('W1AW', 'TOOLONG-1'),
    ]) {
      expect(
        () =>
            Ax25Encoder.fromTnc2Line('$source>APRS:>x', digipeaterPath: [path]),
        throwsArgumentError,
        reason: '$source via $path',
      );
    }
    expect(
      () => Ax25Encoder.parsePath(List.filled(9, 'WIDE1-1')),
      throwsArgumentError,
    );
  });

  group('text encoding (#142)', () {
    test('text survives the trip over RF', () {
      for (final text in [
        'plain',
        'caf\u00E9',
        'ok \u2705 \u{1F468}\u200D\u{1F469}',
      ]) {
        final bytes = Ax25Encoder.encodeUiFrame(
          Ax25Encoder.buildAprsFrame(
            sourceCallsign: 'W1AW',
            sourceSsid: 9,
            infoField: ':W2AW     :$text{1',
          ),
        );
        final packet = AprsParser().parseFrame(
          bytes,
          receivedAt: DateTime.utc(2026),
        );
        expect((packet as MessagePacket).message, text);
      }
    });

    test('a callsign or alias that is not ASCII is refused', () {
      for (final (call, alias) in [
        ('W1\u00C9', 'WIDE1-1'),
        ('W1AW', 'W\u00CFDE'),
      ]) {
        expect(
          () => Ax25Encoder.buildAprsFrame(
            sourceCallsign: call,
            sourceSsid: 0,
            infoField: '>x',
            digipeaterAliases: [alias],
          ),
          throwsArgumentError,
        );
      }
    });
  });
}
