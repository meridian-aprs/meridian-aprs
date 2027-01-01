import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/connection/aprs_is_connection.dart';
import '../core/connection/connection_registry.dart';
import '../core/util/clock.dart';
import 'beaconing_service.dart';
import 'meridian_connection_task.dart';
import 'tx_service.dart';

// ---------------------------------------------------------------------------
// ForegroundServiceApi — injectable abstraction for testing
// ---------------------------------------------------------------------------

/// Injectable abstraction over [FlutterForegroundTask] static methods.
abstract interface class ForegroundServiceApi {
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required VoidCallback callback,
  });

  Future<ServiceRequestResult> updateService({
    String? notificationTitle,
    String? notificationText,
  });

  Future<ServiceRequestResult> stopService();

  /// True when the OS reports the foreground service is alive. Used by BSM
  /// to detect cases where Android killed the service (or the user swiped
  /// the notification away) without notifying the main isolate.
  Future<bool> isRunningService();
}

class _DefaultForegroundServiceApi implements ForegroundServiceApi {
  const _DefaultForegroundServiceApi();

  @override
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required VoidCallback callback,
  }) async {
    BackgroundServiceManager._init(await _currentTaskOptions());
    return FlutterForegroundTask.startService(
      serviceId: serviceId,
      notificationTitle: notificationTitle,
      notificationText: notificationText,
      // Without this it uses the launcher icon.
      notificationIcon: const NotificationIcon(
        metaDataName: 'com.meridianaprs.NOTIFICATION_ICON',
      ),
      callback: callback,
    );
  }

  @override
  Future<ServiceRequestResult> updateService({
    String? notificationTitle,
    String? notificationText,
  }) async => FlutterForegroundTask.updateService(
    // The permission may have been granted since the service started.
    foregroundTaskOptions: await _currentTaskOptions(),
    notificationTitle: notificationTitle,
    notificationText: notificationText,
  );

  static Future<ForegroundTaskOptions> _currentTaskOptions() async =>
      foregroundTaskOptions(
        canStartInBackground: await Permission.locationAlways.status.isGranted,
      );

  @override
  Future<ServiceRequestResult> stopService() =>
      FlutterForegroundTask.stopService();

  @override
  Future<bool> isRunningService() => FlutterForegroundTask.isRunningService;
}

/// Options for the foreground service.
///
/// Android refuses to start a `location` service from the background without
/// "Allow all the time", and the app then crashes. So the service only comes
/// back by itself, after a reboot or after Android ended it, when that has been
/// granted.
@visibleForTesting
ForegroundTaskOptions foregroundTaskOptions({
  required bool canStartInBackground,
}) => ForegroundTaskOptions(
  eventAction: ForegroundTaskEventAction.repeat(60000),
  autoRunOnBoot: canStartInBackground,
  allowAutoRestart: canStartInBackground,
  allowWakeLock: true,
  allowWifiLock: true,
);

/// State of the Android foreground service keepalive.
enum BackgroundServiceState {
  /// Service is not running. Normal foreground-app operation.
  stopped,

  /// Permission check or service startup in progress.
  starting,

  /// Foreground service is active; transports are being kept alive.
  running,

  /// Service is running but at least one transport dropped and is reconnecting.
  reconnecting,

  /// Service failed to start (permission denied, startup error, etc.).
  error,
}

