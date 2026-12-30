/// APRS one-to-one messaging service.
///
/// Implements APRS spec §14 message format with:
/// - Auto-incrementing message IDs (persisted across sessions)
/// - ACK/REJ handling
/// - Exponential retry backoff: 30/60/120/240/480 s (APRS spec)
/// - Time-windowed duplicate suppression on inbound messages, with every
///   copy of an exact-match message re-ACKed (ADR-071)
///
/// See ADR-022 in docs/DECISIONS.md for retry interval rationale.
library;

import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/callsign/addressee_matcher.dart';
import '../core/callsign/callsign_utils.dart';
import '../core/callsign/message_classification.dart';
import '../core/packet/aprs_encoder.dart';
import '../core/packet/aprs_packet.dart';
import '../core/util/clock.dart';
import '../database/daos/message_dao.dart';
import '../database/meridian_database.dart'
    show ConversationsCompanion, MessageEntriesCompanion, MessageEntryRow;
import '../models/group_subscription.dart';
import '../models/message_category.dart';
import '../models/message_status.dart';
import 'bulletin_service.dart';
import 'group_subscription_service.dart';
import 'messaging_settings_service.dart';
import 'station_service.dart';
import 'station_settings_service.dart';
import 'tx_service.dart';

// Re-exported so existing consumers that import this service keep seeing
// `MessageStatus`; the enum itself now lives in the model layer
// (`models/message_status.dart`) so the persistence layer can reference it
// without depending on this service.
export '../models/message_status.dart';

/// A single message in a conversation thread.
class MessageEntry {
  MessageEntry({
    required this.localId,
    required this.wireId,
    required this.text,
    required this.timestamp,
    required this.isOutgoing,
    this.addressee,
    this.fromCallsign,
    this.category = MessageCategory.direct,
    this.groupName,
    this.status = MessageStatus.pending,
    this.retryCount = 0,
  });

  /// Unique local identifier (used to key retry timers).
  final String localId;

  /// APRS wire message ID (e.g. `001`), null for incoming without ID.
  final String? wireId;

  final String text;
  final DateTime timestamp;
  final bool isOutgoing;

  /// Full callsign the message was addressed to (incoming only).
  final String? addressee;

  /// Full callsign of the packet source (incoming only). For direct
  /// conversations this equals the parent `Conversation.peerCallsign`; for
  /// group conversations (where the parent key is `#GROUP:<NAME>`) it is
  /// the only place the actual sender is preserved. Null for outgoing or
  /// for legacy-deserialized entries that predate this field (v0.14).
  final String? fromCallsign;

  /// Classification category from [AddresseeMatcher.classifyWithPrecedence].
  /// Defaults to [MessageCategory.direct] for legacy-safe deserialization —
  /// older entries without this key were all direct messages (v0.14-era).
  final MessageCategory category;

  /// The matched group subscription name when [category] is
  /// [MessageCategory.group]; null otherwise.
  final String? groupName;

  MessageStatus status;
  int retryCount;

  /// Order in which this outgoing entry was last actually handed to a
  /// connection (first send, retry or manual resend) in this session; higher
  /// is more recent, null if not sent since the app started. Decides which
  /// entry an ACK/REJ refers to when wrapped IDs collide.
  int? lastSendSeq;

  /// Returns true when this incoming message was addressed to a different SSID
  /// of the operator's callsign (i.e., cross-SSID capture).
  ///
  /// [myFullAddress] must be already normalized via [normalizeCallsign] and uppercased.
  /// Always returns false for outgoing messages or when [addressee] is null.
  bool isCrossSsid(String myFullAddress) =>
      !isOutgoing &&
      addressee != null &&
      normalizeCallsign(addressee!) != myFullAddress;
}

/// A conversation thread with a single remote callsign.
class Conversation {
  Conversation({required this.peerCallsign})
    : messages = [],
      unreadCount = 0,
      lastActivity = DateTime.now();

  final String peerCallsign;
  final List<MessageEntry> messages;
  int unreadCount;
  DateTime lastActivity;

  MessageEntry? get lastMessage => messages.isEmpty ? null : messages.last;
}

/// Persistence note (ADR-062): unlike [StationService], MessageService keeps
/// [_conversations] as the authoritative in-memory working set and treats
/// drift as a *write-through persistence layer* via targeted [MessageDao]
/// calls. It deliberately does NOT subscribe to drift `watch()` streams —
/// the retry scheduler holds direct references to [MessageEntry] objects and
/// mutates them in place, so rebuilding entries from a watch emission would
/// orphan those references and break ACK→timer cancellation. Messages are
/// main-isolate-only writes, so the cross-isolate watch benefit does not
/// apply here. Do not "add watch for consistency with StationService."
class MessageService extends ChangeNotifier {
  MessageService(
    this._settings,
    this._tx,
    StationService stations, {
    required GroupSubscriptionService groupSubscriptions,
    required BulletinService bulletins,
    required MessageDao messageDao,
    MessagingSettingsService? messagingSettings,
    Clock clock = DateTime.now,
  }) : _stations = stations,
       _messagingSettings = messagingSettings,
       _groupSubscriptions = groupSubscriptions,
       _bulletins = bulletins,
       _messageDao = messageDao,
       _clock = clock {
    _incomingSub = stations.packetStream.listen(_onPacket);
    _blocked = messagingSettings?.blockedStations ?? const {};
    messagingSettings?.addListener(_onMessagingSettingsChange);
  }

