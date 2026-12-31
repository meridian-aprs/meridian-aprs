import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';

import '../../config/app_version.dart';
import '../transport/aprs_is_transport.dart';
import '../util/clock.dart';
import 'aprs_is_filter_builder.dart';
import 'aprs_is_filter_config.dart';
import 'connection_credentials.dart';
import 'lat_lng_box.dart';
import 'meridian_connection.dart';
import 'receive_only_login.dart';

/// APRS-IS connection over TCP (or WebSocket proxy on web — see ADR-004).
///
/// Wraps [AprsIsTransport] and exposes it through the [MeridianConnection]
/// interface. Beaconing is enabled by default and persisted to
/// SharedPreferences under the key `beacon_enabled_aprs_is`.
///
/// When [ConnectionCredentials.isLicensed] is false, the APRS-IS login line
/// is substituted with a made-up name and passcode `-1` on every [connect]
/// call — see [ReceiveOnlyLogin].
///
/// While the user wants the connection ([autoConnect]), any drop or failed
/// attempt is retried with backoff until it succeeds or [disconnect] is called,
/// and [status] reads [ConnectionStatus.reconnecting] throughout — ADR-076.
class AprsIsConnection extends MeridianConnection {
  AprsIsConnection(
    this._transport, {
    ConnectionCredentials? credentials,
    Clock clock = DateTime.now,
  }) : _credentials = credentials,
       _clock = clock {
    // Mirror every transport state change into a ChangeNotifier notification so
    // that ConnectionRegistry (and all UI widgets watching it) rebuild whenever
    // the socket connects, disconnects, or drops unexpectedly.
    _stateSub = _transport.connectionState.listen(_onTransportState);
    _loginSub = _transport.lines.listen(_onLine);
  }

  final AprsIsTransport _transport;
  final Clock _clock;
  ConnectionCredentials? _credentials;
  StreamSubscription<ConnectionStatus>? _stateSub;
  StreamSubscription<String>? _loginSub;

  static final _kBeaconingKey = ConnectionType.aprsIs.beaconingPrefsKey;
  static const _kAutoConnectKey = 'aprs_is_auto_connect';
  static const _kServerOverrideKey = 'aprs_is_server_override';

  /// Whether the user last chose to have APRS-IS connected, read directly from
  /// [prefs] for callers without an [AprsIsConnection] (background isolate).
  static bool autoConnectFrom(SharedPreferences prefs) =>
      prefs.getBool(_kAutoConnectKey) ?? false;

  /// The configured server, read directly from [prefs]. Falls back to the
  /// default when there is no override or it is malformed.
  static ({String host, int port}) serverFrom(SharedPreferences prefs) =>
      _parseServer(prefs.getString(_kServerOverrideKey)) ??
      (host: _defaultHost, port: _defaultPort);

  static ({String host, int port})? _parseServer(String? override) {
    if (override == null) return null;
    final colon = override.lastIndexOf(':');
    if (colon <= 0) return null;
    final port = int.tryParse(override.substring(colon + 1));
    if (port == null) return null;
    return (host: override.substring(0, colon), port: port);
  }

  static const _defaultHost = 'rotate.aprs2.net';
  static const _defaultPort = 14580;

  bool _beaconingEnabled = true;
  bool _autoConnect = false;

  /// Active server-side filter configuration. Defaults to [AprsIsFilterConfig
  /// .defaultConfig] (Regional — the v0.12-equivalent values) so callers that
  /// don't set a config explicitly still get the old behaviour.
  AprsIsFilterConfig _filterConfig = AprsIsFilterConfig.defaultConfig;

  /// Most recent viewport box sent through [updateFilter]. Null until the
  /// first viewport update fires. Used by [onSubscriptionsChanged] so a
  /// subscription change can rebuild and re-send the filter without waiting
  /// for the next map move.
  LatLngBox? _lastBox;

  /// Latest named-bulletin-group names to include in the filter. Pushed in
  /// by [ConnectionRegistry.loadAllSettings] + a listener on
  /// [BulletinSubscriptionService] (v0.17 PR 5, ADR-058).
  List<String> _namedBulletinGroups = const [];

  /// Enabled message groups as `g/` patterns, see [onMessageGroupsChanged].
  List<String> _messageGroups = const [];

  /// Where the map will open; centres the filter until a viewport is known.
  ({double lat, double lon})? _defaultCenter;

