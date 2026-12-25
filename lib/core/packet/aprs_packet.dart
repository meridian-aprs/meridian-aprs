/// Identifies which transport delivered this packet.
///
/// [tnc] is kept as a legacy deserialization alias; new code should use
/// [bleTnc] or [serialTnc]. Both [tnc] and [bleTnc] represent KISS/BLE
/// packets — they are treated equivalently in the UI.
enum PacketSource { aprsIs, tnc, bleTnc, serialTnc, classicBtTnc }

/// Typed APRS packet model hierarchy.
///
/// Every decoded packet is one of the concrete subtypes below. Use pattern
/// matching (switch / is) to dispatch on packet type in UI or service code.
///
/// The sealed base [AprsPacket] carries the fields present in every packet:
/// the original raw APRS-IS line, the source callsign, the destination, the
/// digipeater path, and a UTC receive timestamp.
sealed class AprsPacket {
  /// Original APRS-IS line as received.
  final String rawLine;

  /// Source callsign, e.g. "W1AW-9".
  final String source;

  /// Destination field, e.g. "APRS" or a Mic-E encoded string.
  final String destination;

  /// Digipeater path, e.g. ["WIDE1-1", "WIDE2-1"].
  final List<String> path;

  /// UTC timestamp at which this packet was received / parsed.
  final DateTime receivedAt;

  /// Which transport delivered this packet.
  final PacketSource transportSource;

  /// True when this packet was transmitted by *us* and recorded back into
  /// the log via [StationService.recordOutgoing]. Set after construction
  /// because the parser is unaware of TX direction.
  bool isOutgoing;

  /// When this packet arrived wrapped in third-party traffic (DTI `}`), the
  /// callsign of the gateway/station that re-injected it. Null for packets
  /// received directly. Set after construction by the parser (like
  /// [isOutgoing]); because the parser keeps [rawLine] as the full outer line,
  /// this reconstructs deterministically on re-parse and is never persisted.
  String? thirdPartyVia;

  AprsPacket({
    required this.rawLine,
    required this.source,
    required this.destination,
    required this.path,
    required this.receivedAt,
    this.transportSource = PacketSource.aprsIs,
    this.isOutgoing = false,
  });
}

// ---------------------------------------------------------------------------
// Position
// ---------------------------------------------------------------------------

/// An APRS position report (DTI: ! = / @).
///
/// [hasMessaging] is true when the DTI was `=` or `@` (indicates the station
/// supports APRS messaging).
class PositionPacket extends AprsPacket {
  final double lat;
  final double lon;
  final String symbolTable;
  final String symbolCode;
  final String comment;
  final double? altitude;
  final int? course;
  final double? speed;
  final bool hasMessaging;

  /// Timestamp encoded inside the APRS info field (not the receive time).
  final DateTime? timestamp;

  /// Human-readable device or software name resolved from the tocall field,
  /// or null if unknown.
  final String? device;

  /// APRS 1.0.1 §6 position ambiguity level (0–4). 0 = full precision; higher
  /// values indicate the operator rounded to a coarser grid by replacing
  /// trailing mantissa digits with spaces. The decoded [lat]/[lon] sit at the
  /// centre of the ambiguity box.
  final int positionAmbiguity;

  PositionPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.lat,
    required this.lon,
    required this.symbolTable,
    required this.symbolCode,
    required this.comment,
    this.altitude,
    this.course,
    this.speed,
    required this.hasMessaging,
    this.timestamp,
    this.device,
    this.positionAmbiguity = 0,
  });
}

// ---------------------------------------------------------------------------
// Weather
// ---------------------------------------------------------------------------

/// An APRS weather report (DTI: _) or weather embedded in a position packet.
class WeatherPacket extends AprsPacket {
  final double? lat;
  final double? lon;
  final String symbolTable;
  final String symbolCode;

  /// Temperature in degrees Fahrenheit (as transmitted; convert for display).
  final double? temperature;

  /// Relative humidity 0-100 %.
  final int? humidity;

  /// Barometric pressure in millibars / hPa.
  final double? pressure;

  /// Sustained wind speed in mph.
  final double? windSpeed;

  /// Wind direction in degrees true (0-360).
  final int? windDirection;

  /// Wind gust in mph.
  final double? windGust;

  /// Rainfall in the last hour, in hundredths of an inch.
  final double? rainfall1h;

  /// Rainfall in the last 24 hours, in hundredths of an inch.
  final double? rainfall24h;

  /// Rainfall since midnight, in hundredths of an inch (APRS field `P`).
  final double? rainSinceMidnight;

  /// Timestamp encoded in the info field (positioned weather reports with a
  /// `/` or `@` DTI carry one); null for positionless reports.
  final DateTime? timestamp;

  WeatherPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    this.lat,
    this.lon,
    this.symbolTable = '_',
    this.symbolCode = '_',
    this.temperature,
    this.humidity,
    this.pressure,
    this.windSpeed,
    this.windDirection,
    this.windGust,
    this.rainfall1h,
    this.rainfall24h,
    this.rainSinceMidnight,
    this.timestamp,
  });
}

