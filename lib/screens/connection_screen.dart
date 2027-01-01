import 'dart:async';
import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../core/connection/aprs_is_connection.dart';
import '../core/connection/ble_connection.dart';
import '../core/connection/classic_bt_connection.dart';
import '../core/connection/connection_registry.dart';
import '../core/connection/serial_connection.dart';
import '../core/packet/aprs_packet.dart' show AprsPacket, PacketSource;
import '../core/transport/ble_constants.dart' show BlePairingIssue;
import '../services/background_service_manager.dart';
import '../services/station_service.dart';
import '../services/station_settings_service.dart';
import '../theme/meridian_colors.dart';
import '../ui/widgets/battery_optimization_card.dart';
import '../ui/widgets/ble_scanner_sheet.dart';
import '../ui/widgets/ble_pairing_notice.dart';
import '../ui/widgets/classic_bt_device_list.dart';
import '../ui/widgets/meridian_status_pill.dart';
import '../ui/widgets/serial_connection_form.dart';

/// Full-screen destination for managing all transport connections.
///
/// Shows active connection cards at the top when ≥1 transport is connected,
/// followed by a platform-adaptive segmented control built from
/// [ConnectionRegistry.available] and the corresponding connection form.
///
/// All services are read from the [Provider] tree.
class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key, this.appBarActions = const []});

  /// Added at the end of the app bar, for a layout without one of its own.
  final List<Widget> appBarActions;

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  // Segmented control selection index into the grouped segment list (BLE and
  // Classic BT are merged into a single "Bluetooth" segment).
  int _tab = 0;

  // Sub-selector within the merged Bluetooth segment: 0 = BLE, 1 = Classic BT.
  int _btSubTab = 0;

  // Packet counters keyed by connection ID.
  final Map<String, int> _packetCountById = {};

  // Drives the page scroll so we can snap back to the top (where the Active
  // Connections card shows "Connecting…") when a connect is initiated from a
  // long device list further down.
  final _scrollController = ScrollController();

  StreamSubscription<AprsPacket>? _packetSub;

  @override
  void initState() {
    super.initState();

    final stationService = context.read<StationService>();

    // Seed packet counters from the rolling buffer.
    for (final p in stationService.recentPackets) {
      final key = switch (p.transportSource) {
        PacketSource.tnc => 'ble_tnc',
        PacketSource.bleTnc => 'ble_tnc',
        PacketSource.serialTnc => 'serial_tnc',
        PacketSource.classicBtTnc => 'classic_bt_tnc',
        PacketSource.aprsIs => 'aprs_is',
      };
      _packetCountById[key] = (_packetCountById[key] ?? 0) + 1;
    }

    // Keep counters live as new packets arrive.
    _packetSub = stationService.packetStream.listen((p) {
      if (!mounted) return;
      setState(() {
        final key = switch (p.transportSource) {
          PacketSource.tnc => 'ble_tnc',
          PacketSource.bleTnc => 'ble_tnc',
          PacketSource.serialTnc => 'serial_tnc',
          PacketSource.classicBtTnc => 'classic_bt_tnc',
          PacketSource.aprsIs => 'aprs_is',
        };
        _packetCountById[key] = (_packetCountById[key] ?? 0) + 1;
      });
    });
  }

  @override
  void dispose() {
    _packetSub?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  /// Snap the page back to the top so the just-initiated connection's
  /// "Connecting…" card is visible — the device lists can be long enough that a
  /// tap leaves the user scrolled past the status area.
  void _scrollToTop() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final registry = context.watch<ConnectionRegistry>();
    final segments = _buildSegments(registry.available);

    // Clamp tab index to remain valid if registry changes.
    if (_tab >= segments.length && segments.isNotEmpty) {
      _tab = segments.length - 1;
    }

    final activeConnections = registry.all.where((c) {
      return c.status == ConnectionStatus.connected ||
          c.status == ConnectionStatus.connecting ||
          c.status == ConnectionStatus.reconnecting ||
          c.status == ConnectionStatus.waitingForDevice;
    }).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Connection'),
        actions: widget.appBarActions,
      ),
      body: SingleChildScrollView(
        controller: _scrollController,
        padding: const EdgeInsets.only(bottom: 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── Background service reconnecting banner (Android) ──────────
            if (!kIsWeb && Platform.isAndroid)
              Consumer<BackgroundServiceManager>(
                builder: (context, bsm, _) {
                  if (bsm.state != BackgroundServiceState.reconnecting) {
                    return const SizedBox.shrink();
                  }
                  return ColoredBox(
                    color: MeridianColors.warning.withValues(alpha: 0.15),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator.adaptive(
                              strokeWidth: 2,
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text('Reconnecting in background\u2026'),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),

            // ── Active connections ────────────────────────────────────────
            if (activeConnections.isNotEmpty) ...[
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _SectionLabel('Active connections'),
              ),
              ...activeConnections.map(
                (conn) => Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: _ActiveConnectionCard(
                    connection: conn,
                    packetCount: _packetCountById[conn.id] ?? 0,
                  ),
                ),
              ),
              const SizedBox(height: 20),
              const Divider(height: 1),
            ],

            // ── Segmented control + tabs ──────────────────────────────────
            const SizedBox(height: 20),
            if (segments.length > 1)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _buildSegmentedControl(segments),
              ),
            const SizedBox(height: 20),
            if (segments.isNotEmpty)
              _buildSegmentContent(
                segments[_tab.clamp(0, segments.length - 1)],
              ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Segment grouping
  // ---------------------------------------------------------------------------

  /// Collapse the available connections into presentational segments. BLE and
  /// Classic BT merge into a single "Bluetooth" segment (they remain two
  /// distinct registered connections — the merge is purely at the selector
  /// layer); every other connection is its own segment. Registry order is
  /// preserved: APRS-IS, Bluetooth, Serial.
  List<_ConnSegment> _buildSegments(List<MeridianConnection> available) {
    final bluetooth = available
        .where(
          (c) =>
              c.type == ConnectionType.bleTnc ||
              c.type == ConnectionType.classicBtTnc,
        )
        .toList();

    final segments = <_ConnSegment>[];
    var bluetoothAdded = false;
    for (final conn in available) {
      if (conn.type == ConnectionType.bleTnc ||
          conn.type == ConnectionType.classicBtTnc) {
        if (!bluetoothAdded) {
          segments.add(_ConnSegment('Bluetooth', bluetooth));
          bluetoothAdded = true;
        }
        continue;
      }
      segments.add(_ConnSegment(conn.displayName, [conn]));
    }
    return segments;
  }

  // ---------------------------------------------------------------------------
  // Segmented control
  // ---------------------------------------------------------------------------

  Widget _buildSegmentedControl(List<_ConnSegment> segments) {
    if (!kIsWeb && Platform.isIOS) {
      final children = <int, Widget>{
        for (var i = 0; i < segments.length; i++)
          i: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(segments[i].label),
          ),
      };
      return CupertinoSlidingSegmentedControl<int>(
        groupValue: _tab,
        children: children,
        onValueChanged: (v) => setState(() => _tab = v ?? 0),
      );
    }

    return SegmentedButton<int>(
      segments: [
        for (var i = 0; i < segments.length; i++)
          ButtonSegment(value: i, label: Text(segments[i].label)),
      ],
      selected: {_tab.clamp(0, segments.length - 1)},
      onSelectionChanged: (s) => setState(() => _tab = s.first),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab content dispatch
  // ---------------------------------------------------------------------------

  Widget _buildSegmentContent(_ConnSegment segment) {
    if (segment.isBluetooth) return _buildBluetoothTab(segment);
    final conn = segment.connections.first;
    if (conn is AprsIsConnection) return _buildAprsTab(conn);
    if (conn is SerialConnection) return _buildSerialTab(conn);
    // Fallback for test fakes or unknown connection types.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Text(conn.displayName),
    );
  }

  // ── Bluetooth tab (BLE + Classic BT) ─────────────────────────────────────────

  Widget _buildBluetoothTab(_ConnSegment segment) {
    final bleList = segment.connections.whereType<BleConnection>().toList();
    final classicList = segment.connections
        .whereType<ClassicBtConnection>()
        .toList();
    final ble = bleList.isEmpty ? null : bleList.first;
    final classic = classicList.isEmpty ? null : classicList.first;
    final theme = Theme.of(context);

    // Chip row renders only when both sub-transports are available (Android).
    // iOS → BLE only (no chips); desktop (Phase 3) → Classic only (no chips).
    final showChips = ble != null && classic != null;

    final Widget content;
    if (showChips) {
      content = _btSubTab == 0
          ? _buildBleContent(ble, classic: classic)
          : _buildClassicContent(classic);
    } else if (ble != null) {
      content = _buildBleContent(ble);
    } else if (classic != null) {
      content = _buildClassicContent(classic);
    } else {
      content = const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: _SectionLabel('Bluetooth TNC'),
          ),
          if (showChips) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('BLE'),
                    selected: _btSubTab == 0,
                    onSelected: (_) => setState(() => _btSubTab = 0),
                  ),
                  ChoiceChip(
                    label: const Text('Classic'),
                    selected: _btSubTab == 1,
                    onSelected: (_) => setState(() => _btSubTab = 1),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          DefaultTextStyle.merge(
            style: theme.textTheme.bodyMedium,
            child: content,
          ),
        ],
      ),
    );
  }

  // ── APRS-IS tab ────────────────────────────────────────────────────────────

  Widget _buildAprsTab(AprsIsConnection conn) {
    final theme = Theme.of(context);
    final settings = context.watch<StationSettingsService>();
    final allowed = settings.credentials.canUseAprsIs;
    final isConnected = conn.status == ConnectionStatus.connected;
    final isConnecting = conn.status == ConnectionStatus.connecting;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _InfoRow(label: 'Server', value: _aprsIsHost(conn)),
                  const SizedBox(height: 8),
                  _InfoRow(label: 'Port', value: _aprsIsPort(conn)),
                  const SizedBox(height: 8),
                  _InfoRow(
                    label: 'Callsign',
                    value: settings.callsign.isEmpty
                        ? '— not set'
                        : settings.fullAddress,
                    valueColor: allowed ? null : theme.colorScheme.error,
                  ),
                  if (!allowed) ...[
                    const SizedBox(height: 4),
                    Text(
                      settings.isLicensed
                          ? 'APRS-IS needs a valid callsign. Set yours in '
                                'Settings → My Station.'
                          : 'APRS-IS is for licensed amateur radio operators. '
                                'If you have a license, turn it on in '
                                'Settings → My Station. Without one, you can '
                                'still listen with a radio and a TNC'
                                '${kIsWeb ? ', in the app for phones and computers' : ''}.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Text(
                    'Edit server in Settings (coming in a future update).',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (isConnected)
            Text(
              'Connected — disconnect from the card above.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            )
          else
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: isConnecting || !allowed ? null : conn.connect,
                child: Text(switch (conn.status) {
                  ConnectionStatus.connecting => 'Connecting\u2026',
                  ConnectionStatus.reconnecting => 'Retry now',
                  _ => 'Connect APRS-IS',
                }),
              ),
            ),
        ],
      ),
    );
  }

  // ── BLE sub-content (inside the Bluetooth tab) ───────────────────────────────

  /// Switches from a BLE pairing that stopped working to Classic Bluetooth.
  Future<void> _useClassic(
    BleConnection ble,
    ClassicBtConnection classic,
    BlePairingIssue device,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _btSubTab = 1);
    _scrollToTop();
    await ble.disconnect();
    await classic.connectToDevice(device.id, name: device.name);
    if (classic.status == ConnectionStatus.error) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            'Could not connect to ${device.name ?? 'the TNC'} over Classic '
            'Bluetooth.',
          ),
        ),
      );
    }
  }

  Widget _buildBleContent(BleConnection conn, {ClassicBtConnection? classic}) {
    final onUseClassic = classic == null
        ? null
        : (BlePairingIssue device) => _useClassic(conn, classic, device);
    final isSessionActive =
        conn.status == ConnectionStatus.connected ||
        conn.status == ConnectionStatus.reconnecting ||
        conn.status == ConnectionStatus.waitingForDevice;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Surfaced whenever the user is on the BLE sub-tab — applies equally
        // before/after a session is established because the prompt is about
        // keeping the link alive in the background, not about starting one.
        const BatteryOptimizationCard(),
        const SizedBox(height: 12),
        if (isSessionActive) ...[
          BlePairingNotice(connection: conn, onUseClassic: onUseClassic),
          Text(
            'Connected — disconnect from the card above.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ] else
          BleScannerSheet(
            bleConnection: conn,
            showDragHandle: false,
            onBack: () {},
            showBackButton: false,
            onUseClassic: onUseClassic,
          ),
      ],
    );
  }

  // ── Classic BT sub-content (inside the Bluetooth tab) ─────────────────────────

  Widget _buildClassicContent(ClassicBtConnection conn) {
    final isSessionActive =
        conn.status == ConnectionStatus.connected ||
        conn.status == ConnectionStatus.reconnecting ||
        conn.status == ConnectionStatus.waitingForDevice;

    if (isSessionActive) {
      return Text(
        'Connected — disconnect from the card above.',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
    }
    return ClassicBtDeviceList(
      connection: conn,
      onConnectInitiated: _scrollToTop,
    );
  }

  // ── Serial TNC tab ─────────────────────────────────────────────────────────

  Widget _buildSerialTab(SerialConnection conn) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: SerialConnectionForm(connection: conn),
    );
  }
}

