import 'dart:math';
import 'dart:typed_data';

import '../ax25/ax25_parser.dart';
import 'aprs_packet.dart';
import 'aprs_text.dart';
import 'device_resolver.dart';

/// Decoded csT (course/speed/altitude) triplet from a compressed position.
///
/// [comment] is the remaining info string after the three csT bytes have been
/// consumed.  All numeric fields are null when not present or not applicable.
class _CsT {
  const _CsT({this.course, this.speed, this.altitude, required this.comment});
  final int? course;
  final double? speed;
  final double? altitude;
  final String comment;
}

/// Mutable scratch holder for the scalar fields scanned out of a weather-data
/// string. Used by both standalone (`_`) and positioned weather parsing.
class _WxFields {
  int? windDir;
  double? windSpeed;
  double? windGust;
  double? temperature;
  int? humidity;
  double? pressure;
  double? rainfall1h;
  double? rainfall24h;
  double? rainSinceMidnight;
}

/// Full APRS packet parser.
///
/// [parse] accepts an APRS-IS text line and returns a typed [AprsPacket].
/// It never throws — malformed input always yields [UnknownPacket].
///
/// [parseFrame] accepts raw AX.25 frame bytes (stub; APRS-IS is the current
/// use case). Returns [UnknownPacket] for now.
class AprsParser {
  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// Parse one APRS-IS line.
  ///
  /// Format: `SOURCE>DEST,PATH:INFO`
  ///
  /// [receivedAt] stamps the moment the packet arrived. The parser is pure
  /// w.r.t. wall-clock — callers (typically [StationService] at the transport
  /// boundary) supply the timestamp so tests can inject deterministic time.
  AprsPacket parse(
    String line, {
    required DateTime receivedAt,
    PacketSource transportSource = PacketSource.aprsIs,
  }) {
    return _parseInternal(
      line: line,
      rawLine: line,
      receivedAt: receivedAt,
      transportSource: transportSource,
      depth: 0,
    );
  }

  /// Maximum third-party (`}`) unwrapping depth. One level covers all real
  /// traffic (an igate re-injecting a heard packet); the small cap is a guard
  /// against pathological/looped nesting so [parse] keeps its never-throws,
  /// always-terminates contract.
  static const int _kMaxThirdPartyDepth = 2;

