import 'dart:async';
import 'dart:math' show max;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/beaconing/smart_beacon_scheduler.dart';
import '../core/beaconing/smart_beaconing.dart';
import '../core/connection/aprs_is_connection.dart';
import '../core/connection/connection_credentials.dart';
import '../core/connection/meridian_connection.dart';
import '../core/credentials/credential_key.dart';
import '../core/credentials/secure_credential_store.dart';
import '../core/packet/aprs_encoder.dart';
import '../core/transport/aprs_is_one_shot.dart';
import '../core/util/clock.dart';
import '../database/database_provider.dart';
import '../database/meridian_database.dart';
import 'background_log.dart';
import 'beaconing_service.dart' show BeaconMode, BeaconingService;
import 'messaging_settings_service.dart';
import 'station_settings_service.dart';

/// Entry point called by flutter_foreground_task when the foreground service
/// starts. Runs in the background isolate.
///
/// Must be a top-level function annotated with @pragma('vm:entry-point') to
/// prevent tree-shaking in release builds.
@pragma('vm:entry-point')
void startMeridianConnectionTask() {
  FlutterForegroundTask.setTaskHandler(MeridianConnectionTask());
}

/// Signature of [sendAprsIsOneShot]; injectable for tests.
typedef AprsIsOneShotSender =
    Future<void> Function({
      required String host,
      required int port,
      required String loginLine,
      required String line,
      required Future<bool> Function() stillAllowed,
    });

/// Background-isolate [TaskHandler] that keeps the Android foreground service
/// alive and handles position beaconing while the main isolate is suspended
/// (screen locked).
///
/// **Lifecycle:**
/// - On app backgrounded: [BackgroundServiceManager] calls
///   [FlutterForegroundTask.sendDataToTask] with `{type: start_beaconing}`.
///   The handler schedules a timer and fires beacons at the configured interval.
/// - On app foregrounded: [BackgroundServiceManager] sends `{type: stop_beaconing}`
///   and the timer is cancelled. The main isolate resumes normal beaconing.
///
/// **Settings:** All settings (callsign, symbol, interval, etc.) are read from
/// [SharedPreferences] on each beacon so changes propagate immediately on the
/// next fire.
///
/// **Transmission (ADR-075):** All connections live on the main isolate, so
/// each packet is handed over by IPC and sent through `TxService`. If the main
/// isolate doesn't answer (the user swiped the app away, but the service
/// outlives it) packets bound for APRS-IS go out over a short-lived socket.
class MeridianConnectionTask extends TaskHandler {
  MeridianConnectionTask({
    Clock clock = DateTime.now,
    void Function(Object data)? sendToMain,
    SecureCredentialStore? credentialStore,
    AprsIsOneShotSender oneShotSender = sendAprsIsOneShot,
    Duration ackTimeout = const Duration(seconds: 10),
    Future<void> Function({String? title, String? text})? updateNotification,
  }) : _clock = clock,
       _sendToMain = sendToMain ?? FlutterForegroundTask.sendDataToMain,
       _credentialStore = credentialStore,
       _oneShotSender = oneShotSender,
       _ackTimeout = ackTimeout,
       _updateNotification = updateNotification ?? _updateService;

  final Clock _clock;
  final void Function(Object data) _sendToMain;
  final SecureCredentialStore? _credentialStore;
  final AprsIsOneShotSender _oneShotSender;

  /// How long the main isolate has to answer a transmit request before it is
  /// presumed gone. Requests expire at half this, which leaves the other half
  /// for the ack to arrive: a main isolate that accepts at the last moment must
  /// not be mistaken for a dead one, or the packet would go out twice.
  final Duration _ackTimeout;

  final Future<void> Function({String? title, String? text})
  _updateNotification;