// =============================================================================
// Segment model
// =============================================================================

/// A presentational segment in the connection selector. Most segments wrap a
/// single connection; the "Bluetooth" segment groups the BLE and Classic BT
/// connections behind one tab with a [ChoiceChip] sub-selector.
class _ConnSegment {
  const _ConnSegment(this.label, this.connections);

  final String label;
  final List<MeridianConnection> connections;

  bool get isBluetooth => connections.any(
    (c) =>
        c.type == ConnectionType.bleTnc ||
        c.type == ConnectionType.classicBtTnc,
  );
}

// =============================================================================
// Active connection card (unified)
// =============================================================================

class _ActiveConnectionCard extends StatelessWidget {
  const _ActiveConnectionCard({
    required this.connection,
    required this.packetCount,
  });

  final MeridianConnection connection;
  final int packetCount;

  static IconData _iconFor(ConnectionType type) => switch (type) {
    ConnectionType.aprsIs => Symbols.wifi,
    ConnectionType.bleTnc => Symbols.bluetooth,
    ConnectionType.classicBtTnc => Symbols.bluetooth,
    ConnectionType.serialTnc => Symbols.usb,
  };

  static String _subtitleFor(MeridianConnection conn) {
    if (conn is AprsIsConnection) return conn.serverDisplay;
    if (conn is SerialConnection) {
      return conn.activeConfig?.port ?? 'Serial TNC';
    }
    if (conn is ClassicBtConnection) {
      return conn.deviceName ?? conn.deviceAddress ?? 'Classic BT';
    }
    if (conn.type == ConnectionType.bleTnc) return 'BLE TNC';
    return conn.displayName;
  }