/// Manages the Android foreground service that keeps APRS transport connections
/// alive while the app is backgrounded.
///
/// This service is Android-only. On all other platforms every public method
/// is a no-op and [state] remains [BackgroundServiceState.stopped].
///
/// **Architecture:**
/// Listens to [ConnectionRegistry] and [BeaconingService] on the main isolate.
/// Starts/stops the foreground service lifecycle and calls
/// [FlutterForegroundTask.updateService] to push notification content updates.
///
/// **Auto-start/stop:**
/// When [backgroundActivityEnabled] is true (the default), the service starts
/// automatically when beaconing activates in auto or smart mode, and stops
/// when beaconing deactivates.
///
/// **BLE reconnect:**
/// BLE connections self-manage reconnect via [ReconnectableMixin].
///
/// **APRS-IS reconnect:**
/// [AprsIsConnection] retries by itself and reads `reconnecting` meanwhile,
/// which keeps the service up. BSM only tells it when the app is backgrounded,
/// where it retries more slowly (ADR-076).
///
/// **Background TX via IPC:**
/// The background isolate owns beacon/bulletin timing but no connections. It
/// sends `transmit_beacon` / `transmit_bulletin`; BSM hands the line to
/// [TxService], so license, per-connection and server settings apply exactly
/// as in the foreground, and replies with `transmit_ack`, then
/// `transmit_result` (ADR-075).
class BackgroundServiceManager extends ChangeNotifier
    with WidgetsBindingObserver {
  BackgroundServiceManager({
    required ConnectionRegistry registry,
    required BeaconingService beaconing,
    required TxService tx,
    ForegroundServiceApi? taskApi,
    void Function(String line)? onFallbackSent,
    Future<void> Function()? onResumed,
    void Function(Object data)? sendToTask,
    Clock clock = DateTime.now,
  }) : _registry = registry,
       _beaconing = beaconing,
       _tx = tx,
       _taskApi = taskApi ?? const _DefaultForegroundServiceApi(),
       _onFallbackSent = onFallbackSent,
       _onResumed = onResumed,
       _sendToTask = sendToTask ?? FlutterForegroundTask.sendDataToTask,
       _clock = clock {
    _registry.addListener(_onServiceStateChanged);
    _beaconing.addListener(_onServiceStateChanged);
    _tx.addListener(_onServiceStateChanged);
    if (!kIsWeb && Platform.isAndroid) {
      WidgetsBinding.instance.addObserver(this);
      FlutterForegroundTask.addTaskDataCallback(_onTaskData);
      _reclaimBeaconing();
      SharedPreferences.getInstance().then((prefs) {
        _backgroundActivityEnabled = prefs.getBool(_keyBgActivity) ?? true;
        // Not just notifyListeners: a launch-time auto-connect can finish before
        // this object exists, and nothing else would then start the service.
        _onServiceStateChanged();
      });
    }
  }

  final ConnectionRegistry _registry;
  final BeaconingService _beaconing;
  final TxService _tx;
  final ForegroundServiceApi _taskApi;
  final Clock _clock;

  /// Delivers IPC to the background isolate. Injectable for tests.
  final void Function(Object data) _sendToTask;

  /// Invoked when the background isolate reports a packet it sent over its own
  /// APRS-IS fallback socket. Wire this to [StationService.recordOutgoing].
  /// Everything else is logged by [TxService.onSent] with its real transport.
  final void Function(String line)? _onFallbackSent;

  /// Invoked on `AppLifecycleState.resumed` while the foreground service is
  /// running. Wired to [BulletinService.refreshOutgoing] so the main isolate
  /// picks up outgoing-bulletin transmission state the background isolate
  /// wrote to the shared database while the app was backgrounded (ADR-062),
  /// without waiting for the next scheduler tick.
  final Future<void> Function()? _onResumed;

  static const _keyBgActivity = 'bg_activity_enabled';

  BackgroundServiceState _state = BackgroundServiceState.stopped;
  String? _errorMessage;
  Timer? _updateDebounce;

  bool _autoStarted = false;
  bool _needsPermission = false;
  bool _backgroundActivityEnabled = true;

  /// Tracks whether we've sent `start_beaconing` to the background isolate
  /// for the current "in background AND a transport is connected AND
  /// beaconing is active" window. Used to debounce the IPC so listener
  /// churn doesn't spam start/stop messages on every connection-status
  /// flicker.
  bool _bgBeaconSignalled = false;

  // ---------------------------------------------------------------------------
  // Background reconnect tracking
  // ---------------------------------------------------------------------------

  bool _isInBackground = false;

  /// IDs of connections that were active when the app went to background.
  /// BLE connections are excluded — they self-reconnect via [ReconnectableMixin].
  Set<String> _reconnectIds = {};

  /// Per-connection pending reconnect timers. Null entry = not scheduled.
  final Map<String, Timer?> _reconnectTimers = {};

  // Delay between background reconnect attempts. 30 s gives Doze and the
  // radio time to settle between tries — re-attempting too aggressively in
  // the background can flag the app as "abnormal background activity" on
  // OEM firmware (MIUI, OneUI, EMUI) and trigger harder throttling. The
  // foreground reconnect on AppLifecycleState.resumed is unaffected and
  // still fires immediately.
  static const _kReconnectDelay = Duration(seconds: 30);

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  BackgroundServiceState get state => _state;
  String? get errorMessage => _errorMessage;

  bool get isRunning =>
      _state == BackgroundServiceState.running ||
      _state == BackgroundServiceState.reconnecting;

  bool get backgroundActivityEnabled => _backgroundActivityEnabled;
  bool get needsPermission => _needsPermission;

  // ---------------------------------------------------------------------------
  // Static initialisation — call once before runApp()
  // ---------------------------------------------------------------------------

  static void initOptions() {
    if (!Platform.isAndroid) return;
    // Replaced when the service starts.
    _init(foregroundTaskOptions(canStartInBackground: false));
  }

  static void _init(ForegroundTaskOptions options) {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'meridian_connection',
        channelName: 'Connection',
        channelDescription:
            'Keeps APRS connections and beaconing active in the background.',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
      ),
      foregroundTaskOptions: options,
    );
  }

  // ---------------------------------------------------------------------------
  // Settings
  // ---------------------------------------------------------------------------

  Future<void> setBackgroundActivityEnabled(bool v) async {
    if (_backgroundActivityEnabled == v) return;
    _backgroundActivityEnabled = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyBgActivity, v);
    if (!v && _autoStarted && isRunning) {
      await stopService();
    } else if (v &&
        !kIsWeb &&
        Platform.isAndroid &&
        _shouldBeRunning &&
        !isRunning) {
      _maybeAutoStart(); // ignore: unawaited_futures
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // shouldBeRunning / session predicates
  // ---------------------------------------------------------------------------

  /// FGS gate. Reflects user intent: the FGS exists to keep RX alive (and to
  /// host beaconing while backgrounded) for connections the user has
  /// expressed intent to use. Beaconing alone is **not** a reason to keep
  /// the FGS up — without a connected transport there's nowhere for a
  /// beacon to land (the BG isolate also gates beacons on connection
  /// presence; see `_evaluateBgBeaconSignal`).
  bool get _shouldBeRunning =>
      _backgroundActivityEnabled && _registry.all.any(_isSessionActive);

  /// True while a connection is in any active state: connected, connecting,
  /// reconnecting, or waitingForDevice, or while backgrounded and tracked for
  /// reconnect. A foreground `disconnected` status is the user-intent signal
  /// to drop the FGS.
  bool _isSessionActive(MeridianConnection conn) {
    if (!conn.isAvailable) return false;
    final s = conn.status;
    if (s == ConnectionStatus.connected ||
        s == ConnectionStatus.connecting ||
        s == ConnectionStatus.reconnecting ||
        s == ConnectionStatus.waitingForDevice) {
      return true;
    }
    return _isInBackground && _reconnectIds.contains(conn.id);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  Future<bool> requestStartService(BuildContext context) async {
    if (!Platform.isAndroid) return false;
    if (isRunning) return true;

    final wasAutoStartPending = _needsPermission;
    _needsPermission = false;

    _setState(BackgroundServiceState.starting);

    if (!context.mounted) return false;
    final locStatus = await Permission.locationWhenInUse.status;
    if (!locStatus.isGranted) {
      final result = await Permission.locationWhenInUse.request();
      if (!result.isGranted) {
        _errorMessage =
            'Location permission is required to run the background service.';
        _setState(BackgroundServiceState.error);
        return false;
      }
    }

    final needsGpsInBackground =
        _beaconing.isActive && _beaconing.mode != BeaconMode.manual;
    if (needsGpsInBackground) {
      if (!context.mounted) return false;
      final granted = await _requestBackgroundLocationPermission(context);
      if (!granted) {
        _errorMessage =
            'Background location permission is required for beaconing '
            'while the app is in the background.';
        _setState(BackgroundServiceState.error);
        return false;
      }
    }

    if (Platform.isAndroid) {
      await Permission.notification.request();
    }

    if (await _startForegroundService()) {
      _autoStarted = wasAutoStartPending;
      _setState(BackgroundServiceState.running);
      return true;
    }

    _errorMessage = 'Failed to start background service.';
    _setState(BackgroundServiceState.error);
    return false;
  }

  /// The service may have outlived a previous run of the app (swiped away) and
  /// still be beaconing. From here on this isolate does it, or neither does.
  void _reclaimBeaconing() => _sendToTask({'type': 'stop_beaconing'});

  /// Test-only entrypoint; the constructor does this on Android only.
  @visibleForTesting
  void debugReclaimBeaconing() => _reclaimBeaconing();

  Future<void> stopService() async {
    if (!Platform.isAndroid) return;
    // Tell the BG isolate to drop its `_wantsBeaconing` gate before the FGS
    // is torn down. The isolate is about to be destroyed, but explicit
    // signalling keeps state hygiene readable and protects against any
    // future path where stopService doesn't fully tear down the isolate.
    if (_bgBeaconSignalled) {
      _sendToTask({'type': 'stop_beaconing'});
      _bgBeaconSignalled = false;
    }
    await _taskApi.stopService();
    _autoStarted = false;
    _setState(BackgroundServiceState.stopped);
  }

  // ---------------------------------------------------------------------------
  // App lifecycle — background/foreground handoff
  // ---------------------------------------------------------------------------

  /// True once the Flutter engine is being torn down. That happens when Android
  /// closes the activity while the foreground service isn't running; otherwise
  /// the engine stays and everything goes on (ADR-083). Stops the disconnects
  /// caused by
  /// [_handleDetached] from being read as the user's intent, which would tell
  /// the background isolate to stop beaconing.
  bool _detached = false;

  void _handleDetached() {
    _detached = true;
    for (final conn in _registry.all.whereType<AprsIsConnection>()) {
      conn.closeForShutdown();
    }
  }

  @visibleForTesting
  void debugHandleDetached() => _handleDetached();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      if (kIsWeb || !Platform.isAndroid) return;
      if (!isRunning) _handleDetached();
      // Opened behind the lock screen, the app may never have been paused.
      if (isRunning && !_isInBackground) _enterBackground();
      return;
    }
    if (_detached) {
      // The engine was kept after all.
      _detached = false;
      for (final conn in _registry.all.whereType<AprsIsConnection>()) {
        if (conn.autoConnect) {
          conn.connect().ignore();
        }
      }
    }
    // Before the isRunning check: the service may have died in between.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.resumed) {
      for (final conn in _registry.all.whereType<AprsIsConnection>()) {
        conn.setBackgrounded(state == AppLifecycleState.paused);
      }
    }
    if (kIsWeb || !Platform.isAndroid || !isRunning) return;
    switch (state) {
      case AppLifecycleState.paused:
        _enterBackground();

      case AppLifecycleState.resumed:
        _isInBackground = false;

        // Re-read outgoing-bulletin state the background isolate may have
        // mutated in the shared DB while we were paused (ADR-062 / ADR-057).
        _onResumed?.call(); // ignore: unawaited_futures

        // Reconcile BSM state against the OS first. If Android killed the
        // FGS overnight or the user swiped the notification away, _state
        // can still be `running` even though no service exists — every
        // subsequent action (auto-start short-circuit, updateService no-ops)
        // breaks until we resync. Real-time swipe detection isn't reliable
        // across Android versions; resume is the load-bearing recovery hook.
        _reconcileWithOs(); // ignore: unawaited_futures

        // Cancel all pending reconnect timers — foreground handles reconnect.
        for (final id in _reconnectTimers.keys.toList()) {
          _reconnectTimers[id]?.cancel();
          _reconnectTimers[id] = null;
        }

        _sendToTask({'type': 'stop_beaconing'});
        _bgBeaconSignalled = false;
        _resumeBeaconingFromBackground();

        // Reconnect anything that fully dropped while backgrounded. For
        // connections that still report connected, only force a recycle when
        // the FGS-driven liveness check would already have flagged them as
        // stale — otherwise we'd flash "Disconnected" on every resume even
        // though the FGS heartbeat kept the link healthy through the lock
        // period (Issue #76).
        final now = _clock();
        for (final id in _reconnectIds) {
          final conn = _registry.byId(id);
          if (conn == null) continue;
          if (conn.status == ConnectionStatus.disconnected) {
            debugPrint(
              'BackgroundServiceManager: resume — reconnecting disconnected '
              '$id',
            );
            conn.connect(); // ignore: unawaited_futures
          } else if (conn is AprsIsConnection &&
              conn.isConnected &&
              _aprsIsLooksStale(conn, now)) {
            debugPrint(
              'BackgroundServiceManager: resume — recycling stale APRS-IS '
              '($id) lastLineAt=${conn.lastLineAt}',
            );
            conn.recycle(); // ignore: unawaited_futures
          }
        }
        _reconnectIds = {};

      default:
        break;
    }
  }

  /// Hands beaconing over to the background isolate.
  void _enterBackground() {
    _isInBackground = true;
    // Record which non-BLE connections were active so we can reconnect on
    // resume. BLE self-manages reconnect via ReconnectableMixin.
    _reconnectIds = _registry.all
        .where(
          (c) =>
              c.type != ConnectionType.bleTnc &&
              (c.status == ConnectionStatus.connected ||
                  c.status == ConnectionStatus.connecting),
        )
        .map((c) => c.id)
        .toSet();

    if (_beaconing.isActive && _beaconing.mode != BeaconMode.manual) {
      _beaconing.suspendTimerForBackground();
    }
    // Evaluate BG beaconing IPC against the new (backgrounded) state.
    // This sends `start_beaconing` only when both intent (beaconing
    // active) and at least one connected transport are present, and is
    // re-evaluated on every connection-state change while backgrounded.
    _evaluateBgBeaconSignal();
  }

  void _resumeBeaconingFromBackground() {
    if (!_beaconing.isActive) return;
    SharedPreferences.getInstance().then((prefs) async {
      await prefs.reload();
      final bgTsMs = prefs.getInt(BeaconingService.keyLastBeacon);
      final mainTs = _beaconing.lastBeaconAt;
      final DateTime ts;
      if (bgTsMs != null) {
        final bgTs = DateTime.fromMillisecondsSinceEpoch(bgTsMs);
        ts = (mainTs != null && mainTs.isAfter(bgTs)) ? mainTs : bgTs;
      } else {
        ts = mainTs ?? _clock();
      }
      _beaconing.resumeFromBackground(ts);
    });
  }

  // ---------------------------------------------------------------------------
  // IPC — messages from background isolate
  // ---------------------------------------------------------------------------

  void _onTaskData(Object data) {
    if (data is! Map) return;
    final msg = Map<String, dynamic>.from(data);
    switch (msg['type'] as String?) {
      case 'transmit_beacon':
        final aprsLine = msg['aprs_line'] as String?;
        if (aprsLine == null) return;
        // ignore: unawaited_futures
        _handleTransmitRequest(
          msg,
          hasTargets: _tx.beaconTargets.isNotEmpty,
          send: () => _tx.sendBeacon(aprsLine),
        );
      case 'transmit_bulletin':
        final aprsLine = msg['aprs_line'] as String?;
        if (aprsLine == null) return;
        final viaRf = msg['via_rf'] == true;
        final viaAprsIs = msg['via_aprs_is'] == true;
        final pathRaw = msg['digipeater_path'];
        // ignore: unawaited_futures
        _handleTransmitRequest(
          msg,
          hasTargets: _tx
              .bulletinTargets(viaRf: viaRf, viaAprsIs: viaAprsIs)
              .isNotEmpty,
          send: () => _tx.sendBulletin(
            aprsLine,
            viaRf: viaRf,
            viaAprsIs: viaAprsIs,
            rfPath: pathRaw is List
                ? pathRaw.whereType<String>().toList(growable: false)
                : null,
          ),
        );
      case 'aprs_is_fallback_sent':
        final aprsLine = msg['aprs_line'] as String?;
        if (aprsLine != null) _onFallbackSent?.call(aprsLine);
      case 'task_restarted':
        if (_detached) return;
        _sendToTask({'type': 'main_alive'});
        // The new instance doesn't know that it was beaconing.
        _bgBeaconSignalled = false;
        if (_isInBackground && isRunning) _evaluateBgBeaconSignal();
      case 'aprs_is_liveness_check':
        if (_detached) return;
        _sendToTask({'type': 'main_alive'});
        // It took us for gone, replaced the notification, and may have started
        // beaconing by itself.
        if (msg['main_gone'] == true) {
          _bgBeaconSignalled = false;
          if (_isInBackground && isRunning) _evaluateBgBeaconSignal();
          if (!_bgBeaconSignalled) _sendToTask({'type': 'stop_beaconing'});
          _pushNotificationUpdate(); // ignore: unawaited_futures
        }
        _checkAprsIsLiveness();
    }
  }

  /// Answers a background-isolate transmit request, then runs [send] if it was
  /// accepted.
  ///
  /// The ack goes out before transmitting so a slow TNC write can't be
  /// mistaken for a dead main isolate. A request past its deadline is dropped
  /// silently: the background isolate has already given up on this isolate and
  /// may have sent the packet itself. The outcome follows as `transmit_result`.
  Future<void> _handleTransmitRequest(
    Map<String, dynamic> msg, {
    required bool hasTargets,
    required Future<bool> Function() send,
  }) async {
    final expiresMs = msg['expires_ms'] as int? ?? 0;
    if (_clock().millisecondsSinceEpoch >= expiresMs) return;
    _sendToTask({
      'type': 'transmit_ack',
      'id': msg['id'],
      'accepted': hasTargets,
    });
    if (!hasTargets) return;
    var sent = false;
    try {
      sent = await send();
    } finally {
      _sendToTask({'type': 'transmit_result', 'id': msg['id'], 'sent': sent});
    }
  }

  /// Test-only entrypoint for IPC dispatch. Mirrors what
  /// [FlutterForegroundTask.addTaskDataCallback] would deliver in production.
  @visibleForTesting
  void debugDispatchTaskData(Object data) => _onTaskData(data);

  /// Inspect each APRS-IS connection's [AprsIsConnection.lastLineAt] and
  /// recycle any whose last inbound line is older than [_kAprsIsStaleAfter].
  /// Driven by the FGS heartbeat (~60 s cadence) so detection works even when
  /// Android Doze has frozen the in-isolate read watchdog.
  void _checkAprsIsLiveness() {
    final now = _clock();
    for (final conn in _registry.all) {
      if (conn is! AprsIsConnection) continue;
      if (conn.status != ConnectionStatus.connected) continue;
      final last = conn.lastLineAt;
      if (last == null) continue; // Server hasn't spoken yet — give it time.
      if (now.difference(last) >= _kAprsIsStaleAfter) {
        debugPrint(
          'BackgroundServiceManager: APRS-IS liveness check tripped on '
          '${conn.id} — lastLineAt=$last, now=$now. Recycling.',
        );
        conn.recycle(); // ignore: unawaited_futures
      }
    }
  }

  /// Maximum tolerated silence on an APRS-IS connection before the FGS
  /// heartbeat forces a recycle. Sized to comfortably exceed the typical
  /// server keepalive comment cadence (~20 s on aprsc / javAPRSSrvr) plus
  /// some Doze slack on the heartbeat itself (Issue #76).
  static const _kAprsIsStaleAfter = Duration(seconds: 150);

  /// True when the APRS-IS feed looks too stale to trust on resume. Mirrors
  /// the staleness threshold used by [_checkAprsIsLiveness] so the resume
  /// path and the heartbeat path agree on what "wedged" means.
  bool _aprsIsLooksStale(AprsIsConnection conn, DateTime now) {
    final last = conn.lastLineAt;
    if (last == null) return true;
    return now.difference(last) >= _kAprsIsStaleAfter;
  }

  // ---------------------------------------------------------------------------
  // Auto-start / auto-stop
  // ---------------------------------------------------------------------------

  /// Resyncs `_state` against the OS's view of the foreground service.
  ///
  /// Android can terminate the FGS without notifying the main isolate (Doze,
  /// memory pressure, OEM throttling), and on Android 14+ swiping the
  /// notification stops the service the same way. When that happens, BSM's
  /// in-memory state stays `running`, which:
  ///   - Short-circuits `_maybeAutoStart()` so no auto-restart happens.
  ///   - Makes `_pushNotificationUpdate()` call `updateService` on a dead
  ///     service (silent no-op).
  ///
  /// Callers gate this on `isRunning == true` to avoid polling the OS on
  /// every listener tick. When the OS reports the service is gone, we
  /// transition to `stopped` and let the normal auto-start path recreate
  /// everything from scratch — including the notification.
  Future<void> _reconcileWithOs() async {
    if (!isRunning) return;
    final running = await _taskApi.isRunningService();
    if (running) return;
    debugPrint(
      'BackgroundServiceManager: OS reports FGS not running while _state='
      '$_state — resyncing to stopped and re-attempting auto-start.',
    );
    _autoStarted = false;
    _setState(BackgroundServiceState.stopped);
    if (_shouldBeRunning) {
      _maybeAutoStart(); // ignore: unawaited_futures
    }
  }

  /// Test-only entrypoint for the OS-reconciliation path. The production
  /// callers are platform-guarded (`Platform.isAndroid`), so unit tests on
  /// Linux can't reach `_reconcileWithOs` through them.
  @visibleForTesting
  Future<void> debugReconcileWithOs() => _reconcileWithOs();

  Future<bool>? _startInFlight;

  /// Starts the foreground service, or joins a start already in progress.
  /// Returns whether the service is up.
  ///
  /// Listener churn while connecting calls this several times within a few
  /// milliseconds, and the plugin fails any start that finds the service
  /// already running. Treating that as an error would leave BSM believing a
  /// live service is dead, which disables background beaconing, background
  /// reconnect and notification updates.
  Future<bool> _startForegroundService() => _startInFlight ??=
      _doStartForegroundService().whenComplete(() => _startInFlight = null);

  Future<bool> _doStartForegroundService() async {
    final result = await _taskApi.startService(
      serviceId: 1701,
      notificationTitle: _buildTitle(),
      notificationText: _buildBody(),
      callback: startMeridianConnectionTask,
    );
    if (result is ServiceRequestFailure) {
      debugPrint('BackgroundServiceManager: start failed: ${result.error}');
      return _taskApi.isRunningService();
    }
    return true;
  }

  /// Test-only entrypoint; the production callers are Android-only.
  @visibleForTesting
  Future<bool> debugStartForegroundService() => _startForegroundService();

  Future<void> _maybeAutoStart() async {
    if (!Platform.isAndroid) return;
    if (isRunning || !_backgroundActivityEnabled) return;
    if (!_shouldBeRunning) return;

    final locStatus = await Permission.locationWhenInUse.status;
    if (!locStatus.isGranted) {
      _needsPermission = true;
      notifyListeners();
      return;
    }

    final needsGpsInBackground =
        _beaconing.isActive && _beaconing.mode != BeaconMode.manual;
    if (needsGpsInBackground) {
      final status = await Permission.locationAlways.status;
      if (!status.isGranted) {
        _needsPermission = true;
        notifyListeners();
        return;
      }
    }

    // Foreground service requires notification permission on Android 13+.
    // Onboarding / Settings handles requesting it — don't auto-request here.
    final notifStatus = await Permission.notification.status;
    if (!notifStatus.isGranted) return;

    if (await _startForegroundService()) {
      _autoStarted = true;
      _needsPermission = false;
      _setState(BackgroundServiceState.running);
      await _pushNotificationUpdate();
    } else {
      _errorMessage = 'Failed to start background service.';
      _setState(BackgroundServiceState.error);
    }
  }

  // ---------------------------------------------------------------------------
  // Internal state tracking
  // ---------------------------------------------------------------------------

  void _onServiceStateChanged() {
    if (_detached) return;
    // Defense-in-depth desync check: registry/beaconing events fire often,
    // so guard the OS poll behind the cheap `isRunning` check — we only
    // care about the case where BSM thinks the FGS is alive. The main
    // recovery hook is on `AppLifecycleState.resumed`; this catches events
    // that arrive before the next resume.
    if (!kIsWeb && Platform.isAndroid && isRunning) {
      _reconcileWithOs(); // ignore: unawaited_futures
    }

    if (isRunning) {
      final anyIssue = _registry.all.any((c) {
        if (!c.isAvailable) return false;
        final s = c.status;
        if (s == ConnectionStatus.reconnecting ||
            s == ConnectionStatus.waitingForDevice) {
          return true;
        }
        if (_isInBackground &&
            _reconnectIds.contains(c.id) &&
            s == ConnectionStatus.disconnected) {
          return true;
        }
        return false;
      });
      final next = anyIssue
          ? BackgroundServiceState.reconnecting
          : BackgroundServiceState.running;
      if (next != _state) _setState(next);
    }

    if (!kIsWeb && Platform.isAndroid) {
      if (_shouldBeRunning && !isRunning) {
        _maybeAutoStart(); // ignore: unawaited_futures
      } else if (!_shouldBeRunning && _autoStarted && isRunning) {
        stopService(); // ignore: unawaited_futures
      }
    }

    if (_isInBackground && isRunning) {
      _maybeReconnectInBackground();
    }

    // While backgrounded, decide whether the BG isolate should be beaconing.
    // The dual-gate design requires both intent (beaconing active, non-
    // manual) and a connected transport. Re-evaluated on every registry/
    // beaconing change so a transport drop mid-BG cleanly suspends BG
    // beaconing and a recovery resumes it.
    if (_isInBackground && isRunning) {
      _evaluateBgBeaconSignal();
    }

    _updateDebounce?.cancel();
    if (isRunning) {
      _updateDebounce = Timer(
        const Duration(milliseconds: 500),
        _pushNotificationUpdate,
      );
    }

    notifyListeners();
  }

  /// Sends `start_beaconing` / `stop_beaconing` IPC to the background isolate
  /// based on the dual-gate predicate: BG beaconing runs only when the user
  /// has beaconing active (auto/smart) AND at least one transport is
  /// currently connected. `_bgBeaconSignalled` debounces so we don't spam
  /// the IPC channel on every connection-status flicker.
  ///
  /// Caller is responsible for ensuring `_isInBackground == true && isRunning`
  /// before invoking — this method assumes the FGS is alive and the main
  /// isolate is suspended.
  void _evaluateBgBeaconSignal() {
    if (kIsWeb || !Platform.isAndroid) return;
    final shouldBeacon =
        _registry.connected.isNotEmpty &&
        _beaconing.isActive &&
        _beaconing.mode != BeaconMode.manual;

    if (shouldBeacon && !_bgBeaconSignalled) {
      _sendToTask({
        'type': 'start_beaconing',
        'last_beacon_ts': _beaconing.lastBeaconAt?.millisecondsSinceEpoch ?? 0,
      });
      _bgBeaconSignalled = true;
    } else if (!shouldBeacon && _bgBeaconSignalled) {
      _sendToTask({'type': 'stop_beaconing'});
      _bgBeaconSignalled = false;
    }
  }

  /// Test-only entrypoint mirroring the BG-beacon evaluator. Production
  /// callers are guarded by `_isInBackground && isRunning && Platform.is
  /// Android`; tests on Linux can reach the underlying gate logic this way.
  @visibleForTesting
  void debugEvaluateBgBeaconSignal() => _evaluateBgBeaconSignal();

  @visibleForTesting
  bool get debugBgBeaconSignalled => _bgBeaconSignalled;

  void _maybeReconnectInBackground() {
    for (final id in _reconnectIds) {
      if (_reconnectTimers[id] != null) continue;
      final conn = _registry.byId(id);
      if (conn == null || conn.status != ConnectionStatus.disconnected) {
        continue;
      }

      _reconnectTimers[id] = Timer(_kReconnectDelay, () {
        _reconnectTimers[id] = null;
        final c = _registry.byId(id);
        if (_isInBackground &&
            _reconnectIds.contains(id) &&
            c != null &&
            c.status == ConnectionStatus.disconnected) {
          c.connect(); // ignore: unawaited_futures
        }
      });
    }
  }

  Future<void> _pushNotificationUpdate() async {
    if (!isRunning) return;
    await _taskApi.updateService(
      notificationTitle: _buildTitle(),
      notificationText: _buildBody(),
    );
  }

  void _setState(BackgroundServiceState s) {
    _state = s;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Notification content builders
  // ---------------------------------------------------------------------------

  @visibleForTesting
  String buildTitleForTest() => _buildTitle();

  @visibleForTesting
  String buildBodyForTest() => _buildBody();

  @visibleForTesting
  void setStateForTest(BackgroundServiceState s) => _setState(s);

  String _buildTitle() {
    if (_state == BackgroundServiceState.reconnecting) {
      final bleWaiting = _registry.all.any(
        (c) =>
            c.type == ConnectionType.bleTnc &&
            c.status == ConnectionStatus.waitingForDevice,
      );
      if (bleWaiting) return 'Meridian — Searching for TNC\u2026';
      return 'Meridian — Reconnecting\u2026';
    }
    final connected = _registry.connected;
    final hasTnc = connected.any(
      (c) =>
          c.type == ConnectionType.bleTnc ||
          c.type == ConnectionType.serialTnc ||
          c.type == ConnectionType.classicBtTnc,
    );
    final hasAprsIs = connected.any((c) => c.type == ConnectionType.aprsIs);
    if (hasTnc && hasAprsIs) return 'Meridian — TNC + APRS-IS';
    if (hasTnc) return 'Meridian — TNC connected';
    if (hasAprsIs) return 'Meridian — APRS-IS connected';
    return 'Meridian — Connected';
  }

  String _buildBody() {
    if (!_tx.isLicensed) return 'Receive only';
    final beaconPart = _buildBeaconPart();
    final agoPart = _beaconing.lastBeaconAgo;
    if (agoPart != null && _beaconing.isActive) {
      return '$beaconPart · Last beacon: $agoPart';
    }
    return beaconPart;
  }

  String _buildBeaconPart() {
    if (!_beaconing.isActive) return 'Beaconing off';
    return switch (_beaconing.mode) {
      BeaconMode.auto =>
        'Auto beacon every ${_formatInterval(_beaconing.autoIntervalS)}',
      BeaconMode.smart => 'SmartBeaconing\u2122 active',
      BeaconMode.manual => 'Manual mode',
    };
  }

  String _formatInterval(int seconds) {
    if (seconds < 60) return '${seconds}s';
    final minutes = seconds ~/ 60;
    return '${minutes}m';
  }

  // ---------------------------------------------------------------------------
  // Permission helper
  // ---------------------------------------------------------------------------

  Future<bool> _requestBackgroundLocationPermission(
    BuildContext context,
  ) async {
    final current = await Permission.locationAlways.status;
    if (current.isGranted) return true;
    if (!context.mounted) return false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Background location needed'),
        content: const Text(
          'To beacon your position while Meridian is in the background, '
          'tap Continue and select "Allow all the time" on the next screen.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;

    final result = await Permission.locationAlways.request();
    return result.isGranted;
  }

  // ---------------------------------------------------------------------------
  // Dispose
  // ---------------------------------------------------------------------------

  @override
  void dispose() {
    _registry.removeListener(_onServiceStateChanged);
    _beaconing.removeListener(_onServiceStateChanged);
    _tx.removeListener(_onServiceStateChanged);
    _updateDebounce?.cancel();
    for (final timer in _reconnectTimers.values) {
      timer?.cancel();
    }
    _reconnectTimers.clear();
    if (!kIsWeb && Platform.isAndroid) {
      WidgetsBinding.instance.removeObserver(this);
      FlutterForegroundTask.removeTaskDataCallback(_onTaskData);
    }
    super.dispose();
  }
}