  static Future<void> _updateService({String? title, String? text}) =>
      FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
      );

  /// True once the main isolate stops answering, usually because Android ended
  /// the app and then restarted only the service. This isolate then beacons and
  /// owns the whole notification.
  bool _mainGone = false;

  /// Whether the main isolate has sent anything since the last heartbeat.
  bool _heardFromMain = true;

  /// How long an accepted request may take to transmit. Generous because BLE
  /// writes can queue; hitting it means the main isolate died mid-send.
  static const _resultTimeout = Duration(seconds: 60);

  /// Seeded from the clock so that a reply to a previous instance of this task
  /// (the OS can restart the service) never matches a new request.
  late int _nextRequestId = _clock().microsecondsSinceEpoch;
  final Map<int, Completer<bool>> _pendingAcks = {};
  final Map<int, Completer<bool>> _pendingResults = {};

  Timer? _beaconTimer;
  Timer? _bulletinTimer;

  /// Runs while the main isolate has the chance to answer `task_restarted`.
  Timer? _restartTimer;
  int? _lastBeaconTs; // ms since epoch; null until first beacon this session

  /// Client connection to the shared `meridian.db`, obtained from the main
  /// isolate's `DriftIsolate` via `IsolateNameServer` (ADR-062). Lazily
  /// established on first bulletin tick; null while the main isolate hasn't
  /// registered its port yet (e.g. a startup race), in which case the tick is
  /// skipped and retried next time.
  MeridianDatabase? _bgDb;

  /// Master kill-switch for beaconing in this isolate. `true` between
  /// `start_beaconing` and `stop_beaconing` IPCs from the main isolate;
  /// `false` outside that window.
  ///
  /// Load-bearing: `_onBeaconTimer` calls `_sendBeacon().whenComplete(
  /// _scheduleNextBeacon)`. If `stop_beaconing` IPC arrives while
  /// `_sendBeacon` is in flight, `_scheduleNextBeacon` would otherwise
  /// re-arm `_beaconTimer` after the IPC tried to clear it — leaving
  /// the BG isolate firing beacons forever with no way to stop short
  /// of killing the FGS. Every scheduling and transmission entry
  /// point is gated on this flag.
  bool _wantsBeaconing = false;

  /// Active beacon mode for this background session. Set on `start_beaconing`
  /// IPC from the main isolate; treated as auto if not yet set.
  BeaconMode _activeMode = BeaconMode.auto;

  /// Smart-mode scheduler. Non-null only while `_activeMode == BeaconMode.smart`.
  SmartBeaconScheduler? _smart;

  /// GPS position stream subscription. Active only in smart mode.
  StreamSubscription<Position>? _positionSub;

  @visibleForTesting
  bool get debugWantsBeaconing => _wantsBeaconing;

  @visibleForTesting
  Timer? get debugBeaconTimer => _beaconTimer;

  @visibleForTesting
  Future<void> debugSendBeacon() => _sendBeacon();

  @visibleForTesting
  Future<void> debugProcessBulletins(MeridianDatabase db) {
    _bgDb = db;
    return _processOutgoingBulletins();
  }

  /// Bulletin scheduler tick interval in the background isolate. Matches the
  /// main-isolate `BulletinScheduler` cadence so schedule math is consistent.
  static const _bulletinTickSeconds = 30;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    // Beacon timer starts only on explicit 'start_beaconing' message from
    // the main isolate. The bulletin timer, in contrast, runs unconditionally
    // while the foreground service is alive — bulletins are independently
    // scheduled per row (ADR-057) and don't need a main-isolate handshake.
    _scheduleNextBulletinTick();

    // Android started the service by itself: after a reboot, or after ending
    // it. Usually the app isn't running then, so nothing would tell this
    // isolate to beacon.
    _log('service started by ${starter.name}');
    if (starter == TaskStarter.system) {
      _restartTimer = Timer(_ackTimeout, _resumeWithoutMain);
      _sendToMain({'type': 'task_restarted'});
    }
  }

  void _log(String event) => BackgroundLog.add(event, now: _clock()).ignore();

  /// Continues beaconing without the main isolate if it was on, over APRS-IS
  /// only: the TNC connections need the main isolate.
  ///
  /// That includes when the main isolate had paused beaconing because nothing
  /// was connected. It can't restart it any more (#100).
  Future<void> _resumeWithoutMain() async {
    _restartTimer = null;
    if (!_mainGone) _log('the app does not answer');
    _mainGone = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    // The app may have been opened meanwhile, and is then in charge.
    if (!_mainGone) return;
    if (_wantsBeaconing) return _refreshNotification();
    final mode = prefs.getInt('beacon_mode') ?? BeaconMode.manual.index;
    if (prefs.getBool(BeaconingService.keyActive) == true &&
        mode != BeaconMode.manual.index &&
        StationSettingsService.isLicensedFrom(prefs)) {
      _log('beaconing without the app');
      _wantsBeaconing = true;
      _activeMode = _readBeaconMode(prefs);
      _scheduleFirstBeacon(
        prefs.getInt(BeaconingService.keyLastBeacon) ?? 0,
        minDelay: _restartSettleTime,
      );
    }
    await _refreshNotification();
  }

  /// Time for the network to come up after a reboot.
  static const _restartSettleTime = Duration(seconds: 30);

  @override
  void onRepeatEvent(DateTime timestamp) {
    // 60-second heartbeat — prevents aggressive OEM firmware (MIUI, OneUI)
    // from terminating services that show no recent activity.

    // Ask the main isolate to verify each APRS-IS connection is still
    // receiving. Driven from the OS-scheduled FGS heartbeat rather than a
    // Dart Timer because Dart Timers in the main isolate can be stretched
    // arbitrarily under Android Doze, leaving the in-isolate read watchdog
    // unable to fire (Issue #76).
    final lostMain = !_heardFromMain && !_mainGone;
    if (lostMain) _resumeWithoutMain(); // ignore: unawaited_futures
    _heardFromMain = false;
    _sendToMain({
      'type': 'aprs_is_liveness_check',
      'now_ms': _clock().millisecondsSinceEpoch,
      // If this turns out to be wrong, the main isolate restores its content.
      'main_gone': _mainGone,
    });

    // Also refreshes the "last beacon: Xm ago" notification text so it stays
    // current while the phone is locked (the main isolate cannot do this
    // because its event loop is throttled when backgrounded). The body is
    // only refreshed when this isolate is actually scheduling beacons —
    // otherwise BSM on the main isolate is authoritative for the body
    // (e.g. "Beaconing off" while only a connection is keeping the FGS up).
    if (!lostMain) _refreshNotification(); // ignore: unawaited_futures
  }

  static ConnectionCredentials _credentials(
    SharedPreferences prefs, {
    String passcode = '',
  }) => ConnectionCredentials(
    callsign: (prefs.getString('user_callsign') ?? '').toUpperCase(),
    ssid: prefs.getInt('user_ssid') ?? 0,
    passcode: passcode,
    isLicensed: StationSettingsService.isLicensedFrom(prefs),
  );

  /// Shows what is true from here: the last beacon while the main isolate is
  /// alive, and also the connection state once it is gone (#158).
  Future<void> _refreshNotification() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final licensed = StationSettingsService.isLicensedFrom(prefs);
    final ts = _lastBeaconTs;
    final String? lastBeacon;
    if (ts == null) {
      lastBeacon = null;
    } else {
      final minutes = (_clock().millisecondsSinceEpoch - ts) ~/ 60000;
      lastBeacon =
          'Last beacon: ${minutes < 1 ? 'just now' : '${minutes}m ago'}';
    }

    if (!_mainGone) {
      if (_beaconTimer == null) return;
      if (!licensed) {
        await _updateNotification(text: 'Receive only');
      } else if (lastBeacon != null) {
        await _updateNotification(text: 'Beaconing · $lastBeacon');
      }
      return;
    }

    // Every connection closed with the main isolate. Beacons can still go out
    // over the APRS-IS fallback in [_transmit].
    final beaconing = _wantsBeaconing && _activeMode != BeaconMode.manual;
    if (beaconing &&
        _credentials(prefs).canUseAprsIs &&
        AprsIsConnection.autoConnectFrom(prefs) &&
        _beaconingEnabled(prefs, ConnectionType.aprsIs)) {
      await _updateNotification(
        title: 'Meridian — Beaconing via APRS-IS',
        text: lastBeacon ?? 'No beacon sent yet',
      );
    } else {
      await _updateNotification(
        title: 'Meridian — Not connected',
        text: beaconing && licensed
            ? 'Beaconing stopped. Open Meridian to resume.'
            : 'Open Meridian to reconnect.',
      );
    }
  }

  @override
  void onReceiveData(Object data) {
    if (data is! Map) return;
    _heardFromMain = true;
    if (_mainGone) _log('the app answers again');
    _mainGone = false;
    _restartTimer?.cancel();
    _restartTimer = null;
    final msg = Map<String, dynamic>.from(data);
    final type = msg['type'] as String?;
    switch (type) {
      case 'start_beaconing':
        if (!_wantsBeaconing) _log('told to beacon');
        _wantsBeaconing = true;
        _scheduleFirstBeacon(msg['last_beacon_ts'] as int? ?? 0);
      case 'stop_beaconing':
        // Set the gate first so any in-flight `_sendBeacon().whenComplete(
        // _scheduleNextBeacon)` re-arm path no-ops on its next prefs callback.
        if (_wantsBeaconing) _log('told to stop beaconing');
        _wantsBeaconing = false;
        _beaconTimer?.cancel();
        _beaconTimer = null;
        _stopSmartPositionStream();
        _smart = null;
        _lastBeaconTs =
            null; // Stop onRepeatEvent updating notification after handoff
      case 'transmit_ack':
        _pendingAcks.remove(msg['id'])?.complete(msg['accepted'] == true);
      case 'transmit_result':
        _pendingResults.remove(msg['id'])?.complete(msg['sent'] == true);
    }
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    _log(isTimeout ? 'service ended by a time limit' : 'service ended');
    _restartTimer?.cancel();
    _beaconTimer?.cancel();
    _bulletinTimer?.cancel();
    await _positionSub?.cancel();
    _positionSub = null;
    await _bgDb?.close();
    _bgDb = null;
  }

  /// Lazily connect to the shared drift database. Cached for the isolate's
  /// lifetime. Returns null (and leaves the cache empty so the next tick
  /// retries) when the main isolate's port isn't registered yet or the
  /// connection throws.
  Future<MeridianDatabase?> _ensureBgDatabase() async {
    if (_bgDb != null) return _bgDb;
    try {
      _bgDb = await lookupBackgroundDatabasePort();
    } catch (e) {
      debugPrint('BG bulletin: drift connect failed: $e');
      _bgDb = null;
    }
    return _bgDb;
  }

  // ---------------------------------------------------------------------------
  // Beacon scheduling
  // ---------------------------------------------------------------------------

  /// Schedules the first beacon to fire at the right time relative to when the
  /// main isolate last beaconed, so there is no gap after the screen locks.
  void _scheduleFirstBeacon(
    int knownTsMs, {
    Duration minDelay = Duration.zero,
  }) {
    _beaconTimer?.cancel();
    _stopSmartPositionStream();
    _smart = null;
    // Seed _lastBeaconTs so onRepeatEvent can start updating the notification
    // text immediately, before the first background beacon fires.
    if (knownTsMs > 0) _lastBeaconTs = knownTsMs;
    SharedPreferences.getInstance().then((prefs) async {
      await prefs.reload();
      // A `stop_beaconing` IPC could have landed while the prefs load was
      // in flight. Re-check before scheduling anything.
      if (!_wantsBeaconing) return;
      _activeMode = _readBeaconMode(prefs);
      // The main isolate doesn't know when this one last beaconed. Without
      // this, every reconnect in the background would send a beacon at once.
      final lastBeaconTsMs = max(
        knownTsMs,
        prefs.getInt(BeaconingService.keyLastBeacon) ?? 0,
      );
      if (lastBeaconTsMs > 0) _lastBeaconTs = lastBeaconTsMs;

      // Manual mode never auto-fires. The user explicitly chose to send only
      // when triggered; the prior background path would auto-fire anyway,
      // which was a separate latent bug — this branch closes it.
      if (_activeMode == BeaconMode.manual) return;

      final intervalS = _resolveInitialIntervalS(prefs);
      final elapsedMs = _clock().millisecondsSinceEpoch - lastBeaconTsMs;
      final elapsedS = elapsedMs ~/ 1000;
      final remainingS = (intervalS - elapsedS).clamp(0, intervalS);
      _beaconTimer = Timer(
        Duration(seconds: max(remainingS, minDelay.inSeconds)),
        _onBeaconTimer,
      );

      if (_activeMode == BeaconMode.smart) {
        final params = _loadSmartParamsFromPrefs(prefs);
        final smart = SmartBeaconScheduler(params: params);
        // Seed the scheduler so the in-flight timer's deadline is visible to
        // onPositionUpdate's only-shorten reschedule check.
        smart.markBeaconSent(
          DateTime.fromMillisecondsSinceEpoch(
            lastBeaconTsMs > 0
                ? lastBeaconTsMs
                : _clock().millisecondsSinceEpoch,
          ),
        );
        smart.seedCurrentTimer(
          startedAt: DateTime.fromMillisecondsSinceEpoch(
            lastBeaconTsMs > 0
                ? lastBeaconTsMs
                : _clock().millisecondsSinceEpoch,
          ),
          intervalS: intervalS,
        );
        _smart = smart;
        await _startSmartPositionStream();
      }
    });
  }

  void _scheduleNextBeacon() {
    // Load-bearing gate against the `whenComplete` race: if `stop_beaconing`
    // landed during `_sendBeacon`, this re-arm path is the one that would
    // otherwise resurrect `_beaconTimer`.
    if (!_wantsBeaconing) return;
    SharedPreferences.getInstance().then((prefs) async {
      await prefs.reload();
      if (!_wantsBeaconing) return;

      if (_activeMode == BeaconMode.manual) return;

      if (_activeMode == BeaconMode.smart && _smart != null) {
        // Hot-reload params so user changes apply on the next cycle without
        // restarting the FGS.
        _smart!.updateParams(_loadSmartParamsFromPrefs(prefs));
        _beaconTimer = Timer(_smart!.intervalAfterBeacon(), _onBeaconTimer);
        return;
      }

      final intervalS = prefs.getInt('beacon_interval_s') ?? 600;
      _beaconTimer = Timer(Duration(seconds: intervalS), _onBeaconTimer);
    });
  }

  void _onBeaconTimer() {
    // whenComplete ensures the next timer is always scheduled, even if _sendBeacon throws.
    _sendBeacon().whenComplete(_scheduleNextBeacon);
  }

  // ---------------------------------------------------------------------------
  // Mode + smart-beaconing helpers
  // ---------------------------------------------------------------------------

  BeaconMode _readBeaconMode(SharedPreferences prefs) {
    final idx = prefs.getInt('beacon_mode') ?? BeaconMode.auto.index;
    if (idx >= 0 && idx < BeaconMode.values.length) {
      return BeaconMode.values[idx];
    }
    return BeaconMode.auto;
  }

  /// Initial interval to use when scheduling the first background beacon.
  /// In smart mode we don't have a speed yet; fall back to slowRate as a
  /// fail-safe upper bound — onPositionUpdate will shorten it once a fix
  /// arrives if the user is moving.
  int _resolveInitialIntervalS(SharedPreferences prefs) {
    if (_activeMode == BeaconMode.smart) {
      return prefs.getInt('smart_slowRateS') ??
          SmartBeaconingParams.defaults.slowRateS;
    }
    return prefs.getInt('beacon_interval_s') ?? 600;
  }

  SmartBeaconingParams _loadSmartParamsFromPrefs(SharedPreferences prefs) {
    final map = <String, dynamic>{};
    for (final key in prefs.getKeys()) {
      if (key.startsWith('smart_')) {
        map[key.substring('smart_'.length)] = prefs.get(key);
      }
    }
    return map.isEmpty
        ? SmartBeaconingParams.defaults
        : SmartBeaconingParams.fromMap(map);
  }

  Future<void> _startSmartPositionStream() async {
    await _positionSub?.cancel();
    _positionSub = null;
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        await _updateNotification(
          text: 'Smart beaconing unavailable — location service off',
        );
        return;
      }
      final permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        await _updateNotification(
          text: 'Smart beaconing unavailable — location permission required',
        );
        return;
      }
      _positionSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.best,
        ),
      ).listen(_onSmartPositionUpdate);
    } catch (_) {
      // Stream couldn't start — fall back to fixed cadence (slowRate timer
      // is already scheduled in _scheduleFirstBeacon / _scheduleNextBeacon).
    }
  }

  void _stopSmartPositionStream() {
    _positionSub?.cancel();
    _positionSub = null;
  }

  void _onSmartPositionUpdate(Position position) {
    if (!_wantsBeaconing) return;
    final smart = _smart;
    if (smart == null || _activeMode != BeaconMode.smart) return;

    final action = smart.onPositionUpdate(position);
    switch (action) {
      case FireNow():
        _beaconTimer?.cancel();
        _beaconTimer = null;
        _onBeaconTimer();
      case Reschedule(:final delay):
        _beaconTimer?.cancel();
        _beaconTimer = Timer(delay, _onBeaconTimer);
      case Keep():
        // No timer change.
        break;
    }
  }

  // ---------------------------------------------------------------------------
  // Beacon transmission
  // ---------------------------------------------------------------------------

  Future<void> _sendBeacon() async {
    final prefs = await SharedPreferences.getInstance();
    // reload() re-reads from Android SharedPreferences so we pick up any
    // setting changes made on the main isolate since the background engine
    // started (interval, callsign, beacon targets, etc.). The Dart-side
    // singleton would otherwise serve a stale cached copy indefinitely.
    await prefs.reload();

    // Defense-in-depth: if `stop_beaconing` IPC landed between
    // `_onBeaconTimer` firing and this point, suppress the actual transmit
    // and the side-effects (`_lastBeaconTs`, `bg_last_beacon_ts`,
    // notification body) so the BG isolate doesn't
    // produce phantom log entries after the user disabled beaconing.
    if (!_wantsBeaconing) return;

    final callsign = (prefs.getString('user_callsign') ?? '').toUpperCase();
    if (callsign.isEmpty) return; // Not configured — skip.

    if (!StationSettingsService.isLicensedFrom(prefs)) return;

    final ssid = prefs.getInt('user_ssid') ?? 0;

    final symbolTable = prefs.getString('user_symbol_table') ?? '/';
    final symbolCode = prefs.getString('user_symbol_code') ?? '>';
    final comment = prefs.getString('user_comment') ?? '';
    final locationSourceIdx = prefs.getInt('user_location_source') ?? 0;

    // Skip the GPS fix when beaconing is off everywhere. Which connections
    // actually transmit is decided by TxService on the main isolate.
    if (!ConnectionType.values.any((t) => _beaconingEnabled(prefs, t))) return;

    double? lat;
    double? lon;

    if (locationSourceIdx == 0) {
      // GPS source.
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.best,
          ),
        ).timeout(const Duration(seconds: 30));
        lat = pos.latitude;
        lon = pos.longitude;
      } catch (_) {
        return; // GPS unavailable — skip beacon, retry next interval.
      }
    } else {
      // Manual position source.
      lat = prefs.getDouble('user_manual_lat');
      lon = prefs.getDouble('user_manual_lon');
      if (lat == null || lon == null) return;
    }

    final line = AprsEncoder.encodePosition(
      callsign: callsign,
      ssid: ssid,
      lat: lat,
      lon: lon,
      symbolTable: symbolTable,
      symbolCode: symbolCode,
      comment: comment,
    );

    final sent = await _transmit(
      prefs,
      {'type': 'transmit_beacon', 'aprs_line': line},
      line: line,
      // Re-check the gate: `stop_beaconing` may land while awaiting the ack.
      allowAprsIsFallback: () =>
          _wantsBeaconing && _beaconingEnabled(prefs, ConnectionType.aprsIs),
    );
    if (!sent) return;

    final tsMs = _clock().millisecondsSinceEpoch;
    _lastBeaconTs = tsMs;

    // Reset the smart scheduler's turn-trigger window so the next sharp turn
    // is measured from this beacon, not from the previous one.
    _smart?.markBeaconSent(DateTime.fromMillisecondsSinceEpoch(tsMs));

    // Persist timestamp to SharedPreferences so the main isolate can sync
    // the BeaconingService timer on resume, even if the IPC message is delayed.
    await prefs.setInt(BeaconingService.keyLastBeacon, tsMs);

    await _refreshNotification();
  }

  static bool _beaconingEnabled(SharedPreferences prefs, ConnectionType type) =>
      prefs.getBool(type.beaconingPrefsKey) ?? true;

  /// Asks the main isolate to transmit [request], falling back to a one-shot
  /// APRS-IS socket when it doesn't answer. Returns whether the packet was
  /// handed to at least one connection without error.
  ///
  /// A "no" from the main isolate is final: nothing suitable is connected, and
  /// opening a socket here would override the user's settings.
  Future<bool> _transmit(
    SharedPreferences prefs,
    Map<String, Object?> request, {
    required String line,
    required bool Function() allowAprsIsFallback,
  }) async {
    final id = _nextRequestId++;
    final ack = Completer<bool>();
    _pendingAcks[id] = ack;
    final result = Completer<bool>();
    _pendingResults[id] = result;
    _sendToMain({
      ...request,
      'id': id,
      'expires_ms': _clock().add(_ackTimeout ~/ 2).millisecondsSinceEpoch,
    });
    try {
      if (!await ack.future.timeout(_ackTimeout)) return false;
      // Once accepted, never fall back: the packet may already be on the air.
      return await result.future.timeout(
        _resultTimeout,
        onTimeout: () => false,
      );
    } on TimeoutException {
      // No ack: the main isolate is gone, and any TNC connection with it.
      await _resumeWithoutMain();
    } finally {
      _pendingAcks.remove(id);
      _pendingResults.remove(id);
    }

    // Re-reads settings each time: they may change during any of the waits.
    Future<bool> permitted() async {
      await prefs.reload();
      final credentials = _credentials(prefs);
      return credentials.canUseAprsIs &&
          AprsIsConnection.autoConnectFrom(prefs) &&
          // The packet must still match the station we would log in as.
          line.startsWith('${credentials.fullAddress}>') &&
          allowAprsIsFallback();
    }

    if (!await permitted()) return false;
    try {
      final server = AprsIsConnection.serverFrom(prefs);
      // Secure storage is process-scoped and the plugin initialises itself per
      // isolate, so this read works from the background.
      final passcode =
          await (_credentialStore ?? FlutterSecureCredentialStore()).read(
            CredentialKey.aprsIsPasscode,
          );
      final credentials = _credentials(prefs, passcode: passcode ?? '');
      await _oneShotSender(
        host: server.host,
        port: server.port,
        loginLine: credentials.aprsIsLoginLine,
        line: line,
        stillAllowed: permitted,
      );
      // TxService logs everything it sends itself, so only this path reports.
      // Delivered if the main isolate was merely stalled; lost if it is gone.
      _sendToMain({'type': 'aprs_is_fallback_sent', 'aprs_line': line});
      return true;
    } catch (e) {
      debugPrint('BG TX: APRS-IS fallback failed: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Bulletin scheduling (v0.17, ADR-057)
  // ---------------------------------------------------------------------------
  //
  // Runs while the foreground service is alive so bulletins keep transmitting
  // after the screen locks. The loop reads `OutgoingBulletin` list from
  // SharedPreferences on every tick (same pattern as beacon settings) and
  // writes back state updates — the main isolate's `BulletinService` holds
  // stale in-memory copies during background phase but re-syncs from prefs
  // on UI refresh / app resume.
  //
  // Transmission goes through `_transmit`, same as beacons.

  void _scheduleNextBulletinTick() {
    _bulletinTimer?.cancel();
    _bulletinTimer = Timer(
      const Duration(seconds: _bulletinTickSeconds),
      _onBulletinTick,
    );
  }

  void _onBulletinTick() {
    _processOutgoingBulletins().whenComplete(_scheduleNextBulletinTick);
  }

  Future<void> _processOutgoingBulletins() async {
    // Connect to the shared drift database. If the main isolate hasn't
    // registered its port yet (startup race), skip this tick and retry.
    final db = await _ensureBgDatabase();
    if (db == null) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final List<OutgoingBulletinRow> outgoing;
    try {
      outgoing = await db.bulletinDao.getAllOutgoing();
    } catch (e) {
      // The cached client connection is likely stale (main isolate recycled
      // its DriftIsolate). Drop it so _ensureBgDatabase() re-opens next tick.
      debugPrint('BG bulletin: read failed, resetting DB handle: $e');
      _bgDb = null;
      return;
    }
    if (outgoing.isEmpty) return;

    final callsign = (prefs.getString('user_callsign') ?? '').toUpperCase();
    if (callsign.isEmpty) return;
    final ssid = prefs.getInt('user_ssid') ?? 0;

    final bulletinPath =
        (prefs.getString('messaging_bulletin_path') ??
                MessagingSettingsService.defaultBulletinPath)
            .split(',')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false);

    final isLicensed = StationSettingsService.isLicensedFrom(prefs);
    final now = _clock();
    for (final ob in outgoing) {
      if (!ob.enabled) continue;

      // Expiry → disable (written straight through to the shared DB so the
      // main isolate's BulletinService watch picks it up — ADR-057/061).
      final expiresAt = ob.expiresAt;
      if (expiresAt != null && now.millisecondsSinceEpoch > expiresAt) {
        await db.bulletinDao.setOutgoingEnabled(ob.id, false);
        continue;
      }

      if (!isLicensed) continue;

      final isOneShot = ob.intervalSeconds == 0;
      if (isOneShot && ob.transmissionCount > 0) continue;

      final lastTx = ob.lastTransmittedAt;
      final shouldTx =
          lastTx == null ||
          now.difference(DateTime.fromMillisecondsSinceEpoch(lastTx)) >=
              Duration(seconds: ob.intervalSeconds);
      if (!shouldTx) continue;

      final line = AprsEncoder.encodeBulletin(
        fromCallsign: callsign,
        fromSsid: ssid,
        addressee: ob.addressee,
        body: ob.body,
      );
      // The main isolate runs the same schedule; only one may send (#124).
      final claim = (
        id: ob.id,
        addressee: ob.addressee,
        body: ob.body,
        lastTransmittedAt: ob.lastTransmittedAt,
        transmissionCount: ob.transmissionCount,
      );
      if (!await db.bulletinDao.claimOutgoing(claim, now)) continue;

      final transmitted = await _transmit(
        prefs,
        {
          'type': 'transmit_bulletin',
          'aprs_line': line,
          'via_rf': ob.viaRf,
          'via_aprs_is': ob.viaAprsIs,
          'digipeater_path': bulletinPath,
        },
        line: line,
        allowAprsIsFallback: () => ob.viaAprsIs,
      );

      if (!transmitted) await db.bulletinDao.releaseOutgoing(claim, now);
    }
  }
}