// ---------------------------------------------------------------------------
// Message
// ---------------------------------------------------------------------------

/// An APRS message packet (DTI: :).
class MessagePacket extends AprsPacket {
  /// The callsign this message is addressed to (padded to 9 chars in wire
  /// format; stored here already trimmed).
  final String addressee;

  /// The message text.
  final String message;

  /// Optional message ID (the `{NNN}` suffix), null if absent.
  final String? messageId;

  /// ID of a message of ours that this message also acknowledges (the `AA` in
  /// a `{MM}AA` suffix), null if absent.
  final String? replyAck;

  /// True when this packet is an ACK (message text starts with `ack`).
  ///
  /// When true, [messageId] contains the wire ID being acknowledged, and
  /// [message] is the full text (`ack` + ID) for informational purposes.
  final bool isAck;

  /// True when this packet is a REJ (message text starts with `rej`).
  ///
  /// When true, [messageId] contains the wire ID being rejected.
  final bool isRej;

  MessagePacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.addressee,
    required this.message,
    this.messageId,
    this.replyAck,
    this.isAck = false,
    this.isRej = false,
  });
}

// ---------------------------------------------------------------------------
// Object
// ---------------------------------------------------------------------------

/// An APRS object report (DTI: ;).
class ObjectPacket extends AprsPacket {
  /// Object name, exactly 9 chars in wire format; stored trimmed.
  final String objectName;
  final double lat;
  final double lon;
  final String symbolTable;
  final String symbolCode;
  final String comment;

  /// True when the object is "alive" (asterisk in wire format), false when
  /// it has been killed (underscore).
  final bool isAlive;

  /// Human-readable device or software name resolved from the tocall field,
  /// or null if unknown.
  final String? device;

  /// APRS 1.0.1 §6 position ambiguity level (0–4). 0 = full precision; higher
  /// values indicate the originating station rounded to a coarser grid by
  /// replacing trailing mantissa digits with spaces. The decoded [lat]/[lon]
  /// sit at the centre of the ambiguity box.
  final int positionAmbiguity;

  ObjectPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.objectName,
    required this.lat,
    required this.lon,
    required this.symbolTable,
    required this.symbolCode,
    required this.comment,
    required this.isAlive,
    this.device,
    this.positionAmbiguity = 0,
  });
}

// ---------------------------------------------------------------------------
// Item
// ---------------------------------------------------------------------------

/// An APRS item report (DTI: )).
class ItemPacket extends AprsPacket {
  /// Item name, 3-9 chars.
  final String itemName;
  final double lat;
  final double lon;
  final String symbolTable;
  final String symbolCode;
  final String comment;

  /// True when the item is alive (`!`), false when killed (`_`).
  final bool isAlive;

  /// Human-readable device or software name resolved from the tocall field,
  /// or null if unknown.
  final String? device;

  /// APRS 1.0.1 §6 position ambiguity level (0–4). 0 = full precision; higher
  /// values indicate the originating station rounded to a coarser grid by
  /// replacing trailing mantissa digits with spaces. The decoded [lat]/[lon]
  /// sit at the centre of the ambiguity box.
  final int positionAmbiguity;

  ItemPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.itemName,
    required this.lat,
    required this.lon,
    required this.symbolTable,
    required this.symbolCode,
    required this.comment,
    required this.isAlive,
    this.device,
    this.positionAmbiguity = 0,
  });
}

// ---------------------------------------------------------------------------
// Status
// ---------------------------------------------------------------------------

/// An APRS status report (DTI: >).
class StatusPacket extends AprsPacket {
  final String status;

  /// Optional DHM/HMS timestamp encoded in the status field.
  final DateTime? timestamp;

  StatusPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.status,
    this.timestamp,
  });
}

// ---------------------------------------------------------------------------
// Mic-E
// ---------------------------------------------------------------------------

/// A Mic-E compressed position/status packet (DTI: ` or ').
class MicEPacket extends AprsPacket {
  final double lat;
  final double lon;
  final double? altitude;
  final int? course;
  final double? speed;
  final String symbolTable;
  final String symbolCode;
  final String comment;

  /// Human-readable Mic-E status message decoded from the destination field
  /// (e.g. "En Route", "In Service", "Off Duty").
  final String micEMessage;

  /// Human-readable device or software name resolved from the Mic-E comment
  /// suffix (e.g. "Kenwood TH-D72A", "Yaesu FT3D series"), or null if unknown.
  final String? device;

  MicEPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.lat,
    required this.lon,
    this.altitude,
    this.course,
    this.speed,
    required this.symbolTable,
    required this.symbolCode,
    required this.comment,
    required this.micEMessage,
    this.device,
  });
}

// ---------------------------------------------------------------------------
// Query
// ---------------------------------------------------------------------------

/// An APRS query packet (DTI: ?).
///
/// General queries broadcast to the network, e.g. `?APRS?`, `?WX?`, `?IGATE?`.
/// Decoded for visibility only — Meridian does not auto-respond. (Directed
/// queries sent inside a message keep DTI `:` and decode as [MessagePacket].)
class QueryPacket extends AprsPacket {
  /// The query keyword without the surrounding `?`, e.g. `APRS`, `WX`.
  final String query;

  QueryPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.query,
  });
}

// ---------------------------------------------------------------------------
// Station capabilities
// ---------------------------------------------------------------------------

/// An APRS station-capabilities packet (DTI: <).
///
/// Carries a comma-separated list of capability tokens a station advertises,
/// e.g. `IGATE,MSG_CNT=2,LOC_CNT=18`. Decoded for visibility only.
class CapabilitiesPacket extends AprsPacket {
  /// Raw capabilities text after the `<` DTI.
  final String capabilities;

  CapabilitiesPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.capabilities,
  });
}

// ---------------------------------------------------------------------------
// Telemetry
// ---------------------------------------------------------------------------

/// An APRS telemetry data report (DTI: T).
///
/// Carries up to five analog channel values and a digital (binary) field,
/// tagged by a sequence identifier. Channel labels, units, and scaling
/// equations arrive separately as telemetry *definition* messages
/// (PARM/UNIT/EQNS/BITS) and are correlated at the service layer — this packet
/// holds the raw transmitted values only.
class TelemetryPacket extends AprsPacket {
  /// Sequence identifier from the `T#` field, e.g. "014". Stored as text
  /// because the non-numeric literal "MIC" is also valid per APRS spec.
  final String sequence;

  /// Analog channel values in transmission order (up to five). A null entry
  /// marks a field that was blank or could not be parsed.
  final List<double?> analog;

  /// Digital bits as transmitted (conventionally eight, MSB first). Senders
  /// occasionally truncate; the list reflects exactly what was sent.
  final List<bool> digital;

  /// Free-text comment following the digital field, if any.
  final String? comment;

  TelemetryPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.sequence,
    required this.analog,
    required this.digital,
    this.comment,
  });
}

// ---------------------------------------------------------------------------
// Telemetry definition (PARM / UNIT / EQNS / BITS)
// ---------------------------------------------------------------------------

/// Which of the four telemetry-definition components this packet carries.
///
/// Per APRS 1.0.1 §13 a complete definition is delivered as four *separate*
/// messages — they arrive independently (often minutes apart) and any subset
/// may be missing. Each [TelemetryDefinitionPacket] carries exactly one
/// component; the service layer accumulates them per station.
enum TelemetryDefinitionKind { parm, unit, eqns, bits }

/// An APRS telemetry-definition packet.
///
/// On the wire these are DTI `:` messages whose body begins with `PARM.`,
/// `UNIT.`, `EQNS.`, or `BITS.`, addressed to the station whose telemetry they
/// describe (frequently the sender itself, but a base station may define
/// parameters for a remote tracker). They are deliberately a distinct subtype
/// — NOT [MessagePacket] — so they never enter the conversation/ACK pipeline
/// (no phantom threads, no auto-ACK), even when a `{NNN` id is present.
///
/// Only the field(s) relevant to [kind] are populated; the others are empty.
/// The correlation key to a [TelemetryPacket] data report is this packet's
/// [addressee] matched against the data packet's `source` (SSID preserved).
class TelemetryDefinitionPacket extends AprsPacket {
  /// The station this definition describes (correlation target). Trimmed; SSID
  /// preserved because telemetry is SSID-specific.
  final String addressee;

  /// Which component this packet carries.
  final TelemetryDefinitionKind kind;

  /// PARM / UNIT labels in transmission order (up to 13: 5 analog + 8 binary).
  /// Empty for [TelemetryDefinitionKind.eqns] / [TelemetryDefinitionKind.bits].
  final List<String> labels;

  /// EQNS coefficients in transmission order (conventionally 5 channels × 3:
  /// a, b, c with `value = a·v² + b·v + c`). Kept as a flat list — the service
  /// applies per-channel defaults (a=0, b=1, c=0) and tolerates truncation. A
  /// null entry marks a field that could not be parsed. Empty for other kinds.
  final List<double?> coefficients;

  /// BITS 8-bit sense mask (MSB first). Empty for other kinds.
  final List<bool> bitSense;

  /// Optional project title following the BITS sense mask (`BITS.mask,Title`);
  /// kept verbatim (a title may itself contain commas). Null for other kinds.
  final String? projectTitle;

  TelemetryDefinitionPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.addressee,
    required this.kind,
    this.labels = const [],
    this.coefficients = const [],
    this.bitSense = const [],
    this.projectTitle,
  });
}

// ---------------------------------------------------------------------------
// Unknown / catch-all
// ---------------------------------------------------------------------------

/// Returned for any packet that could not be decoded into a typed subclass.
///
/// The [reason] field explains why decoding failed (for debugging/logging).
/// [rawInfo] holds the info field if it could be extracted.
class UnknownPacket extends AprsPacket {
  final String reason;
  final String rawInfo;

  UnknownPacket({
    required super.rawLine,
    required super.source,
    required super.destination,
    required super.path,
    required super.receivedAt,
    super.transportSource,
    required this.reason,
    this.rawInfo = '',
  });
}