  /// Current filter config used by [updateFilter] and [defaultFilterLine].
  AprsIsFilterConfig get filterConfig => _filterConfig;

  /// Replace the active filter configuration. Does not send anything to the
  /// server on its own — the next [updateFilter] call will compose a new
  /// `#filter a/` line using these values.
  void setFilterConfig(AprsIsFilterConfig config) {
    _filterConfig = config;
  }

  /// Whether the user last chose to have this connection active.
  /// Seeded from SharedPreferences in [loadPersistedSettings]; defaults false
  /// so the connection is opt-in on first launch.
  bool get autoConnect => _autoConnect;

  // ---------------------------------------------------------------------------
  // MeridianConnection — identity
  // ---------------------------------------------------------------------------

  @override
  String get id => 'aprs_is';

  @override
  String get displayName => 'APRS-IS';

  @override
  ConnectionType get type => ConnectionType.aprsIs;

  @override
  bool get isAvailable => !kIsWeb;

  // ---------------------------------------------------------------------------
  // MeridianConnection — state
  // ---------------------------------------------------------------------------

  @override
  ConnectionStatus get status => _present(_transport.currentStatus);

  @override
  Stream<ConnectionStatus> get connectionState =>
      _transport.connectionState.map(_present);

  @override
  bool get isConnected =>
      _transport.currentStatus == ConnectionStatus.connected;

  /// The server's answer to our login on this connection: whether it accepted
  /// the passcode. Null until it answers.
  bool? get isLoginVerified => _loginVerified;
  bool? _loginVerified;

  /// An unverified login can only receive; the server silently drops the rest.
  /// Unlicensed users log in that way on purpose (ADR-045).
  @override
  bool get isTxRejected =>
      isConnected &&
      _loginVerified == false &&
      (_credentials?.isLicensed ?? false);

  @override
  bool get isLoginRefused => _loginRefused;
  bool _loginRefused = false;

  static final _logresp = RegExp(r'^# logresp \S+ (verified|unverified)\b');

  /// `# Login by user not allowed` and `# Invalid username format, not allowed`.
  static final _refusal = RegExp(
    r'^# (login by|invalid username)\b.*\bnot allowed\b',
    caseSensitive: false,
  );