  static String _formatCount(int n) => '$n packet${n == 1 ? '' : 's'} received';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final conn = connection;
    final status = conn.status;
    final displayStatus = status == ConnectionStatus.connected
        ? status
        : ConnectionStatus.connecting;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(_iconFor(conn.type), size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    conn.displayName,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                MeridianStatusPill(
                  status: displayStatus,
                  warning: conn.isTxRejected || conn.isLoginRefused
                      ? 'Login failed'
                      : null,
                  label: switch (status) {
                    ConnectionStatus.connected => 'Connected',
                    ConnectionStatus.connecting => 'Connecting\u2026',
                    _ => 'Reconnecting\u2026',
                  },
                ),
                if (conn.beaconingEnabled) ...[
                  const SizedBox(width: 8),
                  _TxBadge(),
                ],
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _subtitleFor(conn),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (conn.isTxRejected || conn.isLoginRefused) ...[
              const SizedBox(height: 8),
              _LoginRejectedNotice(refused: conn.isLoginRefused),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 2),
            Text(
              _formatCount(packetCount),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            SwitchListTile.adaptive(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Beacon'),
              value: conn.beaconingEnabled,
              onChanged: (v) => conn.setBeaconingEnabled(v),
            ),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: MeridianColors.danger,
                  side: const BorderSide(color: MeridianColors.danger),
                ),
                onPressed: conn.disconnect,
                child: const Text('Disconnect'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// =============================================================================
// Small shared widgets
// =============================================================================

class _LoginRejectedNotice extends StatelessWidget {
  const _LoginRejectedNotice({required this.refused});

  /// The server turned us away altogether.
  final bool refused;

  @override
  Widget build(BuildContext context) {
    // A restored backup comes without the passcode.
    final missing = context.select<StationSettingsService, bool>(
      (s) => s.passcode.isEmpty,
    );
    final String text;
    if (refused) {
      text =
          'The server refused the login, so no packets arrive over the '
          'internet. Meridian keeps trying. If this goes on, check your '
          'callsign in Settings → My Station.';
    } else if (missing) {
      text =
          'No passcode is saved, so the server is ignoring everything '
          'you send. Enter your passcode in Settings → My Station, '
          'then disconnect and reconnect.';
    } else {
      text =
          'The server did not accept your passcode, so it is ignoring '
          'everything you send. Check your callsign and passcode in '
          'Settings → My Station, then disconnect and reconnect.';
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Symbols.warning, size: 18, color: MeridianColors.warning),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: Theme.of(context).textTheme.bodySmall),
        ),
      ],
    );
  }
}

class _TxBadge extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: primary.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        'TX',
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: primary,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value, this.valueColor});

  final String label;
  final String value;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 80,
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: valueColor,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      title.toUpperCase(),
      style: theme.textTheme.labelSmall?.copyWith(
        color: theme.colorScheme.primary,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.8,
      ),
    );
  }
}

/// Splits `host:port` from [AprsIsConnection.serverDisplay] for the
/// per-tab info card. Falls back gracefully if the format is unexpected.
String _aprsIsHost(AprsIsConnection conn) {
  final s = conn.serverDisplay;
  final idx = s.lastIndexOf(':');
  return idx > 0 ? s.substring(0, idx) : s;
}

String _aprsIsPort(AprsIsConnection conn) {
  final s = conn.serverDisplay;
  final idx = s.lastIndexOf(':');
  return idx > 0 && idx < s.length - 1 ? s.substring(idx + 1) : '';
}