  /// Core parse used by [parse] and by third-party unwrapping.
  ///
  /// [line] is the packet text actually being decoded — for a third-party
  /// payload this is the *inner* packet. [rawLine] is the original outer line
  /// stamped onto every produced packet so the Raw Packet display and the
  /// re-parse-from-DB path both see the complete frame. [depth] tracks
  /// third-party nesting.
  AprsPacket _parseInternal({
    required String line,
    required String rawLine,
    required DateTime receivedAt,
    required PacketSource transportSource,
    required int depth,
  }) {
    // Ignore blank lines and server comment lines.
    if (line.isEmpty || line.startsWith('#')) {
      return _unknown(
        rawLine,
        '',
        '',
        [],
        'Server comment or empty line',
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // Split header from info field at the first colon.
    final colonIdx = line.indexOf(':');
    if (colonIdx < 0 || colonIdx + 1 > line.length) {
      return _unknown(
        rawLine,
        '',
        '',
        [],
        'No colon separator found',
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final header = line.substring(0, colonIdx);
    final info = colonIdx + 1 < line.length ? line.substring(colonIdx + 1) : '';

    // Parse header: SOURCE>DEST,p1,p2,...
    final gtIdx = header.indexOf('>');
    if (gtIdx <= 0) {
      return _unknown(
        rawLine,
        '',
        '',
        [],
        'No > in header',
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }
    final source = header.substring(0, gtIdx);
    final destAndPath = header.substring(gtIdx + 1);
    final pathParts = destAndPath.split(',');
    final destination = pathParts.isNotEmpty ? pathParts.first : '';
    final path = pathParts.length > 1 ? pathParts.sublist(1) : <String>[];

    if (info.isEmpty) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Empty info field',
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final dti = info[0];

    try {
      return _dispatch(
        dti: dti,
        info: info,
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        transportSource: transportSource,
        depth: depth,
      );
    } catch (_) {
      // Belt-and-suspenders: never propagate exceptions.
      return UnknownPacket(
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        transportSource: transportSource,
        reason: 'Unhandled parse exception',
        rawInfo: info,
      );
    }
  }

  /// Parse raw AX.25 frame bytes.
  ///
  /// [receivedAt] stamps the moment the frame arrived. See [parse] for the
  /// rationale.
  AprsPacket parseFrame(
    Uint8List frameBytes, {
    required DateTime receivedAt,
    PacketSource transportSource = PacketSource.aprsIs,
  }) {
    final result = const Ax25Parser().parseFrame(frameBytes);
    if (result is Ax25Err) {
      return UnknownPacket(
        rawLine: '',
        source: '',
        destination: '',
        path: const [],
        receivedAt: receivedAt,
        transportSource: transportSource,
        reason: 'AX.25 decode failed: ${result.reason}',
      );
    }
    final frame = (result as Ax25Ok).frame;
    // Strip trailing CR/LF that some TNCs (e.g. Mobilinkd, Direwolf) append to
    // the AX.25 info field.  Without this, message IDs like '003\r' never match
    // outgoing wireIds and ACK handling silently fails.
    final infoStr = decodeAprsText(frame.info).trimRight();
    final pathStr = frame.pathString.isEmpty ? '' : ',${frame.pathString}';
    final reconstructed =
        '${frame.source}>${frame.destination}$pathStr:$infoStr';
    return parse(
      reconstructed,
      receivedAt: receivedAt,
      transportSource: transportSource,
    );
  }

  // ---------------------------------------------------------------------------
  // DTI dispatch
  // ---------------------------------------------------------------------------

  AprsPacket _dispatch({
    required String dti,
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
    required int depth,
  }) {
    switch (dti) {
      // Position without timestamp — no messaging (!) or messaging (=)
      case '!':
      case '=':
        return _parsePosition(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          hasTimestamp: false,
          hasMessaging: dti == '=',
          transportSource: transportSource,
        );

      // Position with timestamp — no messaging (/) or messaging (@)
      case '/':
      case '@':
        return _parsePosition(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          hasTimestamp: true,
          hasMessaging: dti == '@',
          transportSource: transportSource,
        );

      case ';':
        return _parseObject(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      case ')':
        return _parseItem(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      case ':':
        return _parseMessage(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      case '_':
        return _parseWeather(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      case '>':
        return _parseStatus(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      // General query (e.g. ?APRS?). Directed queries arrive inside a message
      // (DTI ':') and are handled there.
      case '?':
        return _parseQuery(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      // Station capabilities (e.g. <IGATE,MSG_CNT=2,LOC_CNT=18).
      case '<':
        return _parseCapabilities(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      // Mic-E
      case '`':
      case "'":
        return _parseMicE(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      // Telemetry data report.
      case 'T':
        return _parseTelemetry(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );

      // Third-party traffic: an igate/gateway re-injecting a packet it heard.
      // The info field after the `}` indicator is a complete inner packet.
      case '}':
        return _parseThirdParty(
          info: info,
          rawLine: rawLine,
          source: source,
          destination: destination,
          path: path,
          receivedAt: receivedAt,
          transportSource: transportSource,
          depth: depth,
        );

      default:
        return _unknown(
          rawLine,
          source,
          destination,
          path,
          'Unrecognised DTI: $dti',
          rawInfo: info,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );
    }
  }

  // ---------------------------------------------------------------------------
  // Third-party traffic  (DTI: })
  // ---------------------------------------------------------------------------

  /// Decode third-party traffic by unwrapping the embedded inner packet.
  ///
  /// Format: `}` immediately followed by a complete APRS packet
  /// (`SOURCE>DEST,PATH:INFO`). The inner packet is re-parsed and returned as
  /// its own typed packet — attributed to the *inner* source — with
  /// [AprsPacket.thirdPartyVia] stamped to the relaying gateway (the outer
  /// [source]). [rawLine] stays the full outer line so the re-parse-from-DB
  /// path stays deterministic and the Raw Packet display shows the whole frame.
  AprsPacket _parseThirdParty({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
    required int depth,
  }) {
    if (depth >= _kMaxThirdPartyDepth) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Third-party nesting too deep',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final inner = info.substring(1); // strip the leading '}'
    if (inner.isEmpty) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Empty third-party payload',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final innerPacket = _parseInternal(
      line: inner,
      rawLine: rawLine,
      receivedAt: receivedAt,
      transportSource: transportSource,
      depth: depth + 1,
    );
    // Attribute the relay to the gateway that re-injected this packet.
    innerPacket.thirdPartyVia = source;
    return innerPacket;
  }

  // ---------------------------------------------------------------------------
  // Telemetry parsing  (DTI: T)
  // ---------------------------------------------------------------------------

  // Splits a digital-bits token into the leading run of 0/1 bits and any
  // trailing comment text (some senders append free text after the bit field).
  static final _telemetryBitsRe = RegExp(r'^([01]+)(.*)$', dotAll: true);

  /// Decode a telemetry data report: `T#sss,a1,a2,a3,a4,a5,bbbbbbbb[comment]`.
  ///
  /// The leading `#` is conventional but some encoders omit it; the sequence
  /// id may be numeric ("014") or the literal "MIC". Up to five analog
  /// channels precede an eight-bit digital field. Missing or unparseable
  /// fields decode to null/false rather than failing the whole packet — `T` is
  /// telemetry-only per APRS spec, so we always return a [TelemetryPacket].
  AprsPacket _parseTelemetry({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    var payload = info.substring(1); // drop the 'T' DTI
    if (payload.startsWith('#')) payload = payload.substring(1);

    final tokens = payload.split(',');
    final sequence = tokens.isNotEmpty ? tokens.first.trim() : '';

    final analog = <double?>[];
    for (var i = 1; i <= 5 && i < tokens.length; i++) {
      analog.add(double.tryParse(tokens[i].trim()));
    }

    var digital = const <bool>[];
    String? comment;
    if (tokens.length > 6) {
      final bitsToken = tokens[6];
      final m = _telemetryBitsRe.firstMatch(bitsToken);
      if (m != null) {
        digital = [for (final c in m.group(1)!.split('')) c == '1'];
        final rest = m.group(2)!;
        if (rest.isNotEmpty) comment = rest;
      } else if (bitsToken.isNotEmpty) {
        comment = bitsToken;
      }
    }
    // Any tokens past the digital field belong to the comment verbatim
    // (a comment may itself contain commas).
    if (tokens.length > 7) {
      final tail = tokens.sublist(7).join(',');
      comment = (comment == null || comment.isEmpty) ? tail : '$comment,$tail';
    }

    return TelemetryPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      sequence: sequence,
      analog: analog,
      digital: digital,
      comment: comment,
    );
  }

  // ---------------------------------------------------------------------------
  // Position parsing
  // ---------------------------------------------------------------------------

  // Uncompressed position regex.
  // Groups: (lat DDMM.HH)(N|S)(symTable)(lon DDDMM.HH)(E|W)(symCode)(comment)
  //
  // Per APRS 1.0.1 §6 the four trailing digits of the lat (and longitude)
  // mantissa may be replaced with spaces to indicate position ambiguity,
  // working leftward from the last digit. The character classes here accept
  // either a digit or a space at every ambiguity-eligible position; the
  // permissive form (rather than enforcing strict leftward order) matches
  // aprslib and Dire Wolf behaviour.
  static final _uncompressedPosRe = RegExp(
    r'^(\d{2}[\d ]{2}\.[\d ]{2})(N|S)(.)(\d{3}[\d ]{2}\.[\d ]{2})(E|W)(.)(.*)$',
    dotAll: true,
  );

  // Course/speed/altitude comment extensions.
  // Course/speed: "CCC/SSS" — 3-digit course, slash, 3-digit speed (knots).
  static final _courseSpeedRe = RegExp(r'^(\d{3})/(\d{3})');

  // Altitude: "/A=XXXXXX" anywhere in comment (feet).
  static final _altRe = RegExp(r'/A=(\d+)');

  // DHM timestamp: DDHHMMz (UTC) or DDHMM/ (local variant, per Dire Wolf).
  // The 'h' suffix is NOT a valid DHM suffix — it belongs to the HMS format.
  static final _dhmRe = RegExp(r'^(\d{2})(\d{2})(\d{2})[z/]$');

  // HMS timestamp: HHMMSSh — hour/minute/second (local, treated as UTC).
  static final _hmsRe = RegExp(r'^(\d{2})(\d{2})(\d{2})h$');

  AprsPacket _parsePosition({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required bool hasTimestamp,
    required bool hasMessaging,
    required PacketSource transportSource,
  }) {
    // info[0] is the DTI. After that, optionally a 7-char timestamp, then position.
    String posStr;
    DateTime? packetTimestamp;

    if (hasTimestamp) {
      // Need at least DTI + 7 timestamp chars + something for position.
      if (info.length < 9) {
        return _unknown(
          rawLine,
          source,
          destination,
          path,
          'Timestamped position too short',
          rawInfo: info,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );
      }
      final tsStr = info.substring(1, 8); // 7 chars
      packetTimestamp = _parseTimestamp(tsStr, receivedAt);
      posStr = info.substring(8);
    } else {
      posStr = info.substring(1);
    }

    if (posStr.isEmpty) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'No position data after DTI/timestamp',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // Detect compressed vs uncompressed.
    // Compressed position: posStr[0] is the symbol table character (/ \ or
    // overlay), posStr[1..4] are 4 base-91 lat chars (ASCII 33-124),
    // posStr[5..8] are 4 base-91 lon chars, posStr[9] is symbol code.
    // The APRS spec says compressed lat/lon chars are in range [33, 122]
    // (printable ASCII except space and '{'-'~'). We use the presence of
    // base-91 chars to distinguish. A quick heuristic: if posStr[1] is a
    // digit it's uncompressed lat (DDmm.mm format always starts with a digit).
    final bool isCompressed =
        posStr.length >= 10 && !_isUncompressedPos(posStr);

    if (isCompressed) {
      return _parseCompressedPosition(
        posStr: posStr,
        info: info,
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        hasMessaging: hasMessaging,
        packetTimestamp: packetTimestamp,
        transportSource: transportSource,
      );
    } else {
      return _parseUncompressedPosition(
        posStr: posStr,
        info: info,
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        hasMessaging: hasMessaging,
        packetTimestamp: packetTimestamp,
        transportSource: transportSource,
      );
    }
  }

  /// Heuristic to distinguish uncompressed from compressed position strings.
  ///
  /// Uncompressed lat is always `DDMM.HH` — first byte is a digit AND byte
  /// index 4 is a literal `.`. Checking only "starts with a digit" is
  /// insufficient because APRS 1.0.1 §6 / `symbolsX.txt` permits digit
  /// overlays (`\0`, `\8`, `\9`, etc.) on the alternate symbol table — these
  /// are emitted by IRLP/Echolink nodes, 802.11 nodes, gas-station markers,
  /// and other deployed senders. A digit-overlay compressed position would
  /// otherwise be misrouted to the uncompressed parser and silently dropped.
  bool _isUncompressedPos(String posStr) {
    if (posStr.length < 5) return false;
    final c0 = posStr.codeUnitAt(0);
    return c0 >= 0x30 && c0 <= 0x39 && posStr.codeUnitAt(4) == 0x2E;
  }

  AprsPacket _parseUncompressedPosition({
    required String posStr,
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required bool hasMessaging,
    required DateTime? packetTimestamp,
    required PacketSource transportSource,
  }) {
    final m = _uncompressedPosRe.firstMatch(posStr);
    if (m == null) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Uncompressed position regex did not match',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final lat = _ddmm(m.group(1)!, isLat: true) * (m.group(2) == 'S' ? -1 : 1);
    final lon = _ddmm(m.group(4)!, isLat: false) * (m.group(5) == 'W' ? -1 : 1);
    final ambiguity = _ambiguityLevel(m.group(1)!);
    final symbolTable = m.group(3)!;
    final symbolCode = m.group(6)!;
    var comment = m.group(7)!;

    // Weather station: a `_` symbol code means this position carries a weather
    // report — the `ddd/sss` in the course/speed slot is wind direction/speed
    // and the remainder holds the wx fields. Bin as a WeatherPacket WITH the
    // position. The symbol is the only reliable discriminator: a moving station
    // with course/speed has an identical `ddd/sss` but a non-`_` symbol and
    // must stay a PositionPacket. (Compressed `_` weather and object/item/Mic-E
    // weather are not yet promoted — tracked as a follow-up.)
    if (symbolCode == '_') {
      return _buildPositionedWeather(
        comment: comment,
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        transportSource: transportSource,
        lat: lat,
        lon: lon,
        symbolTable: symbolTable,
        symbolCode: symbolCode,
        timestamp: packetTimestamp,
      );
    }

    // Extract course/speed from beginning of comment.
    int? course;
    double? speed;
    final csMatch = _courseSpeedRe.firstMatch(comment);
    if (csMatch != null) {
      final c = int.tryParse(csMatch.group(1)!);
      final s = int.tryParse(csMatch.group(2)!);
      if (c != null && s != null && !(c == 0 && s == 0)) {
        course = c;
        speed = s.toDouble(); // knots
        comment = comment.substring(csMatch.end);
      }
    }

    // Extract altitude from comment.
    double? altitude;
    final altMatch = _altRe.firstMatch(comment);
    if (altMatch != null) {
      final feet = int.tryParse(altMatch.group(1)!);
      if (feet != null) altitude = feet.toDouble();
      // Strip the altitude extension from the comment display.
      comment = comment.replaceFirst(_altRe, '').trim();
    }

    return PositionPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      lat: lat,
      lon: lon,
      symbolTable: symbolTable,
      symbolCode: symbolCode,
      comment: comment,
      altitude: altitude,
      course: course,
      speed: speed,
      hasMessaging: hasMessaging,
      timestamp: packetTimestamp,
      device: DeviceResolver.resolve(tocall: destination),
      positionAmbiguity: ambiguity,
    );
  }

  AprsPacket _parseCompressedPosition({
    required String posStr,
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required bool hasMessaging,
    required DateTime? packetTimestamp,
    required PacketSource transportSource,
  }) {
    // Compressed format (APRS spec chapter 9):
    // posStr: symTable(1) + latChars(4) + lonChars(4) + symCode(1) + csT(3) + comment
    // Each base-91 group: value = (c1-33)*91^3 + (c2-33)*91^2 + (c3-33)*91 + (c4-33)
    if (posStr.length < 10) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Compressed position string too short',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final symbolTable = posStr[0];
    final latChars = posStr.substring(1, 5);
    final lonChars = posStr.substring(5, 9);
    final symbolCode = posStr[9];
    final remainder = posStr.length > 10 ? posStr.substring(10) : '';

    // Decode base-91 lat: L = 90 - (value / 380926)  degrees
    final latVal = _base91Decode4(latChars);
    final lonVal = _base91Decode4(lonChars);
    if (latVal == null || lonVal == null) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Invalid base-91 encoding in compressed position',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final lat = 90.0 - latVal / 380926.0;
    final lon = -180.0 + lonVal / 190463.0;

    // Parse optional csT bytes (course/speed/altitude) via shared helper.
    final cst = _parseCsT(remainder);
    final int? course = cst.course;
    final double? speed = cst.speed;
    final double? altitude = cst.altitude;
    final String comment = cst.comment;

    return PositionPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      lat: lat,
      lon: lon,
      symbolTable: symbolTable,
      symbolCode: symbolCode,
      comment: comment,
      altitude: altitude,
      course: course,
      speed: speed,
      hasMessaging: hasMessaging,
      timestamp: packetTimestamp,
      device: DeviceResolver.resolve(tocall: destination),
    );
  }

  /// Parse the optional csT (course/speed/altitude) triplet from the
  /// [remainder] string that follows the symbol code in a compressed position.
  ///
  /// Per APRS 1.0.1 ch.9 p.39–40:
  ///   - c byte == 0x20 (space): csT bytes carry no data — skip 3 bytes.
  ///   - c byte value (codeUnit - 33) in range 0–89: course/speed, unless the
  ///     T byte indicates GGA source (bits 4–3 of T-33 == 2), in which case
  ///     altitude interpretation takes priority.
  ///   - c byte value == 90 (`{`): radio range — skip 3 bytes, no data.
  ///   - T byte NMEA source (bits 4–3 of T-33) == 2 (GGA): altitude in feet
  ///     = 1.002^(cByte * 91 + sByte).
  ///
  /// Returns a [_CsT] record with decoded values and the post-csT comment.
  _CsT _parseCsT(String remainder) {
    if (remainder.isEmpty) {
      return _CsT(comment: '');
    }
    // Space c byte: csT bytes present but carry no data — skip 3 bytes.
    if (remainder.codeUnitAt(0) == 0x20) {
      return _CsT(comment: remainder.length > 3 ? remainder.substring(3) : '');
    }
    if (remainder.length >= 3) {
      final cByte = remainder[0].codeUnitAt(0) - 33;
      final sByte = remainder[1].codeUnitAt(0) - 33;
      final tByte = remainder[2].codeUnitAt(0) - 33;
      final afterCsT = remainder.length > 3 ? remainder.substring(3) : '';

      // Radio range: c byte value == 90 (char '{'). Skip 3 bytes, no data.
      if (cByte == 90) {
        return _CsT(comment: afterCsT);
      }

      // GGA altitude takes priority when NMEA source bits 4–3 of T byte == 2.
      // This is mutually exclusive with course/speed in practice.
      final nmeasSource = (tByte >> 3) & 0x3;
      if (nmeasSource == 2) {
        // GGA altitude: 1.002^(cByte*91 + sByte) feet (APRS 1.0.1 ch.9 p.40).
        final altitude = pow(1.002, cByte * 91 + sByte).toDouble();
        return _CsT(altitude: altitude, comment: afterCsT);
      }

      // Course/speed: c byte value 0–89.
      if (cByte >= 0 && cByte <= 89) {
        final c = cByte * 4;
        int? course;
        double? speed;
        if (cByte != 0 || sByte != 0) {
          course = c == 360 ? 0 : c;
          speed = pow(1.08, sByte).toDouble() - 1;
        }
        return _CsT(course: course, speed: speed, comment: afterCsT);
      }
    }
    return _CsT(comment: remainder.length > 3 ? remainder.substring(3) : '');
  }

  /// Decode 4 base-91 characters to an integer value.
  int? _base91Decode4(String s) {
    if (s.length != 4) return null;
    int v = 0;
    for (int i = 0; i < 4; i++) {
      final c = s.codeUnitAt(i) - 33;
      if (c < 0 || c > 90) return null;
      v = v * 91 + c;
    }
    return v;
  }

  // ---------------------------------------------------------------------------
  // Object parsing  (DTI: ;)
  // ---------------------------------------------------------------------------

  // Object format: ;NNNNNNNNN*DDHHMMzDDMM.HHN/DDDMM.HHWsymcomment
  // or with killed: ;NNNNNNNNN_timestamp...
  // Name is exactly 9 characters (chars 1-9 of info field, after DTI).
  AprsPacket _parseObject({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    // Minimum: ; + 9 name + alive/killed + 7 timestamp + position (~18 chars)
    if (info.length < 18) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Object packet too short',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final objectName = info.substring(1, 10).trimRight();
    final aliveChar = info[10]; // '*' = alive, '_' = killed
    final isAlive = aliveChar == '*';

    // After alive/killed char: 7-char timestamp + position
    if (info.length < 18) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Object packet missing timestamp/position',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // Timestamp is chars 11-17 (7 chars), position starts at 18.
    final posStr = info.substring(18);
    final m = _uncompressedPosRe.firstMatch(posStr);
    if (m == null) {
      // Uncompressed positions (with or without ambiguity) always start with a
      // digit (DDMM.HH). If posStr[0] is a digit, the uncompressed regex was
      // the correct path — falling through to the compressed decoder would
      // emit a misleading error. Only attempt compressed when the leading
      // byte looks like a base-91 symbol-table char (`/`, `\`, A–Z, 0–9
      // overlay).  Digits at index 0 of a compressed posStr are extremely
      // rare (overlay codes are usually letters), so erring on the side of a
      // clearer uncompressed error message is the right tradeoff.
      if (posStr.isNotEmpty && _isUncompressedPos(posStr)) {
        return _unknown(
          rawLine,
          source,
          destination,
          path,
          'Object uncompressed position regex did not match',
          rawInfo: info,
          receivedAt: receivedAt,
          transportSource: transportSource,
        );
      }
      return _tryObjectCompressed(
        posStr: posStr,
        objectName: objectName,
        isAlive: isAlive,
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        info: info,
        transportSource: transportSource,
      );
    }

    final lat = _ddmm(m.group(1)!, isLat: true) * (m.group(2) == 'S' ? -1 : 1);
    final lon = _ddmm(m.group(4)!, isLat: false) * (m.group(5) == 'W' ? -1 : 1);
    final ambiguity = _ambiguityLevel(m.group(1)!);

    return ObjectPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      objectName: objectName,
      lat: lat,
      lon: lon,
      symbolTable: m.group(3)!,
      symbolCode: m.group(6)!,
      comment: m.group(7)!,
      isAlive: isAlive,
      device: DeviceResolver.resolve(tocall: destination),
      positionAmbiguity: ambiguity,
    );
  }

  AprsPacket _tryObjectCompressed({
    required String posStr,
    required String objectName,
    required bool isAlive,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required String info,
    required PacketSource transportSource,
  }) {
    if (posStr.length < 10) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Object compressed position too short',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }
    final symbolTable = posStr[0];
    final latChars = posStr.substring(1, 5);
    final lonChars = posStr.substring(5, 9);
    final symbolCode = posStr[9];
    final remainder = posStr.length > 10 ? posStr.substring(10) : '';

    final latVal = _base91Decode4(latChars);
    final lonVal = _base91Decode4(lonChars);
    if (latVal == null || lonVal == null) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Object compressed position decode failed',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // Parse csT bytes so they are not included in the comment.
    final cst = _parseCsT(remainder);

    return ObjectPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      objectName: objectName,
      lat: 90.0 - latVal / 380926.0,
      lon: -180.0 + lonVal / 190463.0,
      symbolTable: symbolTable,
      symbolCode: symbolCode,
      comment: cst.comment,
      isAlive: isAlive,
      device: DeviceResolver.resolve(tocall: destination),
    );
  }

  // ---------------------------------------------------------------------------
  // Item parsing  (DTI: ))
  // ---------------------------------------------------------------------------

  // Item format: )NAME!position  or  )NAME_position (killed)
  // Name is 3-9 chars, terminated by '!' (alive) or '_' (killed).
  AprsPacket _parseItem({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    if (info.length < 5) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Item packet too short',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // Find the alive/killed delimiter ('!' or '_') after the DTI.
    final nameField = info.substring(1);
    int delimIdx = -1;
    bool isAlive = true;
    for (int i = 3; i < nameField.length && i <= 9; i++) {
      if (nameField[i] == '!' || nameField[i] == '_') {
        delimIdx = i;
        isAlive = nameField[i] == '!';
        break;
      }
    }
    if (delimIdx < 0) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Item name delimiter not found',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final itemName = nameField.substring(0, delimIdx).trimRight();
    final posStr = nameField.substring(delimIdx + 1);

    final m = _uncompressedPosRe.firstMatch(posStr);
    if (m == null) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Item position parse failed',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final lat = _ddmm(m.group(1)!, isLat: true) * (m.group(2) == 'S' ? -1 : 1);
    final lon = _ddmm(m.group(4)!, isLat: false) * (m.group(5) == 'W' ? -1 : 1);
    final ambiguity = _ambiguityLevel(m.group(1)!);

    return ItemPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      itemName: itemName,
      lat: lat,
      lon: lon,
      symbolTable: m.group(3)!,
      symbolCode: m.group(6)!,
      comment: m.group(7)!,
      isAlive: isAlive,
      device: DeviceResolver.resolve(tocall: destination),
      positionAmbiguity: ambiguity,
    );
  }

  // ---------------------------------------------------------------------------
  // Message parsing  (DTI: :)
  // ---------------------------------------------------------------------------

  // Message format: :ADDRESSEE :message text{id}
  // Addressee is exactly 9 chars (space-padded), followed by ':', then message.
  // Optional message ID is a trailing '{NNN', or '{MM}AA' from stations using
  // the reply-ack extension: MM is this message's ID, and AA (may be empty)
  // acknowledges a message of ours.
  static final _messageIdSuffix = RegExp(
    r'\{([A-Za-z0-9]{1,5})(?:\}([A-Za-z0-9]{0,5}))?\s*$',
  );

  /// The ID in an 'ackMM' / 'rejMM' body, without any reply-ack '}AA' part.
  static String? _ackedId(String body) {
    final id = body.substring(3).split('}').first.trim();
    return id.isEmpty ? null : id;
  }

  AprsPacket _parseMessage({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    // info[0] is ':', addressee is info[1..9], info[10] must be ':'.
    if (info.length < 11 || info[10] != ':') {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Message format invalid (need :XXXXXXXXX:)',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    final addressee = info.substring(1, 10).trim();
    var messageText = info.substring(11);

    // Telemetry definitions (PARM/UNIT/EQNS/BITS) ride on the `:` message DTI
    // but are metadata, not user messages. Branch to a distinct subtype before
    // any ACK/REJ or message-ID handling so they never reach the conversation
    // pipeline. Detection is on the body prefix; the keyword includes the dot.
    final defKind = _telemetryDefinitionKind(messageText);
    if (defKind != null) {
      return _parseTelemetryDefinition(
        kind: defKind,
        body: messageText,
        addressee: addressee,
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // A '{' that doesn't introduce a valid ID is part of the text.
    String? messageId;
    String? replyAck;
    final idMatch = _messageIdSuffix.firstMatch(messageText);
    if (idMatch != null) {
      messageId = idMatch.group(1);
      final ack = idMatch.group(2);
      replyAck = ack == null || ack.isEmpty ? null : ack;
      messageText = messageText.substring(0, idMatch.start);
    }

    // Detect ACK/REJ: per APRS spec §14, these are always lowercase 'ack'/'rej'.
    // Case-sensitive match only — 'ACK' or 'REJ' in user text must not be
    // misidentified as protocol control packets.
    if (messageId == null && messageText.startsWith('ack')) {
      return MessagePacket(
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        transportSource: transportSource,
        addressee: addressee,
        message: messageText,
        messageId: _ackedId(messageText),
        isAck: true,
      );
    }
    if (messageId == null && messageText.startsWith('rej')) {
      return MessagePacket(
        rawLine: rawLine,
        source: source,
        destination: destination,
        path: path,
        receivedAt: receivedAt,
        transportSource: transportSource,
        addressee: addressee,
        message: messageText,
        messageId: _ackedId(messageText),
        isRej: true,
      );
    }

    return MessagePacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      addressee: addressee,
      message: messageText,
      messageId: messageId,
      replyAck: replyAck,
    );
  }

  // ---------------------------------------------------------------------------
  // Telemetry definitions  (PARM. / UNIT. / EQNS. / BITS. on the `:` DTI)
  // ---------------------------------------------------------------------------

  /// Returns the definition kind if [body] begins with a telemetry-definition
  /// keyword (`PARM.`, `UNIT.`, `EQNS.`, `BITS.`), or null otherwise.
  static TelemetryDefinitionKind? _telemetryDefinitionKind(String body) {
    if (body.startsWith('PARM.')) return TelemetryDefinitionKind.parm;
    if (body.startsWith('UNIT.')) return TelemetryDefinitionKind.unit;
    if (body.startsWith('EQNS.')) return TelemetryDefinitionKind.eqns;
    if (body.startsWith('BITS.')) return TelemetryDefinitionKind.bits;
    return null;
  }

  AprsPacket _parseTelemetryDefinition({
    required TelemetryDefinitionKind kind,
    required String body,
    required String addressee,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    // Drop the 5-char keyword (e.g. "PARM."). A trailing `{NNN` message id is
    // rare on definitions but legal; strip it so it never pollutes the payload.
    var payload = body.substring(5);
    final idIdx = payload.lastIndexOf('{');
    if (idIdx >= 0) payload = payload.substring(0, idIdx);

    var labels = const <String>[];
    var coefficients = const <double?>[];
    var bitSense = const <bool>[];
    String? projectTitle;

    switch (kind) {
      case TelemetryDefinitionKind.parm:
      case TelemetryDefinitionKind.unit:
        // Up to 13 comma-separated labels (5 analog + 8 binary). Blanks kept.
        labels = [for (final t in payload.split(',').take(13)) t.trim()];
      case TelemetryDefinitionKind.eqns:
        // Flat list of coefficients (conventionally 5×3). Tolerate truncation
        // and unparseable fields (null); the service applies per-channel
        // defaults and chunks into triples.
        coefficients = [
          for (final t in payload.split(',')) double.tryParse(t.trim()),
        ];
      case TelemetryDefinitionKind.bits:
        // `mask,Project Title` — the sense mask is the run of bit chars before
        // the first comma; everything after it is the title (may contain
        // commas, so split only once).
        final comma = payload.indexOf(',');
        final mask = comma >= 0 ? payload.substring(0, comma) : payload;
        bitSense = [for (final c in mask.split('')) c == '1'];
        if (comma >= 0) {
          final title = payload.substring(comma + 1).trim();
          if (title.isNotEmpty) projectTitle = title;
        }
    }

    return TelemetryDefinitionPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      addressee: addressee,
      kind: kind,
      labels: labels,
      coefficients: coefficients,
      bitSense: bitSense,
      projectTitle: projectTitle,
    );
  }

  // ---------------------------------------------------------------------------
  // Weather parsing  (DTI: _)
  // ---------------------------------------------------------------------------

  // Standalone weather report: _MMDDHHMMcCCCsSSSgGGGtTTTrRRRpPPPPhhBBBBB
  // Field codes: c=wind dir, s=sustained wind, g=gust, t=temp, r=rain/hr,
  //              p=rain/24h, h=humidity, b=baro pressure
  static final _weatherFieldRe = RegExp(
    r'c(\d{3})|s(\d{3})|g(\d{3})|t(-?\d{3})|r(\d{3})|p(\d{3})|P(\d{3})|h(\d{2})|b(\d{5})',
  );

  // Wind in a positioned weather report uses the course/speed slot:
  // `ddd/sss` = wind direction (degrees) / wind speed (mph).
  static final _windRe = RegExp(r'^(\d{3})/(\d{3})');

  // Detects the 8-digit MDHM timestamp that follows the `_` DTI in a
  // positionless weather report (when present).
  static final _eightDigitsRe = RegExp(r'^\d{8}$');

  AprsPacket _parseWeather({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    // Skip the DTI and, when present, the 8-char timestamp (MMDDhhmm). Some
    // implementations omit it, so only strip a leading run that actually looks
    // like an 8-digit timestamp — otherwise the first wx chars get dropped.
    final hasTimestamp =
        info.length > 9 && _eightDigitsRe.hasMatch(info.substring(1, 9));
    final weatherData = hasTimestamp ? info.substring(9) : info.substring(1);
    final f = _scanWeatherFields(weatherData);

    return WeatherPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      temperature: f.temperature,
      humidity: f.humidity,
      pressure: f.pressure,
      windSpeed: f.windSpeed,
      windDirection: f.windDir,
      windGust: f.windGust,
      rainfall1h: f.rainfall1h,
      rainfall24h: f.rainfall24h,
      rainSinceMidnight: f.rainSinceMidnight,
    );
  }

  /// Build a [WeatherPacket] from a positioned weather report (a `_`-symbol
  /// position). [comment] is the text after the symbol code: an optional
  /// leading `ddd/sss` wind direction/speed, then the wx fields.
  AprsPacket _buildPositionedWeather({
    required String comment,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
    required double lat,
    required double lon,
    required String symbolTable,
    required String symbolCode,
    required DateTime? timestamp,
  }) {
    int? windDir;
    double? windSpeed;
    var data = comment;
    final wm = _windRe.firstMatch(comment);
    if (wm != null) {
      windDir = int.tryParse(wm.group(1)!);
      windSpeed = double.tryParse(wm.group(2)!); // mph (APRS weather wind)
      data = comment.substring(wm.end);
    }
    final f = _scanWeatherFields(data);

    return WeatherPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      lat: lat,
      lon: lon,
      symbolTable: symbolTable,
      symbolCode: symbolCode,
      temperature: f.temperature,
      humidity: f.humidity,
      pressure: f.pressure,
      windSpeed: windSpeed ?? f.windSpeed,
      windDirection: windDir ?? f.windDir,
      windGust: f.windGust,
      rainfall1h: f.rainfall1h,
      rainfall24h: f.rainfall24h,
      rainSinceMidnight: f.rainSinceMidnight,
      timestamp: timestamp,
    );
  }

  /// Scan a weather-data string for the standard letter-prefixed wx fields
  /// (`c/s/g/t/r/p/P/h/b`). Shared by standalone (`_`) and positioned weather.
  _WxFields _scanWeatherFields(String data) {
    final f = _WxFields();
    for (final m in _weatherFieldRe.allMatches(data)) {
      if (m.group(1) != null) {
        f.windDir = int.tryParse(m.group(1)!);
      } else if (m.group(2) != null) {
        f.windSpeed = double.tryParse(m.group(2)!);
      } else if (m.group(3) != null) {
        f.windGust = double.tryParse(m.group(3)!);
      } else if (m.group(4) != null) {
        f.temperature = double.tryParse(m.group(4)!);
      } else if (m.group(5) != null) {
        f.rainfall1h = double.tryParse(m.group(5)!);
      } else if (m.group(6) != null) {
        f.rainfall24h = double.tryParse(m.group(6)!);
      } else if (m.group(7) != null) {
        // 'P' field: rainfall since midnight, in hundredths of an inch.
        f.rainSinceMidnight = double.tryParse(m.group(7)!);
      } else if (m.group(8) != null) {
        // APRS 1.0.1 §12: humidity is hNN with h00 meaning 100%.
        final h = int.tryParse(m.group(8)!);
        if (h != null) f.humidity = h == 0 ? 100 : h;
      } else if (m.group(9) != null) {
        final raw = int.tryParse(m.group(9)!);
        if (raw != null) f.pressure = raw / 10.0; // tenths of mb → mb
      }
    }
    return f;
  }

  // ---------------------------------------------------------------------------
  // Query  (DTI: ?)  and  Station capabilities  (DTI: <)
  // ---------------------------------------------------------------------------

  AprsPacket _parseQuery({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    // Strip the leading '?' and any trailing '?' (e.g. '?APRS?' → 'APRS').
    var q = info.substring(1);
    if (q.endsWith('?')) q = q.substring(0, q.length - 1);
    return QueryPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      query: q,
    );
  }

  AprsPacket _parseCapabilities({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    return CapabilitiesPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      capabilities: info.substring(1), // drop the '<' DTI
    );
  }

  // ---------------------------------------------------------------------------
  // Status parsing  (DTI: >)
  // ---------------------------------------------------------------------------

  // Status format: >status text  or  >DHMzstatus text  (optional timestamp)
  AprsPacket _parseStatus({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    var statusText = info.substring(1); // drop DTI
    DateTime? packetTimestamp;

    // Optional 7-char DHM timestamp at the beginning.
    if (statusText.length >= 7) {
      final possibleTs = statusText.substring(0, 7);
      final tsResult = _parseTimestamp(possibleTs, receivedAt);
      if (tsResult != null) {
        packetTimestamp = tsResult;
        statusText = statusText.substring(7);
      }
    }

    return StatusPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      status: statusText,
      timestamp: packetTimestamp,
    );
  }

  // ---------------------------------------------------------------------------
  // Mic-E parsing  (DTI: ` or ')
  // ---------------------------------------------------------------------------

  // Mic-E is one of the most complex APRS formats. The latitude, N/S, E/W
  // longitude offset, and message bits are encoded in the 6-char AX.25
  // destination field. The info field encodes longitude, speed, course, and
  // symbol. Reference: APRS spec chapter 10, aprslib mic_e.py.
  //
  // Destination encoding per char:
  //   char 0-5 of destination (uppercase, digits, space)
  //   Each char encodes one nibble of lat and one message/flag bit.
  //
  // The destination callsign for Mic-E is NOT the usual APRS destination —
  // it carries encoded data. We receive it already decoded from the APRS-IS
  // header parser as [destination].

  static const _micEMessages = [
    'Emergency', // 0b000
    'Priority', // 0b001
    'Special', // 0b010
    'Committed', // 0b011
    'Returning', // 0b100
    'In Service', // 0b101
    'En Route', // 0b110
    'Off Duty', // 0b111
  ];

  // APRS 1.0.1 ch.10 Custom message table maps the message bits in reverse
  // order vs. the Standard table: 0b111 = Custom-0 (most selected), 0b001 =
  // Custom-6 (least selected). 0b000 remains Emergency in both tables.
  // Oracles: aprslib `MTYPE_TABLE_CUSTOM`, Dire Wolf `cust_text[]`.
  static const _micECustomMessages = [
    'Emergency', // 0b000 — Emergency regardless of table
    'Custom-6', // 0b001
    'Custom-5', // 0b010
    'Custom-4', // 0b011
    'Custom-3', // 0b100
    'Custom-2', // 0b101
    'Custom-1', // 0b110
    'Custom-0', // 0b111
  ];

  AprsPacket _parseMicE({
    required String info,
    required String rawLine,
    required String source,
    required String destination,
    required List<String> path,
    required DateTime receivedAt,
    required PacketSource transportSource,
  }) {
    // Destination must be at least 6 chars.
    if (destination.length < 6 || info.length < 9) {
      return _unknown(
        rawLine,
        source,
        destination,
        path,
        'Mic-E packet too short',
        rawInfo: info,
        receivedAt: receivedAt,
        transportSource: transportSource,
      );
    }

    // Decode latitude and message bits from destination chars 0-5.
    // Each char encodes one BCD digit of latitude (0-9) and flags.
    // Three character sets encode a digit with message bit set:
    //   'A'-'J' (0x41-0x4A): custom message bit, digits 0-9
    //   'P'-'Y' (0x50-0x59): standard message bit, digits 0-9
    // '0'-'9': standard digit, message bit clear.
    // 'K', 'L', 'Z': ambiguous position placeholder, digit=0, message bit clear.
    // N/S: char 3, letter (msgBit set) = North, digit = South.
    // Lon offset: char 4, letter (msgBit set) = +100 lon degrees.
    // E/W: char 5, letter (msgBit set) = West, digit = East.
    final dest = destination;
    final latDigits = List<int>.filled(6, 0);
    int stdBits = 0;
    int custBits = 0;
    bool isNorth = false;
    bool addLonOffset = false;
    bool isWest = false;

    // Decode per APRS 1.2 spec, chapter 10 (Mic-E), destination-field table:
    //   '0'-'9' (0x30-0x39): digit 0-9, no message bit
    //   'A'-'J' (0x41-0x4A): digit 0-9, Custom message bit (positions 0-2)
    //   'K'     (0x4B):      space (ambiguous), Custom message bit (positions 0-2)
    //   'L'     (0x4C):      space (ambiguous), no message bit
    //   'P'-'Y' (0x50-0x59): digit 0-9, Standard message bit
    //   'Z'     (0x5A):      space (ambiguous), Standard message bit
    // At positions 3-5, the A-K range is "not used" per spec. The letter-flag
    // (P-Z, i.e. 0x50-0x5A) encodes North / +100 lon / West. Everything else
    // encodes South / no offset / East.
    for (int i = 0; i < 6; i++) {
      final c = dest[i].codeUnitAt(0);
      int digit;

      if (c >= 0x30 && c <= 0x39) {
        digit = c - 0x30;
      } else if (c >= 0x41 && c <= 0x4A) {
        digit = c - 0x41;
      } else if (c >= 0x50 && c <= 0x59) {
        digit = c - 0x50;
      } else {
        // 'K', 'L', 'Z', space, or unexpected → ambiguous digit (space/0)
        digit = 0;
      }
      latDigits[i] = digit;

      // Accumulate message bits at positions 0-2.
      // 'A'-'K' → Custom; 'P'-'Z' → Standard.
      if (i < 3) {
        if (c >= 0x41 && c <= 0x4B) {
          custBits |= (1 << (2 - i));
        } else if (c >= 0x50 && c <= 0x5A) {
          stdBits |= (1 << (2 - i));
        }
      }

      // Positional flags at 3/4/5, driven by ASCII class (P-Z = letter flag).
      final isLetterFlag = c >= 0x50 && c <= 0x5A;
      if (i == 3) isNorth = isLetterFlag;
      if (i == 4) addLonOffset = isLetterFlag;
      if (i == 5) isWest = isLetterFlag;
    }

    // Latitude: DD MM.HH (BCD from 6 digits)
    final latDeg = latDigits[0] * 10 + latDigits[1];
    final latMin = latDigits[2] * 10 + latDigits[3];
    final latHundredths = latDigits[4] * 10 + latDigits[5];
    final latAbs = latDeg + (latMin + latHundredths / 100.0) / 60.0;
    final lat = isNorth ? latAbs : -latAbs;

    // Info field: DTI(1) + lon(3 bytes) + speed/course(2 bytes) + symCode(1) +
    //             symTable(1) + remainder
    // Bytes are raw ASCII with offsets per spec.
    //
    // Longitude: info[1] - 28 (then +100 if addLonOffset), degrees offset math.
    // Speed: info[4] (hundreds+tens) and info[5] (units) with offsets.
    // Course: info[5] (remainder from speed) and info[6] with offsets.

    final b1 = info.codeUnitAt(1) - 28;
    final b2 = info.codeUnitAt(2) - 28;
    final b3 = info.codeUnitAt(3) - 28;
    final b4 = info.codeUnitAt(4) - 28;
    final b5 = info.codeUnitAt(5) - 28;
    final b6 = info.codeUnitAt(6) - 28;

    // Longitude degrees
    int lonDeg = b1 + (addLonOffset ? 100 : 0);
    // Correct per spec ambiguities
    if (lonDeg >= 180 && lonDeg <= 189) lonDeg -= 80;
    if (lonDeg >= 190 && lonDeg <= 199) lonDeg -= 190;

    // Longitude minutes
    int lonMin = b2;
    if (lonMin >= 60) lonMin -= 60;

    // Longitude hundredths of minutes
    final lonHundredths = b3;

    final lonAbs = lonDeg + (lonMin + lonHundredths / 100.0) / 60.0;
    final lon = isWest ? -lonAbs : lonAbs;

    // Speed: sp = b4 * 10 + b5 / 10
    final speedHundreds = b4 * 10;
    final speedUnits = b5 ~/ 10;
    int speedKnots = speedHundreds + speedUnits;
    if (speedKnots >= 800) speedKnots -= 800;

    // Course: dc = (b5 % 10) * 100 + b6
    int course = (b5 % 10) * 100 + b6;
    if (course >= 400) course -= 400;

    // Symbol
    final symbolCode = info.length > 7 ? info[7] : '>';
    final symbolTable = info.length > 8 ? info[8] : '/';

    // Comment (everything after the 9 fixed bytes).
    var comment = info.length > 9 ? info.substring(9) : '';

    // Strip telemetry prefix / device-type prefix from the Mic-E comment.
    //
    // APRS 1.0.1 ch.10 p.54 defines two telemetry flag bytes:
    //   0x60 (`) = 2-channel telemetry: 1 flag byte + 4 hex chars (two 8-bit
    //              channels encoded as 4 hex digits) = 5 bytes total to strip.
    //   0x27 (') = 5-channel telemetry: 1 flag byte + 10 hex chars (five 8-bit
    //              channels encoded as 10 hex digits) = 11 bytes total to strip.
    //
    // Crucially, the hex digits that follow MUST be [0-9a-fA-F]. When they are
    // not (e.g. the FT3DR uses backtick as a 1-byte device-type prefix followed
    // by plain user text), only the flag byte itself is stripped.
    //
    // This matches the behaviour of aprslib (regex '^(`[0-9a-f]{4}|\'[0-9a-f]{10})')
    // and Dire Wolf's deviceid_decode_mice(), which all other popular APRS
    // clients follow — they never cut characters from a user comment.
    if (comment.isNotEmpty &&
        (comment.codeUnitAt(0) == 0x60 || comment.codeUnitAt(0) == 0x27)) {
      final isBacktick = comment.codeUnitAt(0) == 0x60;
      final hexCount = isBacktick ? 4 : 10;
      if (comment.length > hexCount &&
          comment
              .substring(1, hexCount + 1)
              .split('')
              .every(
                (c) =>
                    (c.codeUnitAt(0) >= 0x30 && c.codeUnitAt(0) <= 0x39) ||
                    (c.codeUnitAt(0) >= 0x41 && c.codeUnitAt(0) <= 0x46) ||
                    (c.codeUnitAt(0) >= 0x61 && c.codeUnitAt(0) <= 0x66),
              )) {
        // Valid telemetry block — strip flag + hex digits.
        comment = comment.substring(hexCount + 1);
      } else {
        // Not valid hex telemetry — backtick/apostrophe is a device-type prefix.
        // Strip only 1 byte.
        comment = comment.substring(1);
      }
    }
    // Trim leading whitespace after prefix removal.
    comment = comment.trimLeft();

    // Kenwood "legacy" manufacturer prefix per aprs.org/aprs12/mic-e-types.txt:
    //   `>` = TH-D7 family (D7A / D72A / D74 — distinguished by trailing byte)
    //   `]` = TM-D700 family (D700 / D710 — distinguished by trailing byte)
    // Strip the leading byte and remember it; the trailing byte is consumed
    // after altitude/Yaesu blocks and before suffix-driven device detection.
    String? micEPrefix;
    if (comment.isNotEmpty &&
        (comment.codeUnitAt(0) == 0x3E || comment.codeUnitAt(0) == 0x5D)) {
      micEPrefix = comment[0];
      comment = comment.substring(1);
    }

    // Base-91 altitude in Mic-E comment (APRS 1.0.1 ch.10 p.55):
    // Three base-91 chars [!-{] followed by '}' encode altitude.
    // altitude_feet = (c1-33)*91² + (c2-33)*91 + (c3-33) - 10000
    // Checked before Yaesu block stripping because both start with 0x22.
    double? micEAltitude;
    if (comment.length >= 4) {
      final c1 = comment.codeUnitAt(0);
      final c2 = comment.codeUnitAt(1);
      final c3 = comment.codeUnitAt(2);
      final c4 = comment.codeUnitAt(3);
      if (c1 >= 0x21 &&
          c1 <= 0x7B &&
          c2 >= 0x21 &&
          c2 <= 0x7B &&
          c3 >= 0x21 &&
          c3 <= 0x7B &&
          c4 == 0x7D) {
        // 0x7D = '}'
        micEAltitude =
            ((c1 - 33) * 91 * 91 + (c2 - 33) * 91 + (c3 - 33) - 10000)
                .toDouble();
        comment = comment.substring(4);
      }
    }

    // Yaesu proprietary block: starts with 0x22 (") and is terminated by
    // the first '}' character.  Only reached if the altitude check above did
    // not consume a 4-char block ending in '}'.
    if (comment.isNotEmpty && comment.codeUnitAt(0) == 0x22) {
      final closeIdx = comment.indexOf('}');
      if (closeIdx >= 0) {
        comment = comment.substring(closeIdx + 1);
      } else if (comment.length >= 3) {
        comment = comment.substring(3);
      } else {
        comment = '';
      }
    }

    // Trim both ends before suffix detection so that a trailing space in the
    // info field (common on Yaesu radios) doesn't prevent `_\d$` from matching.
    comment = comment.trim();

    // Resolve device from (Kenwood prefix, comment) tuple before stripping
    // any trailing model byte.
    final device = DeviceResolver.resolve(
      micEPrefix: micEPrefix,
      micECommentSuffix: comment,
    );

    // Strip device-indicator trailing byte from the comment.
    if (micEPrefix != null) {
      // Legacy Kenwood: at most a single trailing byte (`=` for D710/D72A,
      // `^` for D74, `&` for TH-D75, `v` reserved). If it's not one of those,
      // it's user text and must be left intact.
      if (comment.endsWith('=') ||
          comment.endsWith('^') ||
          comment.endsWith('&') ||
          comment.endsWith('v')) {
        comment = comment.substring(0, comment.length - 1);
      }
    } else if (comment.endsWith('^') || comment.endsWith('~')) {
      // Modern Yaesu suffix — single byte.
      comment = comment.substring(0, comment.length - 1);
    } else if (_micEFt3dRe.hasMatch(comment)) {
      // Yaesu FT3D series — strip trailing `_\d`.
      comment = comment.substring(0, comment.length - 2);
    }
    // Note: no generic `>IDENT` suffix branch. Per aprs.org/aprs12/mic-e-types.txt
    // and aprs-deviceid/tocalls.yaml, `>` is a device-identifier *prefix* (used
    // by Kenwood TH-D7x series), never a suffix. Stripping on trailing `>IDENT`
    // would delete legitimate in-comment callsign mentions with no spec basis.
    // Mic-E message from the 3 message bits.
    // Bits 2-0: A B C where A is most significant.
    // stdBits accumulate P-Y chars, custBits accumulate A-J chars.
    final String micEMsg;
    if (stdBits == 0 && custBits == 0) {
      micEMsg = 'Emergency';
    } else if (stdBits > 0 && custBits > 0) {
      micEMsg = 'Unknown';
    } else if (stdBits > 0) {
      micEMsg = _micEMessages[stdBits];
    } else {
      micEMsg = _micECustomMessages[custBits];
    }

    return MicEPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      lat: lat,
      lon: lon,
      altitude: micEAltitude,
      course: course == 0 ? null : course,
      speed: speedKnots.toDouble(),
      symbolTable: symbolTable,
      symbolCode: symbolCode,
      comment: comment.trim(),
      micEMessage: micEMsg,
      device: device,
    );
  }

  // Regex for FT3D series suffix (trailing _\d) in Mic-E comment stripping.
  static final _micEFt3dRe = RegExp(r'_\d$');

  // ---------------------------------------------------------------------------
  // Timestamp helpers
  // ---------------------------------------------------------------------------

  /// Parse a 7-char APRS timestamp string.
  ///
  /// Supported formats:
  ///   DDHHMMz — day/hour/minute UTC
  ///   DDHMM/  — day/hour/minute local (local variant, per Dire Wolf)
  ///   HHMMSSh — hour/minute/second (local, treated as UTC)
  ///
  /// Returns null if the string does not match any known format.
  DateTime? _parseTimestamp(String ts, DateTime reference) {
    if (ts.length != 7) return null;
    final suffix = ts[6];

    if (suffix == 'z' || suffix == '/') {
      // DDHHMMz (UTC) or DDHMM/ (local variant, Dire Wolf)
      final m = _dhmRe.firstMatch(ts);
      if (m != null) {
        final day = int.tryParse(m.group(1)!);
        final hour = int.tryParse(m.group(2)!);
        final minute = int.tryParse(m.group(3)!);
        if (day != null && hour != null && minute != null) {
          // Construct a DateTime using reference year/month; handle day rollover.
          return DateTime.utc(
            reference.year,
            reference.month,
            day,
            hour,
            minute,
          );
        }
      }
    }

    if (suffix == 'h') {
      // HHMMSSh — hour/minute/second (local time, treated as UTC for simplicity)
      final m = _hmsRe.firstMatch(ts);
      if (m != null) {
        final hour = int.tryParse(m.group(1)!);
        final minute = int.tryParse(m.group(2)!);
        final second = int.tryParse(m.group(3)!);
        if (hour != null && minute != null && second != null) {
          return DateTime.utc(
            reference.year,
            reference.month,
            reference.day,
            hour,
            minute,
            second,
          );
        }
      }
    }

    return null;
  }

  // ---------------------------------------------------------------------------
  // Coordinate helpers
  // ---------------------------------------------------------------------------

  /// Convert DDMM.HH string to decimal degrees.
  ///
  /// Spaces in the mantissa (APRS 1.0.1 §6 position ambiguity) are replaced
  /// with `'5'` before parsing so the decoded position sits near the centre
  /// of the ambiguity box — same convention as aprslib and Dire Wolf.
  double _ddmm(String s, {required bool isLat}) {
    final s2 = s.replaceAll(' ', '5');
    final d = isLat ? 2 : 3;
    return double.parse(s2.substring(0, d)) +
        double.parse(s2.substring(d)) / 60.0;
  }

  /// Count APRS 1.0.1 §6 position-ambiguity spaces in the lat mantissa.
  ///
  /// Returns 0–4. The spec guarantees lat and lon carry the same level of
  /// ambiguity so deriving from lat alone is sufficient.
  static int _ambiguityLevel(String latMantissa) {
    int n = 0;
    for (int i = 0; i < latMantissa.length; i++) {
      if (latMantissa.codeUnitAt(i) == 0x20) n++;
    }
    return n > 4 ? 4 : n;
  }

  // ---------------------------------------------------------------------------
  // Unknown packet factory
  // ---------------------------------------------------------------------------

  UnknownPacket _unknown(
    String rawLine,
    String source,
    String destination,
    List<String> path,
    String reason, {
    required DateTime receivedAt,
    String rawInfo = '',
    PacketSource transportSource = PacketSource.aprsIs,
  }) {
    return UnknownPacket(
      rawLine: rawLine,
      source: source,
      destination: destination,
      path: path,
      receivedAt: receivedAt,
      transportSource: transportSource,
      reason: reason,
      rawInfo: rawInfo,
    );
  }
}