  final Clock _clock;

  final StationSettingsService _settings;
  final TxService _tx;
  final StationService _stations;
  final GroupSubscriptionService _groupSubscriptions;
  final BulletinService _bulletins;
  final MessageDao _messageDao;
  final MessagingSettingsService? _messagingSettings;

  /// As of the last change, to tell which stations were just blocked.
  late Set<String> _blocked;

  static const _keyCounter = 'message_id_counter';
  static const _keyMessageDays = 'history_message_days';
  static const _keyShowOtherSsids = 'msg_show_other_ssids';
  static const _retryDelays = [30, 60, 120, 240, 480]; // seconds (APRS spec)

  /// Sentinel value meaning "keep forever" (no age-based pruning).
  static const int forever = 0;

  int _messageHistoryDays = 90;
  bool _showOtherSsids = false;

  // Active conversations keyed by peer callsign (uppercase, no padding).
  final _conversations = <String, Conversation>{};

  // Retry timers keyed by localId.
  final _retryTimers = <String, Timer>{};

  /// How long an inbound message that carries an ID is remembered for
  /// duplicate suppression. Must outlast the sender's whole retry schedule
  /// (ours spans 30+60+120+240+480 s ≈ 15.5 min; other clients are similar).
  /// The window slides: each retry seen pushes the expiry out again.
  static const _inboundIdDedupeWindow = Duration(minutes: 30);

  /// Window for inbound messages *without* an ID. Senders never retry these,
  /// so the only duplicates are copies of one transmission arriving via
  /// several digipeaters or via both RF and APRS-IS. Matches the APRS-IS
  /// network's own 30 s duplicate window. Fixed (not sliding) so a station
  /// that genuinely repeats "73" a minute later is not swallowed.
  static const _inboundNoIdDedupeWindow = Duration(seconds: 30);

  /// Minimum spacing between ACKs for the same (source, message ID). Absorbs
  /// RF + APRS-IS copies of a single transmission arriving seconds apart,
  /// while staying well below any sender's retry interval (≥ 30 s) so a
  /// genuine retry always gets a fresh ACK.
  static const _ackRepeatInterval = Duration(seconds: 10);

  // Inbound duplicate suppression: dedupe key → expiry time (ADR-071).
  final _recentInbound = <String, DateTime>{};

  // ACK rate limiting: "source:wireId" → time the last ACK was sent.
  final _lastAckSentAt = <String, DateTime>{};

  // Disambiguates inbound localIds created within the same microsecond.
  int _inboundSeq = 0;

  /// Monotonic counter behind [MessageEntry.lastSendSeq].
  int _sendSeq = 0;

  StreamSubscription<AprsPacket>? _incomingSub;

  // ---------------------------------------------------------------------------
  // Public read API
  // ---------------------------------------------------------------------------

  /// The operator's own callsign in normalized form (no '-0' suffix, uppercase).
  /// Used to derive cross-SSID status for incoming messages.
  String get myFullAddress => normalizeCallsign(_settings.fullAddress);

  bool get showOtherSsids => _showOtherSsids;

  /// True if [peerCallsign] is a group-conversation key (`#GROUP:<NAME>`).
  /// Group threads are stored in the same `_conversations` map as direct
  /// threads but are filtered out of the direct accessors below.
  static bool _isGroupKey(String peerCallsign) =>
      peerCallsign.startsWith('#GROUP:');

  /// Direct conversations, sorted by most recent activity (newest first).
  ///
  /// Excludes group threads and blocked stations. When [showOtherSsids] is
  /// false, also hides threads that contain only cross-SSID messages.
  List<Conversation> get conversations {
    final myAddr = myFullAddress;
    final list = _conversations.values.where((conv) {
      if (_isGroupKey(conv.peerCallsign)) return false;
      if (isBlocked(conv.peerCallsign)) return false;
      if (_showOtherSsids) return true;
      return conv.messages.any((m) => m.isOutgoing || !m.isCrossSsid(myAddr));
    }).toList()..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
    return list;
  }

  /// All *direct* conversations sorted by most recent activity — unfiltered
  /// by cross-SSID preference or blocking. Used by NotificationService to dispatch
  /// notifications regardless of the display preference. Group threads are
  /// excluded (group-message notifications route via a separate channel
  /// added in PR 5).
  List<Conversation> get allConversations {
    final list =
        _conversations.values
            .where((c) => !_isGroupKey(c.peerCallsign))
            .toList()
          ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
    return list;
  }