  void _onLine(String line) {
    if (_loginVerified == null && _refusal.hasMatch(line)) {
      debugPrint('AprsIsConnection: login refused: $line');
      _loginRefused = true;
      // The server keeps the connection open but sends nothing. Servers differ
      // in whom they refuse, and the next attempt usually reaches another.
      _transport.forceReset(); // ignore: unawaited_futures
      notifyListeners();
      return;
    }
    final verified = _logresp.firstMatch(line)?.group(1);
    if (verified == null) return;
    _loginVerified = verified == 'verified';
    _loginRefused = false;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // MeridianConnection — beaconing
  // ---------------------------------------------------------------------------

  @override
  bool get beaconingEnabled => _beaconingEnabled;

  @override
  Future<void> setBeaconingEnabled(bool enabled) async {
    if (_beaconingEnabled == enabled) return;
    _beaconingEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kBeaconingKey, enabled);
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // MeridianConnection — data I/O
  // ---------------------------------------------------------------------------

  @override
  Stream<String> get lines => _transport.lines;

  @override
  Future<void> sendLine(String aprsLine, {List<String>? digipeaterPath}) async {
    // digipeaterPath is ignored — APRS-IS has no concept of a digipeater path.
    // The transport silently drops writes with no socket, so check here.
    if (!isConnected) throw StateError('APRS-IS is not connected');
    _transport.sendLine('$aprsLine\r\n');
  }

  // ---------------------------------------------------------------------------
  // MeridianConnection — lifecycle
  // ---------------------------------------------------------------------------

  @override
  Future<void> connect() async {
    _suspended = false;
    if (!await _open()) return;
    _autoConnect = true;
    SharedPreferences.getInstance().then(
      (p) => p.setBool(_kAutoConnectKey, true),
    );
    // Re-apply the last known viewport filter so a fresh connection (manual
    // reconnect, watchdog recycle, resume) immediately starts receiving the
    // correct slice of the feed instead of waiting for the next map pan.
    // updateFilter is a sendLine call — safe to invoke right after connect.
    final box = _lastBox;
    if (box != null) updateFilter(box);
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Automatic reconnect (ADR-076)
  // ---------------------------------------------------------------------------

  static const _kFirstRetryDelay = Duration(seconds: 2);
  static const _kMaxRetryDelay = Duration(seconds: 30);

  /// Waiting won't help much if every server refuses us, so don't pester them.
  static const _kMaxRefusedRetryDelay = Duration(minutes: 5);

  /// A session shorter than this doesn't reset the backoff, so a server that
  /// accepts and then drops us is not hammered every two seconds.
  static const _kStableAfter = Duration(seconds: 30);

  /// True from an unwanted drop until the connection is back or given up.
  bool _recovering = false;
  bool _backgrounded = false;
  bool _suspended = false;
  bool _disposed = false;
  int _retryAttempt = 0;
  Timer? _retryTimer;
  DateTime? _connectedAt;

  /// Identifies the latest attempt; an older one finishing late is ignored.
  int _openId = 0;
  bool _opening = false;

  ConnectionStatus _present(ConnectionStatus s) =>
      _recovering && s != ConnectionStatus.connected
      ? ConnectionStatus.reconnecting
      : s;

  /// Makes one connection attempt. Returns false if [disconnect] or a newer
  /// attempt overtook it. Schedules a retry before rethrowing a failure.
  Future<bool> _open() async {
    final id = ++_openId;
    _opening = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    _applyCredentialsToTransport();
    try {
      await _transport.connect();
    } catch (_) {
      if (id != _openId) return false;
      _opening = false;
      _scheduleRetry();
      rethrow;
    }
    if (id != _openId) return false;
    _opening = false;
    return true;
  }

  void _onTransportState(ConnectionStatus s) {
    if (s != ConnectionStatus.connected) _loginVerified = null;
    if (s == ConnectionStatus.connected) {
      _recovering = false;
      _connectedAt = _clock();
    } else if (s == ConnectionStatus.disconnected &&
        _transport.currentStatus == ConnectionStatus.disconnected) {
      _scheduleRetry();
    }
    notifyListeners();
  }

  void _scheduleRetry() {
    _recovering = _autoConnect && !_suspended && !_disposed;
    if (!_recovering || _opening || _retryTimer != null) return;

    final since = _connectedAt;
    _connectedAt = null;
    if (since != null && _clock().difference(since) >= _kStableAfter) {
      _retryAttempt = 0;
    }
    final maxDelay = _loginRefused ? _kMaxRefusedRetryDelay : _kMaxRetryDelay;
    var delay = _kFirstRetryDelay * (1 << _retryAttempt.clamp(0, 8));
    if (_backgrounded || delay > maxDelay) delay = maxDelay;
    _retryAttempt++;
    debugPrint('AprsIsConnection: retrying in ${delay.inSeconds}s');
    _retryTimer = Timer(delay, _retry);
  }

  Future<void> _retry() async {
    _retryTimer = null;
    try {
      await _open();
    } catch (e) {
      debugPrint('AprsIsConnection: reconnect failed: $e');
    }
  }

  void _stopRetrying() {
    _openId++;
    _opening = false;
    _recovering = false;
    _retryAttempt = 0;
    _connectedAt = null;
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// Slows retries to one per [_kMaxRetryDelay] while the app is in the
  /// background, where frequent attempts draw OS throttling. Returning to the
  /// foreground retries at once.
  void setBackgrounded(bool backgrounded) {
    if (_backgrounded == backgrounded) return;
    _backgrounded = backgrounded;
    if (!backgrounded && _retryTimer != null) {
      _retryTimer!.cancel();
      _retryAttempt = 0;
      _retry(); // ignore: unawaited_futures
    }
  }

  @override
  Future<void> disconnect() async {
    // Before the socket closes, so the drop isn't taken for an unwanted one.
    _autoConnect = false;
    _loginRefused = false;
    _stopRetrying();
    SharedPreferences.getInstance().then(
      (p) => p.setBool(_kAutoConnectKey, false),
    );
    await _transport.disconnect();
    notifyListeners();
  }

  /// Recycle the socket without flipping the user-facing auto-connect intent.
  /// Used by background watchdogs (Issue #76) that have detected the socket
  /// is wedged but the user has not asked to disconnect.
  @override
  Future<void> recycle() async {
    final id = _openId;
    await _transport.forceReset();
    if (id != _openId) return; // Disconnected or reconnected meanwhile.
    try {
      if (!await _open()) return;
    } catch (e) {
      if (!_recovering) rethrow;
      debugPrint('AprsIsConnection: recycle failed, will retry: $e');
    }
    notifyListeners();
  }

  /// Drop the socket because the hosting isolate is about to be destroyed.
  ///
  /// The process outlives the isolate when the Android foreground service is
  /// running, and would otherwise keep an unread, logged-in socket open. Leaves
  /// auto-connect alone, but stops retrying until the next [connect]. The
  /// socket is destroyed synchronously.
  void closeForShutdown() {
    _suspended = true;
    _stopRetrying();
    _transport.forceReset(); // ignore: unawaited_futures
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _stopRetrying();
    await _stateSub?.cancel();
    await _loginSub?.cancel();
    await _transport.dispose();
    super.dispose();
  }

  /// Wall-clock timestamp of the most recently received line on the underlying
  /// transport, or null if nothing has arrived yet. Exposed so the foreground
  /// service heartbeat can detect staleness without inspecting the transport
  /// directly.
  DateTime? get lastLineAt => _transport.lastLineAt;

  @override
  Future<void> loadPersistedSettings() async {
    final prefs = await SharedPreferences.getInstance();
    _beaconingEnabled = prefs.getBool(_kBeaconingKey) ?? true;
    _autoConnect = prefs.getBool(_kAutoConnectKey) ?? false;
    _receiveOnlyName = await ReceiveOnlyLogin.load(prefs, _receiveOnlyName);
    final override = prefs.getString(_kServerOverrideKey);
    if (override != null && override.isNotEmpty) {
      _applyServerOverride(override);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // APRS-IS specific API
  // ---------------------------------------------------------------------------

  /// Currently-held credentials snapshot, or null if none has been set yet.
  ConnectionCredentials? get credentials => _credentials;

  /// Replace the credentials used on the next [connect] call.
  ///
  /// Safe to call while disconnected. Has no effect on an active connection —
  /// reconnect to apply the new credentials. Also applies the resulting login
  /// line to the underlying transport immediately so that later inspection or
  /// reconnect paths see a consistent value.
  ///
  /// When [ConnectionCredentials.isLicensed] is false, the login line is
  /// overridden with the receive-only form — see [ReceiveOnlyLogin].
  void setCredentials(ConnectionCredentials credentials, {String? filterLine}) {
    final callsignChanged = _credentials?.callsign != credentials.callsign;
    _credentials = credentials;
    _applyCredentialsToTransport(filterLine: filterLine);
    if (callsignChanged && filterLine == null) _refreshFilter();
  }

  /// Update only the APRS-IS server-side filter line.
  ///
  /// Unlike [setCredentials], this does not touch the login line; safe to call
  /// while connected and the next `#filter` sent via [updateFilter] will
  /// continue to honour it.
  void updateFilterLine(String filterLine) {
    _transport.setFilterLine(filterLine);
  }

  // ---------------------------------------------------------------------------
  // License-mode override
  // ---------------------------------------------------------------------------

  /// Replaced by the saved one in [loadPersistedSettings].
  String _receiveOnlyName = ReceiveOnlyLogin.create();

  /// Computes the login line the transport should carry given the current
  /// credentials and licensed state. Returns the receive-only line whenever
  /// there is no callsign or the user is unlicensed (ADR-085).
  String _effectiveLoginLine() {
    final creds = _credentials;
    if (creds == null || !creds.isLicensed || creds.callsign.isEmpty) {
      return 'user $_receiveOnlyName pass -1 '
          'vers meridian-aprs $kAppVersion\r\n';
    }
    return creds.aprsIsLoginLine;
  }

  /// Pushes the current effective login (and optional filter) into the
  /// underlying transport. Invoked on [connect] and whenever credentials
  /// change so the licensed-state override always takes effect before the
  /// next connection attempt.
  ///
  /// Deliberately leaves the transport's filter line alone unless [filterLine]
  /// is non-null — credential refreshes must not erase the persistent filter
  /// (Issue #84). Pass an explicit [filterLine] to update both at once.
  void _applyCredentialsToTransport({String? filterLine}) {
    _transport.updateLoginLine(_effectiveLoginLine());
    if (filterLine != null) {
      _transport.setFilterLine(filterLine);
    }
  }

  /// The currently active server displayed as "host:port".
  String get serverDisplay => '${_transport.host}:${_transport.port}';

  /// Whether a non-default server override is active.
  bool get hasServerOverride =>
      _transport.host != _defaultHost || _transport.port != _defaultPort;

  /// Persist and apply a server override ("host:port"), or clear it when null.
  ///
  /// Takes effect on the next [connect] call. Does not automatically reconnect.
  Future<void> setServerOverride(String? override) async {
    final prefs = await SharedPreferences.getInstance();
    if (override == null || override.isEmpty) {
      await prefs.remove(_kServerOverrideKey);
      _transport.updateServer(host: _defaultHost, port: _defaultPort);
    } else {
      _applyServerOverride(override);
      await prefs.setString(_kServerOverrideKey, override);
    }
    notifyListeners();
  }

  void _applyServerOverride(String override) {
    final server = _parseServer(override);
    if (server == null) return;
    _transport.updateServer(host: server.host, port: server.port);
  }

  /// Send a `#filter` command composed from the current viewport, active
  /// [AprsIsFilterConfig], and the operator's subscribed named-bulletin
  /// groups.
  ///
  /// Delegates to [AprsIsFilterBuilder] for the actual string composition
  /// so the filter shape is testable in isolation (ADR-058). No-op if the
  /// transport is not connected.
  void updateFilter(LatLngBox box, {AprsIsFilterConfig? config}) {
    final cfg = config ?? _filterConfig;
    _lastBox = box;
    final line = AprsIsFilterBuilder.buildFilterLine(
      box: box,
      config: cfg,
      namedBulletinGroups: _namedBulletinGroups,
      callsign: _credentials?.callsign ?? '',
      messageGroups: _messageGroups,
    );
    // Stash the line on the transport so a subsequent reconnect/recycle
    // re-applies the same viewport filter without waiting for the next pan
    // (Issue #84). Also send it live for the current connection.
    _transport.setFilterLine(line);
    _transport.sendLine(line);
  }

  /// Centre the filter here until the first viewport is known.
  void setDefaultCenter(double lat, double lon) {
    _defaultCenter = (lat: lat, lon: lon);
    _refreshFilter();
  }

  /// Rebuild the filter after something other than the viewport changed, for
  /// the next connect and, if connected, right away.
  void _refreshFilter() {
    final box = _lastBox;
    if (box != null) {
      updateFilter(box);
      return;
    }
    final center = _defaultCenter;
    if (center == null) return;
    final line = defaultFilterLine(
      center.lat,
      center.lon,
      namedBulletinGroups: _namedBulletinGroups,
      callsign: _credentials?.callsign ?? '',
      messageGroups: _messageGroups,
    );
    _transport.setFilterLine(line);
    if (isConnected) _transport.sendLine(line);
  }

  /// Replace the message groups whose traffic the filter asks for. [patterns]
  /// are addressees, ending in `*` where the group matches by prefix.
  void onMessageGroupsChanged(List<String> patterns) {
    _messageGroups = List.unmodifiable(patterns);
    _refreshFilter();
  }

  /// Replace the named-bulletin-group list used in the filter and re-send
  /// `#filter` so the server begins delivering bulletins for the new
  /// subscription set immediately.
  ///
  /// Called from `ConnectionRegistry.loadAllSettings` and from a listener on
  /// [BulletinSubscriptionService] (ADR-058).
  void onSubscriptionsChanged(List<String> namedBulletinGroups) {
    _namedBulletinGroups = List.unmodifiable(namedBulletinGroups);
    _refreshFilter();
  }

  /// Build a default bounding-box filter string centred on [lat]/[lon] with a
  /// generous half-extent. Used at connect time when no viewport bounds are
  /// available yet. The no-viewport case uses at least ~167 km (1.5°) so the
  /// initial feed is useful regardless of the user's preset — a tighter
  /// preset would otherwise starve the first burst of packets.
  static String defaultFilterLine(
    double lat,
    double lon, {
    AprsIsFilterConfig? config,
    List<String> namedBulletinGroups = const [],
    String callsign = '',
    List<String> messageGroups = const [],
  }) {
    return AprsIsFilterBuilder.buildDefaultFilterLine(
      lat: lat,
      lon: lon,
      config: config ?? AprsIsFilterConfig.defaultConfig,
      namedBulletinGroups: namedBulletinGroups,
      callsign: callsign,
      messageGroups: messageGroups,
    );
  }
}
