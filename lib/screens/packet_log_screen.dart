import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';

import '../core/packet/aprs_packet.dart';
import '../services/station_service.dart';
import '../ui/widgets/packet_detail_sheet.dart';

/// All filterable packet type labels shown in the filter bar.
enum _PacketFilter {
  all('ALL'),
  pos('POS'),
  msg('MSG'),
  wx('WX'),
  obj('OBJ'),
  item('ITEM'),
  status('STATUS'),
  micE('MIC-E'),
  tel('TEL');

  const _PacketFilter(this.label);
  final String label;
}

/// Full-screen real-time scrolling log of decoded APRS packets.
///
/// Receives [StationService] from the caller so it shares the same live
/// connection — no second TCP session is opened.
class PacketLogScreen extends StatelessWidget {
  const PacketLogScreen({
    super.key,
    required this.service,
    this.appBarActions = const [],
  });

  final StationService service;

  /// Added at the end of the app bar, for a layout without one of its own.
  final List<Widget> appBarActions;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Packet Log'), actions: appBarActions),
      body: PacketLogBody(service: service),
    );
  }
}

/// Embeddable packet log body — filter bar + scrolling packet list.
///
/// Used by [PacketLogScreen] (full-screen push) and desktop side panel.
class PacketLogBody extends StatefulWidget {
  const PacketLogBody({super.key, required this.service});

  final StationService service;

  @override
  State<PacketLogBody> createState() => _PacketLogBodyState();
}

class _PacketLogBodyState extends State<PacketLogBody> {
  _PacketFilter _filter = _PacketFilter.all;

