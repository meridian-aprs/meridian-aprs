/// TX router that fans out outgoing APRS packets across all connected and
/// beaconing-enabled [MeridianConnection]s.
///
/// Per-message routing follows the unconditional Serial > Classic BT > BLE >
/// APRS-IS hierarchy (ADR-029, ADR-069). Per-beacon routing honours
/// [MeridianConnection.beaconingEnabled] on each connection. There is no
/// per-message transport override.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/connection/connection_registry.dart';
import '../core/packet/aprs_packet.dart';
import 'station_settings_service.dart';

// ---------------------------------------------------------------------------
// Banner events
// ---------------------------------------------------------------------------

/// Events emitted by [TxService] to drive banner UI.
sealed class TxEvent {}

/// A TNC (Serial, Classic BT, or BLE) disconnected while RF was the active TX
/// path.
class TxEventTncDisconnected extends TxEvent {}

/// A TNC (Serial, Classic BT, or BLE) reconnected — notify the user that RF is
/// live again.
class TxEventTncReconnected extends TxEvent {}

/// A TX attempt was rejected because the user is not marked as a licensed
/// amateur. Surfaced once per app session to prompt them to flip the toggle
/// in Settings → My Station rather than silently dropping packets.
class TxEventUnlicensed extends TxEvent {}

// ---------------------------------------------------------------------------
// TxService
// ---------------------------------------------------------------------------

class TxService extends ChangeNotifier {
  TxService(this._registry, this._settings, {this.onSent})
    : _wasLicensed = _settings.isLicensed {
    _registry.addListener(_onRegistryChanged);
    _settings.addListener(_onSettingsChanged);
  }

  final ConnectionRegistry _registry;
  final StationSettingsService _settings;
  final _eventController = StreamController<TxEvent>.broadcast();

  /// Invoked once per successful per-connection transmit so outgoing packets
  /// can be recorded in the packet log tagged with their actual transport.
  final void Function(String aprsLine, PacketSource source)? onSent;

  static PacketSource _packetSourceFor(ConnectionType t) => switch (t) {
    ConnectionType.aprsIs => PacketSource.aprsIs,
    ConnectionType.bleTnc => PacketSource.bleTnc,
    ConnectionType.serialTnc => PacketSource.serialTnc,
    ConnectionType.classicBtTnc => PacketSource.classicBtTnc,
  };

  bool _tncWasConnected = false;
  bool _unlicensedNotified = false;
  bool _wasLicensed;

  void _rejectUnlicensed(String reason) {
    debugPrint('[TxService] $reason rejected: unlicensed mode');
    if (_unlicensedNotified) return;
    _unlicensedNotified = true;
    _eventController.add(TxEventUnlicensed());
  }

  /// Reset the once-per-session unlicensed-banner dedupe whenever the user
  /// flips Licensed off. The banner should fire again the next time they
  /// try to TX in receive-only mode — otherwise toggling off → on → off →
  /// TX silently swallows the rejection.
  void _onSettingsChanged() {
    final nowLicensed = _settings.isLicensed;
    if (_wasLicensed && !nowLicensed) {
      _unlicensedNotified = false;
    }
    _wasLicensed = nowLicensed;
  }

  // ---------------------------------------------------------------------------
  // Public API — routing
  // ---------------------------------------------------------------------------

  /// Stream of [TxEvent]s for UI banner display. Surfaces TNC connect /
  /// disconnect transitions and unlicensed-mode TX rejections.
  Stream<TxEvent> get events => _eventController.stream;

  /// Human-readable label for the effective TX path.
  ///
  /// e.g. `"Auto [Serial]"`, `"Auto [BLE]"`, `"Auto [APRS-IS]"`.
  String get resolvedTxLabel {
    final conn = _effectiveConnection();
    if (conn == null) return 'Auto';
    return switch (conn.type) {
      ConnectionType.serialTnc => 'Auto [Serial]',
      ConnectionType.classicBtTnc => 'Auto [Classic BT]',
      ConnectionType.bleTnc => 'Auto [BLE]',
      ConnectionType.aprsIs => 'Auto [APRS-IS]',
    };
  }

  /// Send [aprsLine] via the resolved effective connection.
  ///
  /// When [forceVia] is provided, the first connected connection of that type
  /// is used; otherwise the hierarchy (Serial > Classic BT > BLE > APRS-IS) is
  /// applied.
  ///
  /// [digipeaterPath] overrides the default digipeater aliases when the
  /// effective connection is RF (Serial, Classic BT, or BLE). APRS-IS
  /// connections ignore
  /// this. Used by v0.17 group-message / bulletin send.
  ///
  /// No-op when the user is unlicensed — TX is unconditionally blocked.
  ///
  /// Returns whether the line was handed to a connection: false when TX is
  /// unlicensed or no suitable connection is live.
  Future<bool> sendLine(
    String aprsLine, {
    ConnectionType? forceVia,
    List<String>? digipeaterPath,
  }) async {
    if (!_settings.isLicensed) {
      _rejectUnlicensed('TX');
      return false;
    }
    final conn = _effectiveConnection(forceVia: forceVia);
    if (conn == null) return false;
    await conn.sendLine(aprsLine, digipeaterPath: digipeaterPath);
    onSent?.call(aprsLine, _packetSourceFor(conn.type));
    return true;
  }

