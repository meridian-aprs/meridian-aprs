/// Paths for outgoing messages, and whose messages and bulletins to hide.
///
///   - `blockedStations` — stations whose messages, group messages and
///     bulletins are not shown (ADR-081).
///
/// The rest only appear in the Settings UI when Advanced Mode is enabled
/// (ADR-053):
///
///   - `groupMessagePath` — RF digipeater path for outgoing group messages.
///     Default is empty, which means "use the same path the beacon encoder
///     uses" (today hardcoded to `WIDE1-1,WIDE2-1` in [Ax25Encoder]).
///   - `bulletinPath` — RF digipeater path for outgoing bulletins. Default
///     `WIDE2-2` per traditional APRS bulletin convention.
///   - `mutedBulletinSources` — callsigns whose bulletins are suppressed on
///     the Bulletins tab regardless of scope.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/ax25/ax25_encoder.dart';
import '../core/callsign/callsign_utils.dart';

class MessagingSettingsService extends ChangeNotifier {
  MessagingSettingsService({SharedPreferences? prefs}) : _prefsOverride = prefs;

  final SharedPreferences? _prefsOverride;

  static const _keyGroupMessagePath = 'messaging_group_message_path';
  static const _keyBulletinPath = 'messaging_bulletin_path';
  static const _keyMutedBulletinSources = 'messaging_muted_bulletin_sources';
  static const _keyBlockedStations = 'messaging_blocked_stations';

  /// Default bulletin path per spec §3.
  static const defaultBulletinPath = 'WIDE2-2';

  /// Resolved text for the "uses beacon path" default when [groupMessagePath]
  /// is empty. Today this is hardcoded in [Ax25Encoder.buildAprsFrame]; when a
  /// configurable beacon path is introduced this string becomes dynamic.
  static const resolvedDefaultGroupMessagePath = 'WIDE1-1,WIDE2-1';

  String _groupMessagePath = '';
  String _bulletinPath = defaultBulletinPath;
  Set<String> _mutedBulletinSources = {};
  Set<String> _blockedStations = {};

  /// Empty string means "same as beacon path" — see
  /// [resolvedDefaultGroupMessagePath].
  String get groupMessagePath => _groupMessagePath;

  String get bulletinPath => _bulletinPath;

  Set<String> get mutedBulletinSources =>
      Set.unmodifiable(_mutedBulletinSources);

  /// Callsigns without SSID. Each stands for all its SSIDs, because a sender
  /// can change theirs freely.
  Set<String> get blockedStations => Set.unmodifiable(_blockedStations);

  bool isBlocked(String callsign) =>
      _blockedStations.contains(stripSsid(callsign));

  /// Whether bulletins from [callsign] are hidden, because it is blocked or
  /// muted. Muting a callsign without SSID covers all its SSIDs.
  bool hidesBulletinsFrom(String callsign) =>
      isBlocked(callsign) ||
      _mutedBulletinSources.contains(callsign.trim().toUpperCase()) ||
      _mutedBulletinSources.contains(stripSsid(callsign));

  /// Effective path string used by the TX layer for group messages.
  String get effectiveGroupMessagePath => _groupMessagePath.isEmpty
      ? resolvedDefaultGroupMessagePath
      : _groupMessagePath;

  Future<void> load() async {
    final prefs = await _prefs();
    _groupMessagePath = prefs.getString(_keyGroupMessagePath) ?? '';
    _bulletinPath = prefs.getString(_keyBulletinPath) ?? defaultBulletinPath;
    _mutedBulletinSources = _readCallsigns(prefs, _keyMutedBulletinSources);
    _blockedStations = _readCallsigns(prefs, _keyBlockedStations);
    notifyListeners();
  }

  static Set<String> _readCallsigns(SharedPreferences prefs, String key) {
    final raw = prefs.getString(key);
    if (raw == null) return {};
    try {
      return {
        for (final c in (jsonDecode(raw) as List<dynamic>).cast<String>())
          c.toUpperCase(),
      };
    } catch (_) {
      return {};
    }
  }

  /// Throws [ArgumentError] for a path that couldn't be sent over RF.
  static void _checkPath(String path) => Ax25Encoder.parsePath([
    for (final alias in path.split(','))
      if (alias.trim().isNotEmpty) alias.trim(),
  ]);

  /// Throws [ArgumentError] when [value] isn't a valid path.
  Future<void> setGroupMessagePath(String value) async {
    final v = value.trim();
    if (_groupMessagePath == v) return;
    _checkPath(v);
    _groupMessagePath = v;
    final prefs = await _prefs();
    if (v.isEmpty) {
      await prefs.remove(_keyGroupMessagePath);
    } else {
      await prefs.setString(_keyGroupMessagePath, v);
    }
    notifyListeners();
  }

  /// Throws [ArgumentError] when [value] is empty or isn't a valid path.
  Future<void> setBulletinPath(String value) async {
    final v = value.trim();
    if (v.isEmpty) {
      // Reject empty — bulletins must have a path. Revert to default instead
      // of silently failing (caller should pass explicit default to reset).
      throw ArgumentError.value(value, 'bulletinPath', 'must not be empty');
    }
    if (_bulletinPath == v) return;
    _checkPath(v);
    _bulletinPath = v;
    final prefs = await _prefs();
    await prefs.setString(_keyBulletinPath, v);
    notifyListeners();
  }

  Future<void> addMutedBulletinSource(String callsign) async {
    final normalized = callsign.trim().toUpperCase();
    if (normalized.isEmpty) return;
    if (_mutedBulletinSources.contains(normalized)) return;
    _mutedBulletinSources = {..._mutedBulletinSources, normalized};
    await _persistMutedSources();
    notifyListeners();
  }

  Future<void> removeMutedBulletinSource(String callsign) async {
    final normalized = callsign.trim().toUpperCase();
    if (!_mutedBulletinSources.contains(normalized)) return;
    _mutedBulletinSources = {..._mutedBulletinSources}..remove(normalized);
    await _persistMutedSources();
    notifyListeners();
  }

  Future<void> blockStation(String callsign) async {
    final base = stripSsid(callsign);
    if (base.isEmpty || _blockedStations.contains(base)) return;
    await _setBlockedStations({..._blockedStations, base});
  }

  Future<void> unblockStation(String callsign) async {
    if (!isBlocked(callsign)) return;
    await _setBlockedStations(
      {..._blockedStations}..remove(stripSsid(callsign)),
    );
  }

  Future<void> _setBlockedStations(Set<String> value) async {
    // Applied before it is saved, so that nothing gets through meanwhile.
    _blockedStations = value;
    notifyListeners();
    final prefs = await _prefs();
    await prefs.setString(_keyBlockedStations, jsonEncode(value.toList()));
  }

  Future<void> _persistMutedSources() async {
    final prefs = await _prefs();
    await prefs.setString(
      _keyMutedBulletinSources,
      jsonEncode(_mutedBulletinSources.toList()),
    );
  }

  Future<SharedPreferences> _prefs() async =>
      _prefsOverride ?? await SharedPreferences.getInstance();
}