  @override
  Widget build(BuildContext context) {
    // Only the filter bar lives in this widget. The packet list is its own
    // StatefulWidget ([_PacketList]) that owns the packet-stream subscription,
    // so an incoming packet rebuilds the list alone — not the 8 filter chips,
    // which previously re-inflated on every packet (#58).
    return Column(
      children: [
        _FilterBar(
          selected: _filter,
          onChanged: (f) => setState(() => _filter = f),
        ),
        Expanded(
          child: _PacketList(service: widget.service, filter: _filter),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Packet list
// ---------------------------------------------------------------------------

/// Scrolling, lazily-built ([ListView.builder]) packet list.
///
/// Owns the rolling buffer, the packet-stream subscription, the bulk-change
/// listener, and the scroll controller. Extracted from [PacketLogBody] so that
/// per-packet rebuilds stay scoped to this subtree and never re-inflate the
/// filter chips above it (#58).
class _PacketList extends StatefulWidget {
  const _PacketList({required this.service, required this.filter});

  final StationService service;
  final _PacketFilter filter;

  @override
  State<_PacketList> createState() => _PacketListState();
}

class _PacketListState extends State<_PacketList> {
  /// Rolling buffer mirroring [StationService.recentPackets].
  final List<AprsPacket> _packets = [];

  final _scrollController = ScrollController();
  StreamSubscription<AprsPacket>? _subscription;

  /// Whether the user has scrolled up (away from the bottom).
  bool _userScrolledUp = false;

  static final _timeFmt = DateFormat('HH:mm:ss');

  @override
  void initState() {
    super.initState();

    // Seed from the rolling buffer so the list isn't empty on entry.
    _packets.addAll(widget.service.recentPackets);

    // Listen for new packets.
    _subscription = widget.service.packetStream.listen(_onPacket);

    // Listen for bulk changes (e.g. clearPacketLog) that packetStream doesn't
    // signal — sync local buffer when the service's packet count drops.
    widget.service.addListener(_onServiceChanged);

    _scrollController.addListener(_onScroll);
  }

  @override
  void didUpdateWidget(_PacketList oldWidget) {
    super.didUpdateWidget(oldWidget);
    // On filter change, re-enable auto-scroll so the newest matching packet is
    // brought into view — matches the pre-extraction behavior.
    if (oldWidget.filter != widget.filter) _userScrolledUp = false;
  }

  @override
  void dispose() {
    widget.service.removeListener(_onServiceChanged);
    _subscription?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  void _onServiceChanged() {
    final current = widget.service.recentPackets;
    if (current.length < _packets.length) {
      setState(() {
        _packets
          ..clear()
          ..addAll(current);
      });
    }
  }

  void _onPacket(AprsPacket packet) {
    if (!mounted) return;
    setState(() {
      // Newest first — mirror StationService ordering.
      _packets.insert(0, packet);
      if (_packets.length > 500) _packets.removeRange(500, _packets.length);
    });

    // Auto-scroll only when the user hasn't scrolled up.
    if (!_userScrolledUp && _scrollController.hasClients) {
      // The list is newest-first so "newest" is at index 0 — top of the list.
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    // Consider the user to have scrolled up when they are not at the top
    // (newest) item.
    _userScrolledUp = _scrollController.offset > 40;
  }

  List<AprsPacket> get _filtered {
    if (widget.filter == _PacketFilter.all) return _packets;
    return _packets.where((p) => _matchesFilter(p, widget.filter)).toList();
  }

  static bool _matchesFilter(AprsPacket p, _PacketFilter f) {
    return switch (f) {
      _PacketFilter.all => true,
      _PacketFilter.pos => p is PositionPacket,
      _PacketFilter.msg => p is MessagePacket,
      _PacketFilter.wx => p is WeatherPacket,
      _PacketFilter.obj => p is ObjectPacket,
      _PacketFilter.item => p is ItemPacket,
      _PacketFilter.status => p is StatusPacket,
      _PacketFilter.micE => p is MicEPacket,
      _PacketFilter.tel =>
        p is TelemetryPacket || p is TelemetryDefinitionPacket,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final filtered = _filtered;

    if (filtered.isEmpty) {
      return Center(
        child: Text(
          'No packets yet',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }

    return ListView.builder(
      controller: _scrollController,
      itemCount: filtered.length,
      itemBuilder: (context, index) => _PacketRow(
        packet: filtered[index],
        timeFmt: _timeFmt,
        onTap: () => showPacketDetailSheet(context, filtered[index]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Filter bar
// ---------------------------------------------------------------------------

class _FilterBar extends StatelessWidget {
  const _FilterBar({required this.selected, required this.onChanged});

  final _PacketFilter selected;
  final ValueChanged<_PacketFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    // Eager inflation is intentional: the chip set is a fixed, small enum
    // (9 items). Rebuild scope is the concern here, not lazy inflation — and
    // that is handled by isolating this bar from the packet list (#58).
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        children: _PacketFilter.values
            .map(
              (f) => Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text(f.label),
                  selected: selected == f,
                  onSelected: (_) => onChanged(f),
                ),
              ),
            )
            .toList(),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Packet row
// ---------------------------------------------------------------------------

class _PacketRow extends StatelessWidget {
  const _PacketRow({
    required this.packet,
    required this.timeFmt,
    required this.onTap,
  });

  final AprsPacket packet;
  final DateFormat timeFmt;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textTheme = theme.textTheme;

    final typeLabel = _typeLabel(packet);
    final summary = _summary(packet);
    final timeStr = timeFmt.format(packet.receivedAt.toLocal());
    final transportLabel = _transportLabel(packet);

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Type chip — leading, color-coded per packet type
            _TypeBadge(label: typeLabel, brightness: theme.brightness),
            const SizedBox(width: 10),

            // Callsign + summary
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Expanded(
                        child: Text(
                          packet.source,
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: colorScheme.onSurface,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        timeStr,
                        style: textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      if (summary.isNotEmpty)
                        Expanded(
                          child: Text(
                            summary,
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        )
                      else
                        const Spacer(),
                      const SizedBox(width: 8),
                      Text(
                        transportLabel,
                        style: textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant.withValues(
                            alpha: 0.75,
                          ),
                          letterSpacing: 0.4,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _transportLabel(AprsPacket p) {
    final transport = switch (p.transportSource) {
      PacketSource.aprsIs => 'Internet',
      PacketSource.bleTnc ||
      PacketSource.serialTnc ||
      PacketSource.classicBtTnc ||
      PacketSource.tnc => 'RF',
    };
    return p.isOutgoing ? 'Sent · $transport' : transport;
  }

  static String _typeLabel(AprsPacket p) {
    return switch (p) {
      PositionPacket() => 'POS',
      MessagePacket() => 'MSG',
      WeatherPacket() => 'WX',
      ObjectPacket() => 'OBJ',
      ItemPacket() => 'ITEM',
      StatusPacket() => 'STATUS',
      MicEPacket() => 'MIC-E',
      TelemetryPacket() => 'TEL',
      TelemetryDefinitionPacket() => 'TEL DEF',
      QueryPacket() => 'QUERY',
      CapabilitiesPacket() => 'CAP',
      UnknownPacket() => '???',
    };
  }

  static String _summary(AprsPacket p) {
    return switch (p) {
      PositionPacket() => '${_latStr(p.lat)}, ${_lonStr(p.lon)}',
      MessagePacket() => '\u2192 ${p.addressee}: ${p.message}',
      WeatherPacket() => _wxSummary(p),
      ObjectPacket() =>
        '${p.objectName} @ ${_latStr(p.lat)}, ${_lonStr(p.lon)}',
      ItemPacket() => '${p.itemName} @ ${_latStr(p.lat)}, ${_lonStr(p.lon)}',
      StatusPacket() => p.status,
      MicEPacket() =>
        '${_latStr(p.lat)}, ${_lonStr(p.lon)} \u2022 ${p.micEMessage}',
      TelemetryPacket() => _telSummary(p),
      TelemetryDefinitionPacket() => _telDefSummary(p),
      QueryPacket() => '? ${p.query}',
      CapabilitiesPacket() => p.capabilities,
      UnknownPacket() =>
        p.rawLine.length > 40
            ? '${p.rawLine.substring(0, 40)}\u2026'
            : p.rawLine,
    };
  }

  static String _latStr(double lat) {
    final dir = lat >= 0 ? 'N' : 'S';
    return '${lat.abs().toStringAsFixed(3)}\u00b0 $dir';
  }

  static String _lonStr(double lon) {
    final dir = lon >= 0 ? 'E' : 'W';
    return '${lon.abs().toStringAsFixed(3)}\u00b0 $dir';
  }

  static String _wxSummary(WeatherPacket p) {
    final parts = <String>[];
    if (p.temperature != null) {
      final f = p.temperature!.toStringAsFixed(0);
      parts.add('$f \u00b0F');
    }
    if (p.windSpeed != null) {
      parts.add('${p.windSpeed!.toStringAsFixed(0)} mph wind');
    }
    if (p.humidity != null) {
      parts.add('${p.humidity}% RH');
    }
    return parts.isEmpty ? 'Weather' : parts.join(' / ');
  }

  static String _telSummary(TelemetryPacket p) {
    final vals = p.analog.map((v) => v == null ? '—' : _trimNum(v)).join(', ');
    final seq = p.sequence.isEmpty ? '' : '#${p.sequence} ';
    if (seq.isEmpty) return vals.isEmpty ? 'telemetry' : vals;
    return vals.isEmpty ? '${seq}telemetry' : '$seq• $vals';
  }

  static String _telDefSummary(TelemetryDefinitionPacket p) {
    final kind = switch (p.kind) {
      TelemetryDefinitionKind.parm => 'names',
      TelemetryDefinitionKind.unit => 'units',
      TelemetryDefinitionKind.eqns => 'equations',
      TelemetryDefinitionKind.bits => 'bits',
    };
    final detail = switch (p.kind) {
      TelemetryDefinitionKind.parm || TelemetryDefinitionKind.unit =>
        p.labels.where((l) => l.isNotEmpty).join(', '),
      TelemetryDefinitionKind.eqns =>
        p.coefficients.map((c) => c == null ? '—' : _trimNum(c)).join(', '),
      TelemetryDefinitionKind.bits => p.projectTitle ?? '',
    };
    final defFor = '${p.addressee} $kind';
    return detail.isEmpty ? defFor : '$defFor • $detail';
  }
}

/// Formats a telemetry value as an integer when it has no fractional part,
/// otherwise with its natural decimal representation.
String _trimNum(double v) =>
    v == v.roundToDouble() ? v.toInt().toString() : v.toString();

// ---------------------------------------------------------------------------
// Type badge — color-coded per packet type, theme-aware
// ---------------------------------------------------------------------------

class _TypeBadge extends StatelessWidget {
  const _TypeBadge({required this.label, required this.brightness});

  final String label;
  final Brightness brightness;

  @override
  Widget build(BuildContext context) {
    final base = _typeBase(label);
    final isDark = brightness == Brightness.dark;
    final bg = base.withValues(alpha: isDark ? 0.24 : 0.16);
    final fg = isDark ? base.shade200 : base.shade800;
    return Container(
      width: 56,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: fg,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  static MaterialColor _typeBase(String label) => switch (label) {
    'POS' => Colors.blue,
    'MSG' => Colors.deepPurple,
    'WX' => Colors.cyan,
    'OBJ' => Colors.deepOrange,
    'ITEM' => Colors.amber,
    'STATUS' => Colors.green,
    'MIC-E' => Colors.indigo,
    'TEL' => Colors.teal,
    'QUERY' => Colors.pink,
    'CAP' => Colors.brown,
    _ => Colors.blueGrey,
  };
}