  /// Send a bulletin packet honoring the per-bulletin transport flags. Unlike
  /// [sendLine], this does *not* use the Serial > Classic BT > BLE > APRS-IS
  /// hierarchy — bulletins can independently go via RF, APRS-IS, or both, per
  /// the user's `viaRf` / `viaAprsIs` settings on each `OutgoingBulletin`
  /// (ADR-057).
  ///
  /// When [viaRf] is true, the first live TNC (Serial, Classic BT, or BLE)
  /// receives the line with [rfPath] as the digipeater path. When [viaAprsIs]
  /// is true, the APRS-IS connection receives the line (paths ignored). If
  /// both are true and both are connected, the line goes to both.
  Future<void> sendBulletin(
    String aprsLine, {
    required bool viaRf,
    required bool viaAprsIs,
    List<String>? rfPath,
  }) async {
    if (!_settings.isLicensed) {
      _rejectUnlicensed('bulletin TX');
      return;
    }
    if (viaAprsIs) {
      final conn = _registry.all
          .where((c) => c.type == ConnectionType.aprsIs && c.isConnected)
          .firstOrNull;
      if (conn != null) {
        try {
          await conn.sendLine(aprsLine);
          onSent?.call(aprsLine, _packetSourceFor(conn.type));
        } catch (e) {
          debugPrint('TxService: bulletin via APRS-IS failed: $e');
        }
      }
    }
    if (viaRf) {
      final conn = _registry.all
          .where(
            (c) =>
                (c.type == ConnectionType.serialTnc ||
                    c.type == ConnectionType.classicBtTnc ||
                    c.type == ConnectionType.bleTnc) &&
                c.isConnected,
          )
          .firstOrNull;
      if (conn != null) {
        try {
          await conn.sendLine(aprsLine, digipeaterPath: rfPath);
          onSent?.call(aprsLine, _packetSourceFor(conn.type));
        } catch (e) {
          debugPrint('TxService: bulletin via RF (${conn.id}) failed: $e');
        }
      }
    }
  }

  /// Fan out [aprsLine] to every connection where
  /// [MeridianConnection.beaconingEnabled] is true and the connection is live.
  ///
  /// Each connection is attempted independently — a failure on one does not
  /// block the others.
  ///
  /// No-op when the user is unlicensed — TX is unconditionally blocked.
  Future<void> sendBeacon(String aprsLine) async {
    if (!_settings.isLicensed) {
      _rejectUnlicensed('beacon TX');
      return;
    }
    for (final conn in _registry.all) {
      if (conn.beaconingEnabled && conn.isConnected) {
        try {
          await conn.sendLine(aprsLine);
          onSent?.call(aprsLine, _packetSourceFor(conn.type));
        } catch (e) {
          debugPrint('TxService: sendBeacon via ${conn.id} failed: $e');
        }
      }
    }
  }

  /// Send [aprsLine] to the first connected TNC (Serial, Classic BT, or BLE).
  ///
  /// Used by [BackgroundServiceManager] to forward background-isolate IPC
  /// beacon/bulletin requests to the live TNC connection. [digipeaterPath]
  /// overrides the default digipeater aliases (bulletins use WIDE2-2).
  Future<void> sendViaTncOnly(
    String aprsLine, {
    List<String>? digipeaterPath,
  }) async {
    final conn = _registry.all
        .where(
          (c) =>
              (c.type == ConnectionType.serialTnc ||
                  c.type == ConnectionType.classicBtTnc ||
                  c.type == ConnectionType.bleTnc) &&
              c.isConnected,
        )
        .firstOrNull;
    if (conn != null) {
      await conn.sendLine(aprsLine, digipeaterPath: digipeaterPath);
      onSent?.call(aprsLine, _packetSourceFor(conn.type));
    }
  }

  /// True when any TNC (Serial, Classic BT, or BLE) is currently live.
  bool get _tncAvailable => _registry.all.any(
    (c) =>
        (c.type == ConnectionType.bleTnc ||
            c.type == ConnectionType.serialTnc ||
            c.type == ConnectionType.classicBtTnc) &&
        c.isConnected,
  );

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  @override
  void dispose() {
    _registry.removeListener(_onRegistryChanged);
    _settings.removeListener(_onSettingsChanged);
    _eventController.close();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Internal
  // ---------------------------------------------------------------------------

  MeridianConnection? _effectiveConnection({ConnectionType? forceVia}) {
    if (forceVia != null) {
      return _registry.all
          .where((c) => c.type == forceVia && c.isConnected)
          .firstOrNull;
    }
    const order = [
      ConnectionType.serialTnc,
      ConnectionType.classicBtTnc,
      ConnectionType.bleTnc,
      ConnectionType.aprsIs,
    ];
    for (final type in order) {
      final conn = _registry.all
          .where((c) => c.type == type && c.isConnected)
          .firstOrNull;
      if (conn != null) return conn;
    }
    return null;
  }

  void _onRegistryChanged() {
    final tncNowConnected = _tncAvailable;
    if (_tncWasConnected && !tncNowConnected) {
      _eventController.add(TxEventTncDisconnected());
    } else if (!_tncWasConnected && tncNowConnected) {
      _eventController.add(TxEventTncReconnected());
    }
    _tncWasConnected = tncNowConnected;
    notifyListeners();
  }
}