  /// Group conversations sorted by most recent activity. Each entry's
  /// [Conversation.peerCallsign] starts with the `#GROUP:` prefix; use
  /// [groupNameOf] to extract the bare group name.
  List<Conversation> get groupConversations {
    final list =
        _conversations.values.where((c) => _isGroupKey(c.peerCallsign)).toList()
          ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
    return list;
  }

  /// Extract the group name from a `#GROUP:<NAME>` conversation key.
  /// Returns null if [peerCallsign] is not a group key.
  static String? groupNameOf(String peerCallsign) {
    if (!_isGroupKey(peerCallsign)) return null;
    return peerCallsign.substring('#GROUP:'.length);
  }

  /// Returns the conversation for a given group [name], or null if empty.
  Conversation? conversationForGroup(String name) =>
      _conversations[_groupConvKey(name.toUpperCase())];

  bool isBlocked(String callsign) =>
      _messagingSettings?.isBlocked(callsign) ?? false;

  /// The messages in [conv] that are not from a blocked station.
  List<MessageEntry> visibleMessages(Conversation conv) => [
    for (final m in conv.messages)
      if (m.isOutgoing || !isBlocked(m.fromCallsign ?? conv.peerCallsign)) m,
  ];

  /// Max age of persisted messages in days. [forever] (0) means no age limit.
  int get messageHistoryDays => _messageHistoryDays;

  /// Total unread count across *direct* conversations only. Groups have
  /// their own counter.
  int get totalUnread => _conversations.values
      .where((c) => !_isGroupKey(c.peerCallsign))
      .fold(0, (sum, c) => sum + c.unreadCount);

  /// Total unread count across group conversations.
  int get totalGroupUnread => _conversations.values
      .where((c) => _isGroupKey(c.peerCallsign))
      .fold(0, (sum, c) => sum + c.unreadCount);

  /// Returns the conversation for [peerCallsign], or null if none exists.
  /// Accepts either a direct callsign or a `#GROUP:<NAME>` key.
  Conversation? conversationWith(String peerCallsign) =>
      _conversations[peerCallsign.toUpperCase()];

  // ---------------------------------------------------------------------------
  // Public mutators
  // ---------------------------------------------------------------------------

