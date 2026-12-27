/// AX.25 UI frame encoder.
///
/// Encodes [Ax25Frame] data models to raw AX.25 byte arrays suitable for
/// wrapping in a KISS frame and transmitting via [KissTncTransport.sendFrame].
/// Pure Dart — no platform imports.
library;

import 'dart:typed_data';

import 'ax25_frame.dart';
import '../packet/aprs_identity.dart';
import '../packet/aprs_text.dart';

/// Encodes AX.25 UI frames to byte arrays.
///
/// Usage:
/// ```dart
/// final frame = Ax25Encoder.buildAprsFrame(
///   sourceCallsign: 'W1AW',
///   sourceSsid: 9,
///   infoField: '!4903.50N/07201.75W>Comment',
/// );
/// final bytes = Ax25Encoder.encodeUiFrame(frame);
/// await transport.sendFrame(bytes); // KissFramer.encode() applied inside transport
/// ```
class Ax25Encoder {
  Ax25Encoder._();

  // -------------------------------------------------------------------------
  // Public API
  // -------------------------------------------------------------------------

  /// The most digipeaters an AX.25 frame can have.
  static const maxDigipeaters = 8;

  /// The path of an APRS transmission that doesn't choose its own.
  static const defaultDigipeaterPath = ['WIDE1-1', 'WIDE2-1'];

  /// Converts a TNC2 line (`SOURCE>DEST,PATH:info`), the form APRS-IS uses, to
  /// the bytes of an AX.25 frame. Returns null when it isn't one.
  ///
  /// Only the source and the info field are taken from [line]. An empty
  /// [digipeaterPath] means [defaultDigipeaterPath]. Throws [ArgumentError]
  /// when the source or path isn't valid.
  static Uint8List? fromTnc2Line(String line, {List<String>? digipeaterPath}) {
    final sourceEnd = line.indexOf('>');
    final headerEnd = line.indexOf(':');
    if (sourceEnd < 0 || headerEnd <= sourceEnd) return null;

    final source = Ax25Address.parse(line.substring(0, sourceEnd).trim());
    return encodeUiFrame(
      buildAprsFrame(
        sourceCallsign: source.callsign,
        sourceSsid: source.ssid,
        infoField: line.substring(headerEnd + 1),
        digipeaterAliases: digipeaterPath == null || digipeaterPath.isEmpty
            ? defaultDigipeaterPath
            : digipeaterPath,
      ),
    );
  }

  /// Builds an [Ax25Frame] for an APRS transmission.
  ///
  /// [infoField] is the raw APRS info string (everything after the `:`
  /// separator in an APRS-IS line, i.e. the DTI + data body).
  /// [digipeaterAliases] defaults to [defaultDigipeaterPath].
  ///
  /// Throws [ArgumentError] when an address isn't valid, or the path has more
  /// than [maxDigipeaters].
  static Ax25Frame buildAprsFrame({
    required String sourceCallsign,
    required int sourceSsid,
    required String infoField,
    List<String> digipeaterAliases = defaultDigipeaterPath,
  }) {
    final digipeaters = parsePath(digipeaterAliases);

    return Ax25Frame(
      destination: Ax25Address(callsign: AprsIdentity.tocall, ssid: 0),
      source: Ax25Address(
        callsign: sourceCallsign.toUpperCase(),
        ssid: sourceSsid,
      )..checkValid(),
      digipeaters: digipeaters,
      control: 0x03, // UI frame
      pid: 0xF0, // No layer 3
      info: encodeAprsText(infoField),
    );
  }

  /// Parses the addresses of a digipeater path. Throws [ArgumentError] when it
  /// can't be sent.
  static List<Ax25Address> parsePath(List<String> aliases) {
    if (aliases.length > maxDigipeaters) {
      throw ArgumentError.value(
        aliases.join(','),
        'path',
        'has more than $maxDigipeaters digipeaters',
      );
    }
    return aliases.map(Ax25Address.parse).toList();
  }

  /// Encodes an [Ax25Frame] to raw AX.25 bytes (no KISS wrapping).
  ///
  /// Wire format:
  /// ```
  /// [DEST addr 7 bytes][SRC addr 7 bytes][digi addr 7 bytes each]
  /// [control 1 byte][pid 1 byte][info N bytes]
  /// ```
  ///
  /// The end-of-address-list bit (LSB of the SSID byte) is set on the last
  /// address in the address field.
  static Uint8List encodeUiFrame(Ax25Frame frame) {
    final buf = <int>[];

    final allAddresses = [
      frame.destination,
      frame.source,
      ...frame.digipeaters,
    ];

    for (var i = 0; i < allAddresses.length; i++) {
      final addr = allAddresses[i];
      final isLast = i == allAddresses.length - 1;
      _encodeAddress(buf, addr, isLast: isLast, isDestination: i == 0);
    }

    buf.add(frame.control);
    buf.add(frame.pid);
    buf.addAll(frame.info);

    return Uint8List.fromList(buf);
  }

  // -------------------------------------------------------------------------
  // Internal
  // -------------------------------------------------------------------------

  /// Appends the 7-byte AX.25 address encoding for [addr] to [buf].
  ///
  /// AX.25 address field layout (7 bytes per address):
  /// - Bytes 0–5: ASCII callsign characters, each shifted left by 1 bit,
  ///   space-padded to 6 characters.
  /// - Byte 6 (SSID byte): `C/H|RR|SSID|END`
  ///   - bit 7 (C/H): C-bit = 1 for destination (command frame); H-bit = 0
  ///     for source and all digipeaters on a newly transmitted frame
  ///     (AX.25 v2.2 §3.12.4).
  ///   - bits 6–5 (RR): reserved, set to 1
  ///   - bits 4–1 (SSID): SSID value 0–15
  ///   - bit 0 (END): 1 if this is the last address in the list
  static void _encodeAddress(
    List<int> buf,
    Ax25Address addr, {
    required bool isLast,
    required bool isDestination,
  }) {
    addr.checkValid();
    final cs = addr.callsign.toUpperCase().padRight(6);
    for (final ch in cs.codeUnits) {
      buf.add((ch & 0xFF) << 1);
    }

    // SSID byte:
    //   bit 7: C-bit — 1 for destination (command), 0 for source and digis.
    //           Digipeater H-bit must also be 0 on a newly transmitted frame.
    //   bits 6–5: reserved, both set to 1
    //   bits 4–1: SSID nibble
    //   bit 0: end-of-address-list
    final cBit = isDestination ? 0x80 : 0x00;
    final reserved = 0x60; // bits 6 and 5 always 1
    final ssidBits = (addr.ssid & 0x0F) << 1;
    final endBit = isLast ? 0x01 : 0x00;
    buf.add(cBit | reserved | ssidBits | endBit);
  }
}