  /// Update the message history age limit in days ([forever] = no limit).
  ///
  /// Applies immediately: messages older than [days] are pruned from all
  /// conversations, and empty conversations are removed.
  Future<void> setMessageHistoryDays(int days) async {
    if (_messageHistoryDays == days) return;
    _messageHistoryDays = days;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_keyMessageDays, days);
    await _pruneByAge(days);
    notifyListeners();
  }

  Future<void> setShowOtherSsids(bool v) async {
    if (_showOtherSsids == v) return;
    _showOtherSsids = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyShowOtherSsids, v);
    notifyListeners();
  }

  /// Restore persisted conversations from the drift database (ADR-062).
  ///
  /// Call once after construction (before [runApp]). Messages that were
  /// [MessageStatus.pending] or [MessageStatus.retrying] when the app was last
  /// closed are demoted to [MessageStatus.failed] — their retry timers cannot
  /// be resumed, but the user can trigger [resendMessage] manually.
  Future<void> loadHistory() async {
    final prefs = await SharedPreferences.getInstance();
    _messageHistoryDays = prefs.getInt(_keyMessageDays) ?? 90;
    _showOtherSsids = prefs.getBool(_keyShowOtherSsids) ?? false;

    // Demote in-flight messages FIRST so the rows we read back are already
    // consistent (no transient pending/retrying state in the in-memory map).
    await _messageDao.demoteInFlightToFailed();

    final convRows = await _messageDao.getAllConversations();
    for (final row in convRows) {
      final conv = Conversation(peerCallsign: row.peerCallsign)
        ..unreadCount = row.unreadCount
        ..lastActivity = DateTime.fromMillisecondsSinceEpoch(row.lastMessageAt);
      _conversations[row.peerCallsign] = conv;
    }

    for (final conv in _conversations.values) {
      final entryRows = await _messageDao.getEntriesForPeer(conv.peerCallsign);
      for (final er in entryRows) {
        conv.messages.add(_rowToEntry(er));
      }
    }

    // Drop messages that exceed the configured age limit.
    await _pruneByAge(_messageHistoryDays);
    _seedInboundDedupeFromHistory();
    notifyListeners();
  }

  /// Re-populate the duplicate window from recently received entries so a
  /// sender still retrying across an app restart is recognised (its retries
  /// are re-ACKed but not stored a second time).
  void _seedInboundDedupeFromHistory() {
    final now = _clock();
    for (final conv in _conversations.values) {
      for (final e in conv.messages) {
        final source = e.fromCallsign;
        if (e.isOutgoing || source == null) continue;
        final key = _inboundDedupeKey(
          source: source,
          wireId: e.wireId,
          text: e.text,
          groupName: e.category == MessageCategory.group ? e.groupName : null,
        );
        final expiry = e.timestamp.add(_dedupeWindowFor(e.wireId));
        if (expiry.isAfter(now)) _recentInbound[key] = expiry;
      }
    }
  }

  /// Send a group message to [groupName]. Group messages are never ACKed
  /// (ADR-055) — no retry scheduler, no wire ID. The outgoing entry is
  /// appended to the group's conversation thread so the user sees it echoed
  /// in the channel view (spec §6.6). It ends up [MessageStatus.acked] once a
  /// connection takes it, else [MessageStatus.failed] and can be resent.
  ///
  /// [rfPath] overrides the default digipeater path for RF dispatch; null
  /// uses the encoder's hardcoded default. Callers (the group compose bar)
  /// pass `MessagingSettingsService.effectiveGroupMessagePath` split into a
  /// list.
  Future<void> sendGroupMessage(
    String groupName,
    String text, {
    List<String>? rfPath,
  }) async {
    final normalized = groupName.trim().toUpperCase();
    if (normalized.isEmpty) return;

    final entry = MessageEntry(
      localId: 'group_${normalized}_${_clock().millisecondsSinceEpoch}',
      wireId: null,
      text: text,
      timestamp: _clock(),
      isOutgoing: true,
      category: MessageCategory.group,
      groupName: normalized,
    );
    final conv = _getOrCreateConversation(_groupConvKey(normalized));
    conv.messages.add(entry);
    conv.lastActivity = entry.timestamp;
    notifyListeners();

    await _transmitGroupEntry(entry, rfPath);
    await _persistNewEntry(conv, entry);
  }

  /// Re-send a group message that has reached [MessageStatus.failed].
  Future<void> resendGroupMessage(
    String localId,
    String groupName, {
    List<String>? rfPath,
  }) async {
    final conv = conversationForGroup(groupName);
    if (conv == null) return;
    for (final entry in conv.messages) {
      if (entry.localId == localId && entry.status == MessageStatus.failed) {
        entry.status = MessageStatus.pending;
        notifyListeners();
        await _transmitGroupEntry(entry, rfPath);
        await _persistStatus(entry);
        break;
      }
    }
  }

  /// Send a message to [toCallsign].
  ///
  /// Creates a conversation if one doesn't exist. Starts the retry scheduler.
  Future<void> sendMessage(String toCallsign, String text) async {
    final peer = toCallsign.trim().toUpperCase();
    final wireId = await _nextMessageId();
    final localId = '${peer}_${wireId}_${_clock().millisecondsSinceEpoch}';

    final entry = MessageEntry(
      localId: localId,
      wireId: wireId,
      text: text,
      timestamp: _clock(),
      isOutgoing: true,
    );

    final conv = _getOrCreateConversation(peer);
    conv.messages.add(entry);
    conv.lastActivity = _clock();

    await _transmitEntry(entry, peer);
    _scheduleRetry(entry, peer, attempt: 0);
    notifyListeners();
    await _persistNewEntry(conv, entry);
  }

  /// Cancel a pending or retrying outgoing message.
  ///
  /// Stops the retry timer. If an ACK arrives later it is still applied so the
  /// message will transition to [MessageStatus.acked] (the remote station may
  /// have received it before we gave up waiting).
  void cancelMessage(String localId, String peerCallsign) {
    _retryTimers[localId]?.cancel();
    _retryTimers.remove(localId);

    final conv = _conversations[peerCallsign.toUpperCase()];
    if (conv == null) return;
    for (final entry in conv.messages) {
      if (entry.localId == localId &&
          (entry.status == MessageStatus.pending ||
              entry.status == MessageStatus.retrying)) {
        entry.status = MessageStatus.cancelled;
        _persistStatus(entry); // ignore: unawaited_futures
        break;
      }
    }
    notifyListeners();
  }

  /// Re-send a message that has reached [MessageStatus.failed].
  ///
  /// Resets retry state and transmits immediately, restarting the full retry
  /// schedule from the beginning.
  Future<void> resendMessage(String localId, String peerCallsign) async {
    final peer = peerCallsign.toUpperCase();
    final conv = _conversations[peer];
    if (conv == null) return;
    for (final entry in conv.messages) {
      if (entry.localId == localId && entry.status == MessageStatus.failed) {
        entry.status = MessageStatus.pending;
        entry.retryCount = 0;
        notifyListeners();
        await _persistStatus(entry);
        await _transmitEntry(entry, peer);
        _scheduleRetry(entry, peer, attempt: 0);
        break;
      }
    }
  }

  /// Mark all messages in [peerCallsign]'s thread as read.
  void markRead(String peerCallsign) {
    final peer = peerCallsign.toUpperCase();
    final conv = _conversations[peer];
    if (conv == null) return;
    if (conv.unreadCount == 0) return;
    conv.unreadCount = 0;
    notifyListeners();
    _messageDao.markRead(peer); // ignore: unawaited_futures
  }

  /// Settles what a newly blocked station leaves behind: nothing hidden may
  /// count as unread, and nothing is sent to it any more.
  void _onMessagingSettingsChange() {
    final before = _blocked;
    _blocked = _messagingSettings!.blockedStations;
    if (setEquals(before, _blocked)) return;
    final added = _blocked.difference(before);
    bool isIn(Set<String> stations, MessageEntry m) =>
        stations.contains(stripSsid(m.fromCallsign ?? ''));

    for (final conv in _conversations.values) {
      final peer = conv.peerCallsign;
      if (added.contains(stripSsid(peer))) {
        for (final m in conv.messages) {
          if (_retryTimers.containsKey(m.localId)) {
            cancelMessage(m.localId, peer);
          }
        }
        markRead(peer);
      } else if (_isGroupKey(peer) && conv.unreadCount > 0) {
        final hidden = conv.messages.reversed
            .where((m) => !m.isOutgoing && !isIn(before, m))
            .take(conv.unreadCount)
            .where((m) => isIn(added, m))
            .length;
        if (hidden == 0) continue;
        conv.unreadCount -= hidden;
        unawaited(_messageDao.upsertConversation(_convToCompanion(conv)));
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _messagingSettings?.removeListener(_onMessagingSettingsChange);
    _incomingSub?.cancel();
    for (final t in _retryTimers.values) {
      t.cancel();
    }
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Internal — incoming packet handling
  // ---------------------------------------------------------------------------

  void _onPacket(AprsPacket packet) {
    if (packet is! MessagePacket) return;

    // What we send comes back through digipeaters and APRS-IS; the outgoing
    // copy is already on screen (#113, #117). Only this station's exact address
    // counts: the operator's other SSIDs are stations in their own right.
    if (normalizeCallsign(packet.source) == myFullAddress) return;

    // Classify the addressee via the load-bearing precedence order (ADR-055):
    // Bulletin → Direct → Group. Do not inline or reorder this call.
    final classification = AddresseeMatcher.classifyWithPrecedence(
      packet.addressee,
      _settings.operatorIdentity,
      _groupSubscriptions.enabledSubscriptions,
    );

    final source = packet.source.trim().toUpperCase();
    final text = packet.message;
    final wireId = packet.messageId;

    switch (classification) {
      case BulletinClassification(:final info):
        // Bulletins are never ACKed and never flow into Conversation threads.
        // Look up the last-known position of the sending station so
        // BulletinService can apply the client-side radius filter for
        // general APRS-IS bulletins (ADR-058). Unknown position passes
        // through — BulletinService treats null as "don't filter".
        final senderStation = _stations.currentStations[source];
        _bulletins.ingest(
          info: info,
          sourceCallsign: source,
          body: text,
          transport: packet.transportSource,
          receivedAt: packet.receivedAt,
          receivedLat: senderStation?.lat,
          receivedLon: senderStation?.lon,
        );
        return;

      case DirectClassification(:final isExactMatch):
        _handleDirect(
          packet: packet,
          source: source,
          text: text,
          wireId: wireId,
          isExactMatch: isExactMatch,
        );
        return;

      case GroupClassification(:final subscription):
        _handleGroup(
          packet: packet,
          source: source,
          text: text,
          wireId: wireId,
          subscription: subscription,
        );
        return;

      case NoneClassification():
        debugPrint(
          'MessageService: dropped packet — addressee="${packet.addressee.toUpperCase()}" '
          'myAddress="$myFullAddress"',
        );
        return;
    }
  }

  void _handleDirect({
    required MessagePacket packet,
    required String source,
    required String text,
    required String? wireId,
    required bool isExactMatch,
  }) {
    // ACK/REJ routing mirrors v0.14: only ACKs to our exact SSID resolve the
    // outgoing retry loop. Cross-SSID ACKs are logged but never applied to
    // our message table.
    if (packet.isAck) {
      debugPrint('MessageService: inbound ACK from=$source id=$wireId');
      if (isExactMatch) _handleAck(source, wireId ?? '');
      return;
    }
    if (packet.isRej) {
      if (isExactMatch) _handleRej(source, wireId ?? '');
      return;
    }

    // The message may also acknowledge one of ours (`{MM}AA`).
    final replyAck = packet.replyAck;
    if (isExactMatch && replyAck != null) _handleAck(source, replyAck);

    // Not ACKed, which would tell the sender that it was delivered (ADR-081).
    // ACKs and REJs from it above still count, to stop our own retries.
    if (isBlocked(source)) return;

    // ACK every copy of an exact-match message — duplicates included. If our
    // previous ACK was lost, the sender's retry is the only chance to deliver
    // one; dropping it silently leaves the sender retrying until it gives up
    // (#135). Never ACK cross-SSID, group, or bulletin.
    if (isExactMatch && _hasId(wireId)) _ackInbound(source, wireId!);

    final dedupeKey = _inboundDedupeKey(
      source: source,
      wireId: wireId,
      text: text,
    );
    if (_isDuplicateInbound(dedupeKey, wireId)) return;

    final entry = MessageEntry(
      localId: _newInboundLocalId(source, wireId),
      wireId: wireId,
      text: text,
      timestamp: packet.receivedAt,
      isOutgoing: false,
      addressee: packet.addressee.trim(),
      fromCallsign: source,
      category: MessageCategory.direct,
    );

    final conv = _getOrCreateConversation(source);
    conv.messages.add(entry);
    conv.lastActivity = packet.receivedAt;
    conv.unreadCount++;

    notifyListeners();
    _persistNewEntry(conv, entry); // ignore: unawaited_futures
  }

  void _handleGroup({
    required MessagePacket packet,
    required String source,
    required String text,
    required String? wireId,
    required GroupSubscription subscription,
  }) {
    // Group messages are never ACKed — even if the wire carries a message-ID.
    // Discard ACK/REJ payloads addressed to a group (nonsense protocol-wise,
    // but we defensively ignore them to avoid corrupting any threading).
    if (packet.isAck || packet.isRej) return;
    if (isBlocked(source)) return;

    // Dedupe on group + source + id (or text) within the time window — a
    // retransmission or digipeated copy shouldn't double-post.
    final dedupeKey = _inboundDedupeKey(
      source: source,
      wireId: wireId,
      text: text,
      groupName: subscription.name,
    );
    if (_isDuplicateInbound(dedupeKey, wireId)) return;

    // Receive-side storage uses the group name as the conversation key so
    // all incoming messages for a group land in a single thread.
    final entry = MessageEntry(
      localId: _newInboundLocalId(source, wireId, groupName: subscription.name),
      wireId: wireId,
      text: text,
      timestamp: packet.receivedAt,
      isOutgoing: false,
      addressee: packet.addressee.trim(),
      fromCallsign: source,
      category: MessageCategory.group,
      groupName: subscription.name,
    );

    final conv = _getOrCreateConversation(_groupConvKey(subscription.name));
    conv.messages.add(entry);
    conv.lastActivity = packet.receivedAt;
    conv.unreadCount++;

    notifyListeners();
    _persistNewEntry(conv, entry); // ignore: unawaited_futures
  }

  /// Conversation-key prefix for group threads. Keeps group conversations in
  /// the same `_conversations` map as direct threads without colliding with
  /// real callsigns (no callsign starts with `#`).
  static String _groupConvKey(String groupName) => '#GROUP:$groupName';

  void _handleAck(String peer, String ackId) {
    final conv = _conversations[peer];
    if (conv == null) {
      debugPrint(
        'MessageService: ACK no conversation — peer=$peer '
        'known=${_conversations.keys.toList()}',
      );
      return;
    }

    final entry = _latestOutgoingWithWireId(conv, ackId);
    if (entry == null) {
      debugPrint(
        'MessageService: ACK no matching entry — peer=$peer id=$ackId '
        'outgoing wireIds=${conv.messages.where((e) => e.isOutgoing).map((e) => e.wireId).toList()}',
      );
      return;
    }
    // Duplicate ACK (the peer ACKs every retry copy it hears): nothing to do.
    if (entry.status == MessageStatus.acked) return;

    _retryTimers[entry.localId]?.cancel();
    _retryTimers.remove(entry.localId);
    entry.status = MessageStatus.acked;
    _persistStatus(entry); // ignore: unawaited_futures
    notifyListeners();
  }

  void _handleRej(String peer, String rejId) {
    final conv = _conversations[peer];
    if (conv == null) return;

    final entry = _latestOutgoingWithWireId(conv, rejId);
    if (entry == null || entry.status == MessageStatus.rejected) return;

    _retryTimers[entry.localId]?.cancel();
    _retryTimers.remove(entry.localId);
    entry.status = MessageStatus.rejected;
    _persistStatus(entry); // ignore: unawaited_futures
    notifyListeners();
  }

  /// The outgoing entry in [conv] that an ACK/REJ for [wireId] refers to.
  /// Our IDs wrap at 999, so several entries to the same peer can share one.
  /// The reply belongs to the entry most recently put on the air (first send,
  /// retry or manual resend): that stays true after it settles, so a repeat
  /// ACK/REJ lands on the same entry and is a no-op rather than settling a
  /// different one. Entries not sent this session (restored from history)
  /// fall back to list order, newest first.
  static MessageEntry? _latestOutgoingWithWireId(
    Conversation conv,
    String wireId,
  ) {
    MessageEntry? best;
    for (final entry in conv.messages.reversed) {
      if (!entry.isOutgoing || entry.wireId != wireId) continue;
      if (best == null) {
        best = entry;
        continue;
      }
      final sent = entry.lastSendSeq;
      final bestSent = best.lastSendSeq;
      if (sent != null && (bestSent == null || sent > bestSent)) {
        best = entry;
      }
    }
    return best;
  }

  // ---------------------------------------------------------------------------
  // Internal — inbound duplicate suppression and ACK pacing (ADR-071)
  // ---------------------------------------------------------------------------

  static bool _hasId(String? wireId) => wireId != null && wireId.isNotEmpty;

  static Duration _dedupeWindowFor(String? wireId) =>
      _hasId(wireId) ? _inboundIdDedupeWindow : _inboundNoIdDedupeWindow;

  /// Identity of an inbound message for duplicate suppression: source plus
  /// message ID and body, or source plus body when there is no ID. Scoped by group for
  /// group messages so the same text to two groups is not merged.
  static String _inboundDedupeKey({
    required String source,
    required String? wireId,
    required String text,
    String? groupName,
  }) {
    final scope = groupName == null ? 'direct' : 'group:$groupName';
    // The body is part of the identity even when there is an ID: a retry
    // repeats the same text, whereas a station whose counter reset can send
    // *new* text under a recently used ID, which must not be swallowed.
    final identity = _hasId(wireId) ? 'id:$wireId:text:$text' : 'text:$text';
    return '$scope:$source:$identity';
  }

  /// Returns true if [key] was seen within its window, and records this
  /// sighting. Messages with an ID slide their window forward on every copy
  /// (so a long retry schedule never escapes it); ID-less messages keep the
  /// expiry of their first sighting.
  bool _isDuplicateInbound(String key, String? wireId) {
    final now = _clock();
    _recentInbound.removeWhere((_, expiry) => !expiry.isAfter(now));
    final isDuplicate = _recentInbound.containsKey(key);
    if (!isDuplicate || _hasId(wireId)) {
      _recentInbound[key] = now.add(_dedupeWindowFor(wireId));
    }
    return isDuplicate;
  }

  /// Unique storage key for a newly received message. Deliberately *not* the
  /// dedupe key: a peer that reuses a message ID days later (counters reset at
  /// power-on) must create a new row, not overwrite the old one (#136).
  String _newInboundLocalId(
    String source,
    String? wireId, {
    String? groupName,
  }) {
    final scope = groupName == null ? 'in' : 'in_group_$groupName';
    return '${scope}_${source}_${wireId ?? ''}_'
        '${_clock().microsecondsSinceEpoch}_${_inboundSeq++}';
  }

  /// ACK [wireId] to [source], unless the same pair was ACKed within
  /// [_ackRepeatInterval] (two copies of one transmission).
  void _ackInbound(String source, String wireId) {
    final now = _clock();
    _lastAckSentAt.removeWhere(
      (_, sentAt) => now.difference(sentAt) >= _ackRepeatInterval,
    );
    final key = '$source:$wireId';
    if (_lastAckSentAt.containsKey(key)) return;
    _lastAckSentAt[key] = now;
    _transmitAck(source, wireId); // ignore: unawaited_futures
  }

  // ---------------------------------------------------------------------------
  // Internal — retry scheduler
  // ---------------------------------------------------------------------------

  void _scheduleRetry(MessageEntry entry, String peer, {required int attempt}) {
    if (attempt >= _retryDelays.length) {
      entry.status = MessageStatus.failed;
      _persistStatus(entry); // ignore: unawaited_futures
      notifyListeners();
      return;
    }

    final delay = Duration(seconds: _retryDelays[attempt]);
    _retryTimers[entry.localId] = Timer(delay, () async {
      // Check if already settled since scheduling.
      if (entry.status == MessageStatus.acked ||
          entry.status == MessageStatus.rejected ||
          entry.status == MessageStatus.cancelled) {
        return;
      }

      entry.status = MessageStatus.retrying;
      entry.retryCount = attempt + 1;
      _persistStatus(entry); // ignore: unawaited_futures
      notifyListeners();

      await _transmitEntry(entry, peer);
      _scheduleRetry(entry, peer, attempt: attempt + 1);
    });
  }

  // ---------------------------------------------------------------------------
  // Internal — TX helpers
  // ---------------------------------------------------------------------------

  /// Transmit an outgoing [entry] to [toCallsign]. If the line was actually
  /// handed to a connection, record its send order so ACK/REJ resolution can
  /// find the transmission on the air; a send dropped (unlicensed, offline)
  /// leaves the entry's previous order untouched.
  Future<void> _transmitEntry(MessageEntry entry, String toCallsign) async {
    final wireId = entry.wireId;
    if (wireId == null) return;
    final seq = ++_sendSeq;
    final line = AprsEncoder.encodeMessage(
      fromCallsign: _settings.callsign.isEmpty ? 'NOCALL' : _settings.callsign,
      fromSsid: _settings.ssid,
      toCallsign: toCallsign,
      text: entry.text,
      messageId: wireId,
    );
    if (await _trySend(line)) entry.lastSendSeq = seq;
  }

  Future<void> _transmitGroupEntry(
    MessageEntry entry,
    List<String>? rfPath,
  ) async {
    final line = AprsEncoder.encodeGroupMessage(
      fromCallsign: _settings.callsign.isEmpty ? 'NOCALL' : _settings.callsign,
      fromSsid: _settings.ssid,
      groupName: entry.groupName!,
      body: entry.text,
    );
    // Groups have no ACK, so being sent is as far as the status can go.
    entry.status = await _trySend(line, rfPath: rfPath)
        ? MessageStatus.acked
        : MessageStatus.failed;
    notifyListeners();
  }

  /// Whether a connection took [line]. A connection that drops mid-send throws;
  /// callers must still save the message and keep its retries going.
  Future<bool> _trySend(String line, {List<String>? rfPath}) async {
    try {
      return await _tx.sendLine(line, digipeaterPath: rfPath);
    } catch (e) {
      debugPrint('MessageService: send failed: $e');
      return false;
    }
  }

  Future<void> _transmitAck(String toCallsign, String wireId) async {
    final line = AprsEncoder.encodeAck(
      fromCallsign: _settings.callsign.isEmpty ? 'NOCALL' : _settings.callsign,
      fromSsid: _settings.ssid,
      toCallsign: toCallsign,
      messageId: wireId,
    );
    await _trySend(line);
  }

  // ---------------------------------------------------------------------------
  // Internal — conversation management
  // ---------------------------------------------------------------------------

  Conversation _getOrCreateConversation(String peer) {
    return _conversations.putIfAbsent(
      peer,
      () => Conversation(peerCallsign: peer),
    );
  }

  // ---------------------------------------------------------------------------
  // Internal — drift persistence (write-through; see class-level note)
  // ---------------------------------------------------------------------------

  /// Persist a newly-added entry plus its (possibly new) conversation row.
  /// The conversation is upserted first to satisfy the `conversation_peer`
  /// foreign key.
  Future<void> _persistNewEntry(Conversation conv, MessageEntry entry) async {
    await _messageDao.upsertConversation(_convToCompanion(conv));
    await _messageDao.insertEntry(_entryToCompanion(entry, conv.peerCallsign));
  }

  /// Persist a status/retry transition for an existing entry.
  Future<void> _persistStatus(MessageEntry entry) =>
      _messageDao.updateEntryStatus(
        localId: entry.localId,
        status: entry.status,
        retryCount: entry.retryCount,
      );

  ConversationsCompanion _convToCompanion(Conversation c) =>
      ConversationsCompanion.insert(
        peerCallsign: c.peerCallsign,
        lastMessageAt: c.lastActivity.millisecondsSinceEpoch,
        unreadCount: Value(c.unreadCount),
      );

  MessageEntriesCompanion _entryToCompanion(MessageEntry e, String peer) =>
      MessageEntriesCompanion.insert(
        id: e.localId,
        conversationPeer: peer,
        body: e.text,
        timestamp: e.timestamp.millisecondsSinceEpoch,
        isOutgoing: e.isOutgoing,
        status: e.status,
        category: e.category,
        fromCallsign: Value(e.fromCallsign),
        addressee: Value(e.addressee),
        wireId: Value(e.wireId),
        retryCount: Value(e.retryCount),
        groupName: Value(e.groupName),
      );

  MessageEntry _rowToEntry(MessageEntryRow row) => MessageEntry(
    localId: row.id,
    wireId: row.wireId,
    text: row.body,
    timestamp: DateTime.fromMillisecondsSinceEpoch(row.timestamp),
    isOutgoing: row.isOutgoing,
    addressee: row.addressee,
    fromCallsign: row.fromCallsign,
    category: row.category,
    groupName: row.groupName,
    status: row.status,
    retryCount: row.retryCount,
  );

  /// Remove messages older than [days] from the in-memory map and the drift
  /// tables, then drop conversations that become empty as a result.
  Future<void> _pruneByAge(int days) async {
    if (days == forever) return;
    _conversations.removeWhere((_, conv) {
      conv.messages.removeWhere((e) => !_withinAge(e.timestamp, days));
      return conv.messages.isEmpty;
    });
    await _messageDao.pruneOlderThan(_clock().subtract(Duration(days: days)));
    await _messageDao.pruneEmptyConversations();
  }

  /// Returns true if [dt] is within [days] days of now.
  bool _withinAge(DateTime dt, int days) {
    if (days == forever) return true;
    return _clock().difference(dt).inDays < days;
  }

  // ---------------------------------------------------------------------------
  // Internal — message ID counter
  // ---------------------------------------------------------------------------

  Future<String> _nextMessageId() async {
    final prefs = await SharedPreferences.getInstance();
    final current = prefs.getInt(_keyCounter) ?? 0;
    final next = (current % 999) + 1;
    await prefs.setInt(_keyCounter, next);
    return next.toString().padLeft(3, '0');
  }
}
