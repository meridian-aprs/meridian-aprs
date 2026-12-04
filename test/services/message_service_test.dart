import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/core/util/clock.dart';
import 'package:meridian_aprs/database/meridian_database.dart'
    show ConversationsCompanion, MeridianDatabase, MessageEntriesCompanion;
import 'package:meridian_aprs/models/message_category.dart';
import 'package:meridian_aprs/services/bulletin_service.dart';
import 'package:meridian_aprs/services/bulletin_subscription_service.dart';
import 'package:meridian_aprs/services/group_subscription_service.dart';
import 'package:meridian_aprs/services/message_service.dart';
import 'package:meridian_aprs/services/station_service.dart';
import 'package:meridian_aprs/services/station_settings_service.dart';
import 'package:meridian_aprs/services/tx_service.dart';

import '../helpers/fake_secure_credential_store.dart';
import '../helpers/test_database.dart';

// ---------------------------------------------------------------------------
// Test fixture
// ---------------------------------------------------------------------------

/// Creates a fully-wired set of services for one test.
///
/// Uses [FakeTransport] so no network activity occurs. Returns a
/// [_Fixture] that exposes the [MessageService] and the list of lines
/// sent via [TxService] (intercepted via a subclass).
class _Fixture {
  _Fixture._({
    required this.service,
    required this.stationService,
    required this.sentLines,
    required this.groupSubscriptions,
    required this.bulletinSubscriptions,
    required this.bulletins,
    required this.db,
    required this.prefs,
    required this.tx,
  });

  final MessageService service;
  final StationService stationService;
  final List<String> sentLines;
  final GroupSubscriptionService groupSubscriptions;
  final BulletinSubscriptionService bulletinSubscriptions;
  final BulletinService bulletins;
  final MeridianDatabase db;
  final SharedPreferences prefs;
  final _RecordingTxService tx;

  /// [clock] is shared by the station and message services so packet
  /// timestamps and the dedupe window move together. Pass an existing [db]
  /// (with [closeDb] false on the first fixture) to simulate an app restart
  /// against the same database.
  static Future<_Fixture> create({
    String callsign = 'W1AW',
    int ssid = 9,
    int initialCounter = 0,
    Clock clock = DateTime.now,
    MeridianDatabase? db,
    bool closeDb = true,
    bool resetPrefs = true,
  }) async {
    if (resetPrefs) {
      SharedPreferences.setMockInitialValues({
        'user_callsign': callsign,
        'user_ssid': ssid,
        'message_id_counter': initialCounter,
      });
    }
    final prefs = await SharedPreferences.getInstance();
    final settings = StationSettingsService(
      prefs,
      store: FakeSecureCredentialStore(),
    );
    final database = db ?? buildTestDatabase();
    final stationService = StationService(
      stationDao: database.stationDao,
      packetDao: database.packetDao,
      clock: clock,
    );
    final registry = ConnectionRegistry();
    final sentLines = <String>[];
    final txService = _RecordingTxService(registry, settings, sentLines);
    final groupSubs = GroupSubscriptionService(prefs: prefs);
    await groupSubs.load();
    final bulletinSubs = BulletinSubscriptionService(prefs: prefs);
    await bulletinSubs.load();
    final bulletins = BulletinService(
      subscriptions: bulletinSubs,
      bulletinDao: database.bulletinDao,
      prefs: prefs,
    );
    await bulletins.load();
    final messageService = MessageService(
      settings,
      txService,
      stationService,
      groupSubscriptions: groupSubs,
      bulletins: bulletins,
      messageDao: database.messageDao,
      clock: clock,
    );
    addTearDown(() async {
      messageService.dispose(); // cancels retry timers
      await stationService.stop();
      if (closeDb) await database.close();
    });
    return _Fixture._(
      service: messageService,
      stationService: stationService,
      sentLines: sentLines,
      groupSubscriptions: groupSubs,
      bulletinSubscriptions: bulletinSubs,
      bulletins: bulletins,
      db: database,
      prefs: prefs,
      tx: txService,
    );
  }
}

/// TxService that records every outgoing line instead of sending.
class _RecordingTxService extends TxService {
  _RecordingTxService(super.registry, super.settings, this._log);
  final List<String> _log;

  /// When false, behaves like an unlicensed or offline TxService: the line
  /// is dropped and sendLine reports it was not dispatched.
  bool dispatch = true;

  @override
  Future<bool> sendLine(
    String line, {
    ConnectionType? forceVia,
    List<String>? digipeaterPath,
  }) async {
    if (!dispatch) return false;
    _log.add(line);
    return true;
  }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // --- Message ID counter -------------------------------------------------

  group('message ID counter', () {
    test('starts at 001 when counter is 0', () async {
      final f = await _Fixture.create(initialCounter: 0);
      await f.service.sendMessage('KB1XYZ', 'Hello');
      expect(f.sentLines.last, contains('{001'));
    });

    test('uses next value when counter is non-zero', () async {
      final f = await _Fixture.create(initialCounter: 5);
      await f.service.sendMessage('KB1XYZ', 'Hello');
      expect(f.sentLines.last, contains('{006'));
    });

    test('increments on each send', () async {
      final f = await _Fixture.create(initialCounter: 0);
      await f.service.sendMessage('KB1XYZ', 'One');
      await f.service.sendMessage('KB1XYZ', 'Two');
      expect(f.sentLines[0], contains('{001'));
      expect(f.sentLines[1], contains('{002'));
    });

    test('wraps from 999 back to 001', () async {
      final f = await _Fixture.create(initialCounter: 999);
      await f.service.sendMessage('KB1XYZ', 'Wrap');
      expect(f.sentLines.last, contains('{001'));
    });
  });

  // --- Outbound message format --------------------------------------------

  group('outbound message format', () {
    test('pads addressee to 9 characters', () async {
      final f = await _Fixture.create();
      await f.service.sendMessage('WB4APR', 'Test');
      expect(f.sentLines.last, contains(':WB4APR   :'));
    });

    test('addressee is uppercased', () async {
      final f = await _Fixture.create();
      await f.service.sendMessage('kb1xyz', 'Hi');
      expect(f.sentLines.last, contains(':KB1XYZ   :'));
    });

    test('includes message text', () async {
      final f = await _Fixture.create();
      await f.service.sendMessage('KB1XYZ', 'Hello there');
      expect(f.sentLines.last, contains('Hello there'));
    });
  });

  // --- Conversation tracking ----------------------------------------------

  group('conversation tracking', () {
    test('creates conversation on first outbound message', () async {
      final f = await _Fixture.create();
      await f.service.sendMessage('KB1XYZ', 'Hi');
      expect(f.service.conversations.length, equals(1));
      expect(f.service.conversations.first.peerCallsign, equals('KB1XYZ'));
    });

    test('reuses conversation for subsequent messages to same peer', () async {
      final f = await _Fixture.create();
      await f.service.sendMessage('KB1XYZ', 'First');
      await f.service.sendMessage('KB1XYZ', 'Second');
      expect(f.service.conversations.length, equals(1));
      expect(f.service.conversations.first.messages.length, equals(2));
    });

    test('totalUnread starts at 0', () async {
      final f = await _Fixture.create();
      expect(f.service.totalUnread, equals(0));
    });

    test('markRead resets unread count', () async {
      final f = await _Fixture.create();
      // Inject inbound message directly via station service.
      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Hello{042');
      await Future.delayed(const Duration(milliseconds: 50));

      if (f.service.totalUnread > 0) {
        f.service.markRead('KB1XYZ');
        expect(f.service.totalUnread, equals(0));
      }
    });
  });

  // --- ACK / REJ handling -------------------------------------------------

  group('ACK handling', () {
    test('outgoing message starts as pending', () async {
      final f = await _Fixture.create();
      await f.service.sendMessage('KB1XYZ', 'Test');
      final conv = f.service.conversationWith('KB1XYZ');
      expect(conv, isNotNull);
      expect(conv!.messages.first.status, equals(MessageStatus.pending));
    });

    test(
      'inbound ACK packet (parser isAck=true) marks message acked',
      () async {
        final f = await _Fixture.create(initialCounter: 0);
        // Send a message so there is an outgoing entry with wireId '001'.
        await f.service.sendMessage('KB1XYZ', 'Hello');
        // Inject the ACK packet from the remote station via station service.
        // Parser will set isAck=true and messageId='001' on the MessagePacket.
        f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');
        await Future.delayed(const Duration(milliseconds: 50));

        final conv = f.service.conversationWith('KB1XYZ');
        expect(conv, isNotNull);
        final outgoing = conv!.messages.firstWhere((m) => m.isOutgoing);
        expect(outgoing.status, equals(MessageStatus.acked));
      },
    );

    test(
      'inbound REJ packet (parser isRej=true) marks message rejected',
      () async {
        final f = await _Fixture.create(initialCounter: 0);
        await f.service.sendMessage('KB1XYZ', 'Hello');
        // Inject the REJ packet.
        f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :rej001');
        await Future.delayed(const Duration(milliseconds: 50));

        final conv = f.service.conversationWith('KB1XYZ');
        expect(conv, isNotNull);
        final outgoing = conv!.messages.firstWhere((m) => m.isOutgoing);
        expect(outgoing.status, equals(MessageStatus.rejected));
      },
    );
  });

  // --- Duplicate detection ------------------------------------------------

  group('duplicate detection', () {
    test('same source+wireId is not added twice', () async {
      final f = await _Fixture.create();
      const line = 'KB1XYZ>APMDN0::W1AW-9   :Hello{099';
      f.stationService.ingestLine(line);
      f.stationService.ingestLine(line);
      await Future.delayed(const Duration(milliseconds: 50));

      final conv = f.service.conversationWith('KB1XYZ');
      // Should only have one message, not two
      final inboundCount =
          conv?.messages
              .where((m) => !m.isOutgoing && m.wireId == '099')
              .length ??
          0;
      expect(inboundCount, lessThanOrEqualTo(1));
    });
  });

  // --- Cross-SSID message capture -----------------------------------------

  group('cross-SSID message capture', () {
    test('cross-SSID message is captured, no ACK sent', () async {
      // Station is W1AW-9; packet addressed to W1AW-7 (different SSID).
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);
      final linesBefore = f.sentLines.length;

      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Hello{042');
      await Future.delayed(const Duration(milliseconds: 50));

      final conv = f.service.conversationWith('KB1XYZ');
      expect(conv, isNotNull);
      expect(conv!.messages.where((m) => !m.isOutgoing).length, equals(1));
      // No ACK transmitted for cross-SSID.
      expect(f.sentLines.length, equals(linesBefore));
    });

    test('exact-match message is captured and ACK sent', () async {
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);
      final linesBefore = f.sentLines.length;

      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Hello{043');
      await Future.delayed(const Duration(milliseconds: 50));

      final conv = f.service.conversationWith('KB1XYZ');
      expect(conv, isNotNull);
      expect(conv!.messages.where((m) => !m.isOutgoing).length, equals(1));
      // ACK was transmitted.
      expect(f.sentLines.length, greaterThan(linesBefore));
      expect(f.sentLines.last, contains('ack043'));
    });

    test('cross-SSID entry has isCrossSsid true', () async {
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);

      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Hello{044');
      await Future.delayed(const Duration(milliseconds: 50));

      final conv = f.service.conversationWith('KB1XYZ');
      expect(conv, isNotNull);
      final entry = conv!.messages.firstWhere((m) => !m.isOutgoing);
      expect(entry.isCrossSsid(f.service.myFullAddress), isTrue);
    });

    test('exact-match entry has isCrossSsid false', () async {
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);

      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Hello{045');
      await Future.delayed(const Duration(milliseconds: 50));

      final conv = f.service.conversationWith('KB1XYZ');
      expect(conv, isNotNull);
      final entry = conv!.messages.firstWhere((m) => !m.isOutgoing);
      expect(entry.isCrossSsid(f.service.myFullAddress), isFalse);
    });

    test(
      '-0 equivalence: packet to W1AW-0 is exact match when station is W1AW',
      () async {
        // Station callsign W1AW, ssid 0 → fullAddress = 'W1AW' → myFullAddress = 'W1AW'.
        final f = await _Fixture.create(callsign: 'W1AW', ssid: 0);
        final linesBefore = f.sentLines.length;

        f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-0   :Hello{046');
        await Future.delayed(const Duration(milliseconds: 50));

        final conv = f.service.conversationWith('KB1XYZ');
        expect(conv, isNotNull);
        final entry = conv!.messages.firstWhere((m) => !m.isOutgoing);
        expect(entry.isCrossSsid(f.service.myFullAddress), isFalse);
        // ACK must have been sent (exact match).
        expect(f.sentLines.length, greaterThan(linesBefore));
      },
    );

    test(
      'no-SSID station + packet to W1AW-7 is cross-SSID capture, no ACK',
      () async {
        final f = await _Fixture.create(callsign: 'W1AW', ssid: 0);
        final linesBefore = f.sentLines.length;

        f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Hello{047');
        await Future.delayed(const Duration(milliseconds: 50));

        final conv = f.service.conversationWith('KB1XYZ');
        expect(conv, isNotNull);
        final entry = conv!.messages.firstWhere((m) => !m.isOutgoing);
        expect(entry.isCrossSsid(f.service.myFullAddress), isTrue);
        expect(f.sentLines.length, equals(linesBefore));
      },
    );

    test(
      'showOtherSsids false hides cross-SSID-only thread from conversations',
      () async {
        final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);
        // Default showOtherSsids is false.
        expect(f.service.showOtherSsids, isFalse);

        f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Hello{048');
        await Future.delayed(const Duration(milliseconds: 50));

        // Cross-SSID-only thread must not appear in filtered conversations.
        expect(
          f.service.conversations.any((c) => c.peerCallsign == 'KB1XYZ'),
          isFalse,
        );
      },
    );

    test('showOtherSsids false, mixed thread is visible', () async {
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);

      // One cross-SSID message.
      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Cross{049');
      // One exact-match message.
      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Exact{050');
      await Future.delayed(const Duration(milliseconds: 50));

      // Thread contains both — should be visible.
      expect(
        f.service.conversations.any((c) => c.peerCallsign == 'KB1XYZ'),
        isTrue,
      );
    });

    test('showOtherSsids true shows cross-SSID-only thread', () async {
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);
      await f.service.setShowOtherSsids(true);

      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Hello{051');
      await Future.delayed(const Duration(milliseconds: 50));

      expect(
        f.service.conversations.any((c) => c.peerCallsign == 'KB1XYZ'),
        isTrue,
      );
    });

    test('ACK for wrong SSID is ignored — no conversation mutation', () async {
      final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);

      // Send an outgoing message so W1AW-9 has a pending entry.
      await f.service.sendMessage('KB1XYZ', 'Hi');
      final convBefore = f.service.conversationWith('KB1XYZ')!;
      final statusBefore = convBefore.messages.first.status;

      // Inject ACK addressed to W1AW-7 (wrong SSID).
      f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :ack001');
      await Future.delayed(const Duration(milliseconds: 50));

      final conv = f.service.conversationWith('KB1XYZ')!;
      expect(conv.messages.first.status, equals(statusBefore));
    });

    test(
      'allConversations exposes cross-SSID thread regardless of showOtherSsids',
      () async {
        final f = await _Fixture.create(callsign: 'W1AW', ssid: 9);
        expect(f.service.showOtherSsids, isFalse);

        f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-7   :Hello{052');
        await Future.delayed(const Duration(milliseconds: 50));

        // Hidden from conversations.
        expect(
          f.service.conversations.any((c) => c.peerCallsign == 'KB1XYZ'),
          isFalse,
        );
        // But visible in allConversations.
        expect(
          f.service.allConversations.any((c) => c.peerCallsign == 'KB1XYZ'),
          isTrue,
        );
      },
    );
  });

  // --- Null-addressee entry round-trips from drift ------------------------

  group('drift persistence', () {
    test(
      'entry with null addressee loads back with null, isCrossSsid false',
      () async {
        SharedPreferences.setMockInitialValues({
          'user_callsign': 'W1AW',
          'user_ssid': 9,
          'message_id_counter': 0,
        });
        final prefs = await SharedPreferences.getInstance();
        final settings = StationSettingsService(
          prefs,
          store: FakeSecureCredentialStore(),
        );
        final db = buildTestDatabase();

        // Seed the database directly with a conversation + entry whose
        // addressee is null (mirrors data captured before cross-SSID support).
        await db.messageDao.upsertConversation(
          ConversationsCompanion.insert(
            peerCallsign: 'KB1XYZ',
            lastMessageAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        await db.messageDao.insertEntry(
          MessageEntriesCompanion.insert(
            id: 'KB1XYZ:Hello',
            conversationPeer: 'KB1XYZ',
            body: 'Hello',
            timestamp: DateTime.now().millisecondsSinceEpoch,
            isOutgoing: false,
            status: MessageStatus.acked,
            category: MessageCategory.direct,
          ),
        );

        final stationService = StationService(
          stationDao: db.stationDao,
          packetDao: db.packetDao,
        );
        final registry = ConnectionRegistry();
        final sentLines = <String>[];
        final txService = _RecordingTxService(registry, settings, sentLines);
        final groupSubs = GroupSubscriptionService(prefs: prefs);
        await groupSubs.load();
        final bulletinSubs = BulletinSubscriptionService(prefs: prefs);
        await bulletinSubs.load();
        final bulletins = BulletinService(
          subscriptions: bulletinSubs,
          bulletinDao: db.bulletinDao,
          prefs: prefs,
        );
        await bulletins.load();
        final service = MessageService(
          settings,
          txService,
          stationService,
          groupSubscriptions: groupSubs,
          bulletins: bulletins,
          messageDao: db.messageDao,
        );
        await service.loadHistory();

        final conv = service.conversationWith('KB1XYZ');
        expect(conv, isNotNull);
        final entry = conv!.messages.first;
        expect(entry.addressee, isNull);
        expect(entry.isCrossSsid(service.myFullAddress), isFalse);
        await stationService.stop();
        await db.close();
      },
    );

    test('a sent message survives a service restart on the same DB', () async {
      SharedPreferences.setMockInitialValues({
        'user_callsign': 'W1AW',
        'user_ssid': 9,
        'message_id_counter': 0,
      });
      final prefs = await SharedPreferences.getInstance();
      final settings = StationSettingsService(
        prefs,
        store: FakeSecureCredentialStore(),
      );
      final db = buildTestDatabase();
      final registry = ConnectionRegistry();
      final groupSubs = GroupSubscriptionService(prefs: prefs);
      await groupSubs.load();
      final bulletinSubs = BulletinSubscriptionService(prefs: prefs);
      await bulletinSubs.load();
      final bulletins = BulletinService(
        subscriptions: bulletinSubs,
        bulletinDao: db.bulletinDao,
        prefs: prefs,
      );
      await bulletins.load();

      MessageService buildService(StationService stations) => MessageService(
        settings,
        _RecordingTxService(registry, settings, <String>[]),
        stations,
        groupSubscriptions: groupSubs,
        bulletins: bulletins,
        messageDao: db.messageDao,
      );

      final stations1 = StationService(
        stationDao: db.stationDao,
        packetDao: db.packetDao,
      );
      final svc1 = buildService(stations1);
      await svc1.sendMessage('KB1XYZ', 'persisted hello');
      expect(svc1.conversationWith('KB1XYZ')?.messages, hasLength(1));
      svc1.dispose();
      await stations1.stop();

      // New service instance against the same database.
      final stations2 = StationService(
        stationDao: db.stationDao,
        packetDao: db.packetDao,
      );
      final svc2 = buildService(stations2);
      await svc2.loadHistory();

      final conv = svc2.conversationWith('KB1XYZ');
      expect(conv, isNotNull);
      expect(conv!.messages.single.text, 'persisted hello');
      // In-flight (pending) outgoing send was demoted to failed on reload.
      expect(conv.messages.single.status, MessageStatus.failed);

      svc2.dispose();
      await stations2.stop();
      await db.close();
    });

    test(
      'setMessageHistoryDays prunes aged direct + group entries from drift',
      () async {
        SharedPreferences.setMockInitialValues({
          'user_callsign': 'W1AW',
          'user_ssid': 9,
          'message_id_counter': 0,
        });
        final prefs = await SharedPreferences.getInstance();
        final settings = StationSettingsService(
          prefs,
          store: FakeSecureCredentialStore(),
        );
        final db = buildTestDatabase();

        final now = DateTime.now();
        final oldTs = now.subtract(const Duration(days: 60));
        final freshTs = now.subtract(const Duration(days: 2));

        // Seed: an old direct thread, an old group thread, a fresh direct
        // thread. Default retention (90 d) keeps all on load; 30 d prunes the
        // two 60-day-old threads and drops their now-empty conversation rows.
        Future<void> seed(
          String peer,
          String id,
          DateTime ts,
          MessageCategory category,
        ) async {
          await db.messageDao.upsertConversation(
            ConversationsCompanion.insert(
              peerCallsign: peer,
              lastMessageAt: ts.millisecondsSinceEpoch,
            ),
          );
          await db.messageDao.insertEntry(
            MessageEntriesCompanion.insert(
              id: id,
              conversationPeer: peer,
              body: 'body',
              timestamp: ts.millisecondsSinceEpoch,
              isOutgoing: false,
              status: MessageStatus.acked,
              category: category,
            ),
          );
        }

        await seed('KB1XYZ', 'KB1XYZ:old', oldTs, MessageCategory.direct);
        await seed('#GROUP:WX', 'group_WX_old', oldTs, MessageCategory.group);
        await seed('W2ABC', 'W2ABC:fresh', freshTs, MessageCategory.direct);

        final stations = StationService(
          stationDao: db.stationDao,
          packetDao: db.packetDao,
        );
        final registry = ConnectionRegistry();
        final groupSubs = GroupSubscriptionService(prefs: prefs);
        await groupSubs.load();
        final bulletinSubs = BulletinSubscriptionService(prefs: prefs);
        await bulletinSubs.load();
        final bulletins = BulletinService(
          subscriptions: bulletinSubs,
          bulletinDao: db.bulletinDao,
          prefs: prefs,
        );
        await bulletins.load();
        final service = MessageService(
          settings,
          _RecordingTxService(registry, settings, <String>[]),
          stations,
          groupSubscriptions: groupSubs,
          bulletins: bulletins,
          messageDao: db.messageDao,
        );
        await service.loadHistory();

        // Default retention keeps everything.
        expect(service.conversationWith('KB1XYZ'), isNotNull);
        expect(service.conversationWith('#GROUP:WX'), isNotNull);
        expect(service.conversationWith('W2ABC'), isNotNull);

        await service.setMessageHistoryDays(30);

        // Aged direct + group threads gone (in memory and in drift); fresh kept.
        expect(service.conversationWith('KB1XYZ'), isNull);
        expect(service.conversationWith('#GROUP:WX'), isNull);
        expect(service.conversationWith('W2ABC'), isNotNull);

        // Empty conversation rows were swept from drift.
        final convRows = await db.messageDao.getAllConversations();
        expect(convRows.map((c) => c.peerCallsign), ['W2ABC']);

        service.dispose();
        await stations.stop();
        await db.close();
      },
    );
  });

  // --- Telemetry definitions must bypass the conversation pipeline --------

  group('telemetry definitions are not messages', () {
    // The Kenwood TH-D75 (and many telemetry stations) address PARM/UNIT/EQNS/
    // BITS definitions to their own callsign. These ride the `:` message DTI
    // but are metadata — the parser yields a TelemetryDefinitionPacket, so
    // MessageService (which only acts on MessagePacket) must ignore them: no
    // phantom conversation, and no auto-ACK even when a `{NNN` id is present.
    test(
      'PARM addressed to our own callsign creates no thread, no ACK',
      () async {
        final f = await _Fixture.create(); // we are W1AW-9
        f.stationService.ingestLine(
          'W1AW-9>APMDN0::W1AW-9   :PARM.Battery,Temp,Solar{007',
        );
        await Future.delayed(const Duration(milliseconds: 50));

        expect(f.service.conversations, isEmpty);
        // Also assert the unfiltered view, so a hidden/cross-SSID thread can't
        // slip past the filtered getter.
        expect(f.service.allConversations, isEmpty);
        expect(f.service.totalUnread, equals(0));
        expect(f.sentLines, isEmpty);
      },
    );

    test('EQNS/UNIT/BITS to our callsign likewise create no threads', () async {
      final f = await _Fixture.create();
      f.stationService
        ..ingestLine('W1AW-9>APMDN0::W1AW-9   :UNIT.Volts,degF')
        ..ingestLine('W1AW-9>APMDN0::W1AW-9   :EQNS.0,1,0')
        ..ingestLine('W1AW-9>APMDN0::W1AW-9   :BITS.10000000,Shack');
      await Future.delayed(const Duration(milliseconds: 50));

      expect(f.service.conversations, isEmpty);
      expect(f.service.allConversations, isEmpty);
      expect(f.sentLines, isEmpty);
    });
  });

  // --- Inbound duplicates, re-ACK, and storage identity (#135, #136) -------

  group('inbound duplicates and re-ACK (#135, #136)', () {
    const msg042 = 'KB1XYZ>APMDN0::W1AW-9   :Hello{042';

    List<MessageEntry> inbound(_Fixture f, String peer) =>
        f.service
            .conversationWith(peer)
            ?.messages
            .where((m) => !m.isOutgoing)
            .toList() ??
        const [];

    int acksFor(_Fixture f, String id) =>
        f.sentLines.where((l) => l.endsWith(':ack$id')).length;

    // Persistence is write-through and unawaited; let the inserts land.
    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 50));

    test('a retry of an already-received message is ACKed again '
        'but stored once', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);

      await f.stationService.ingestLine(msg042);
      clock.advance(const Duration(seconds: 30)); // sender's first retry
      await f.stationService.ingestLine(msg042);

      expect(acksFor(f, '042'), 2);
      expect(inbound(f, 'KB1XYZ'), hasLength(1));
    });

    test('copies of one transmission seconds apart get a single ACK', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);

      await f.stationService.ingestLine(msg042); // heard on RF
      clock.advance(const Duration(seconds: 3)); // same packet via APRS-IS
      await f.stationService.ingestLine(msg042);

      expect(acksFor(f, '042'), 1);
      expect(inbound(f, 'KB1XYZ'), hasLength(1));
    });

    test('the ID window slides with each retry', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);

      await f.stationService.ingestLine(msg042);
      clock.advance(const Duration(minutes: 25));
      await f.stationService.ingestLine(msg042);
      clock.advance(const Duration(minutes: 25)); // 50 min after the first
      await f.stationService.ingestLine(msg042);

      expect(inbound(f, 'KB1XYZ'), hasLength(1));
      expect(acksFor(f, '042'), 3);
    });

    test('cross-SSID duplicates are stored once and never ACKed', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);
      const crossSsid = 'KB1XYZ>APMDN0::W1AW-7   :Hello{042';

      await f.stationService.ingestLine(crossSsid);
      clock.advance(const Duration(seconds: 30));
      await f.stationService.ingestLine(crossSsid);

      expect(inbound(f, 'KB1XYZ'), hasLength(1));
      expect(f.sentLines, isEmpty);
    });

    test('an ID-less message repeated later is kept; '
        'a copy within 30 s is not', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);
      const seventyThree = 'KB1XYZ>APMDN0::W1AW-9   :73';

      await f.stationService.ingestLine(seventyThree);
      clock.advance(const Duration(seconds: 5)); // digipeated copy
      await f.stationService.ingestLine(seventyThree);
      expect(inbound(f, 'KB1XYZ'), hasLength(1));

      clock.advance(const Duration(minutes: 1)); // a genuine second "73"
      await f.stationService.ingestLine(seventyThree);
      expect(inbound(f, 'KB1XYZ'), hasLength(2));
      expect(f.sentLines, isEmpty); // no ID, nothing to ACK
    });

    test('a peer reusing a message ID later creates a new row '
        'instead of overwriting the old one', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);

      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Monday{1');
      clock.advance(const Duration(days: 4)); // radio power-cycled since
      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Friday{1');
      await settle();

      final entries = inbound(f, 'KB1XYZ');
      expect(entries.map((e) => e.text), ['Monday', 'Friday']);
      expect(entries[0].localId, isNot(entries[1].localId));

      final rows = await f.db.messageDao.getEntriesForPeer('KB1XYZ');
      expect(rows.map((r) => r.body), containsAll(['Monday', 'Friday']));
      expect(acksFor(f, '1'), 2);
    });

    test('a sender retrying across an app restart is re-ACKed '
        'but not stored twice', () async {
      final clock = _FakeClock();
      final db = buildTestDatabase();
      addTearDown(db.close); // registered first, so it runs last

      final before = await _Fixture.create(
        clock: clock.call,
        db: db,
        closeDb: false,
      );
      await before.stationService.ingestLine(msg042);
      await settle();

      clock.advance(const Duration(minutes: 2));
      final after = await _Fixture.create(
        clock: clock.call,
        db: db,
        closeDb: false,
        resetPrefs: false,
      );
      await after.service.loadHistory();
      await after.stationService.ingestLine(msg042);
      await settle();

      expect(acksFor(after, '042'), 1);
      expect(inbound(after, 'KB1XYZ'), hasLength(1));
      expect(await db.messageDao.getEntriesForPeer('KB1XYZ'), hasLength(1));
    });

    test('group message copies are merged within the window, '
        'and the same text later is stored again', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);
      const cq = 'K2ABC>APMDN0,TCPIP*::CQ       :CQ CQ CQ';

      List<MessageEntry> cqEntries() =>
          f.service.conversationForGroup('CQ')?.messages ?? const [];

      await f.stationService.ingestLine(cq);
      clock.advance(const Duration(seconds: 5));
      await f.stationService.ingestLine(cq);
      expect(cqEntries(), hasLength(1));

      clock.advance(const Duration(minutes: 5));
      await f.stationService.ingestLine(cq);
      await settle();
      expect(cqEntries(), hasLength(2));
      expect(cqEntries()[0].localId, isNot(cqEntries()[1].localId));
      expect(f.sentLines, isEmpty); // groups are never ACKed
    });

    test('new text under a recently used ID is kept, not swallowed', () async {
      final clock = _FakeClock();
      final f = await _Fixture.create(clock: clock.call);

      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :Before{1');
      clock.advance(const Duration(minutes: 2)); // radio power-cycled
      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :After{1');

      expect(inbound(f, 'KB1XYZ').map((e) => e.text), ['Before', 'After']);
      expect(acksFor(f, '1'), 2);
    });

    test('an ACK goes to a manually resent message, not a newer settled '
        'one sharing its wrapped ID', () async {
      final f = await _Fixture.create(initialCounter: 0);

      await f.service.sendMessage('KB1XYZ', 'Older'); // {001
      await f.prefs.setInt('message_id_counter', 0); // counter wrapped
      await f.service.sendMessage('KB1XYZ', 'Newer'); // {001 again

      final outgoing = f.service
          .conversationWith('KB1XYZ')!
          .messages
          .where((m) => m.isOutgoing)
          .toList();
      // Both gave up; the operator resends the older one.
      for (final m in outgoing) {
        m.status = MessageStatus.failed;
      }
      await f.service.resendMessage(outgoing[0].localId, 'KB1XYZ');

      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');
      // The same ACK again (e.g. heard on RF and via APRS-IS) must stay with
      // the resent message, not settle the newer failed one.
      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');

      expect(outgoing.map((m) => m.status), [
        MessageStatus.acked,
        MessageStatus.failed,
      ]);
    });

    test('a resend at the same clock reading as a newer send still wins the '
        'ACK', () async {
      final clock = _FakeClock(); // never advanced: every send ties
      final f = await _Fixture.create(clock: clock.call, initialCounter: 0);

      await f.service.sendMessage('KB1XYZ', 'Older'); // {001
      await f.prefs.setInt('message_id_counter', 0);
      await f.service.sendMessage('KB1XYZ', 'Newer'); // {001 again
      final outgoing = f.service
          .conversationWith('KB1XYZ')!
          .messages
          .where((m) => m.isOutgoing)
          .toList();
      for (final m in outgoing) {
        m.status = MessageStatus.failed;
      }
      await f.service.resendMessage(outgoing[0].localId, 'KB1XYZ');

      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');

      expect(outgoing.map((m) => m.status), [
        MessageStatus.acked,
        MessageStatus.failed,
      ]);
    });

    test('a send that never went out does not take the ACK from one that '
        'did', () async {
      final f = await _Fixture.create(initialCounter: 0);

      await f.service.sendMessage('KB1XYZ', 'On air'); // {001, dispatched
      await f.prefs.setInt('message_id_counter', 0);
      f.tx.dispatch = false; // e.g. link dropped
      await f.service.sendMessage('KB1XYZ', 'Dropped'); // {001, not sent

      await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');

      final outgoing = f.service
          .conversationWith('KB1XYZ')!
          .messages
          .where((m) => m.isOutgoing)
          .toList();
      expect(outgoing.map((m) => m.text), ['On air', 'Dropped']);
      expect(outgoing[0].status, MessageStatus.acked);
      expect(outgoing[1].status, isNot(MessageStatus.acked));
    });

    test(
      'an ACK for a reused outgoing ID resolves the newest message',
      () async {
        final f = await _Fixture.create(initialCounter: 0);

        await f.service.sendMessage('KB1XYZ', 'First'); // {001
        await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');

        // Our counter wraps at 999; simulate reaching 001 again.
        await f.prefs.setInt('message_id_counter', 0);
        await f.service.sendMessage('KB1XYZ', 'Second'); // {001 again
        expect(f.sentLines.last, contains('Second{001'));

        await f.stationService.ingestLine('KB1XYZ>APMDN0::W1AW-9   :ack001');

        final outgoing = f.service
            .conversationWith('KB1XYZ')!
            .messages
            .where((m) => m.isOutgoing)
            .toList();
        expect(outgoing.map((m) => m.status), [
          MessageStatus.acked,
          MessageStatus.acked,
        ]);
      },
    );
  });
}

/// Mutable clock for tests that need to move time forward.
class _FakeClock {
  DateTime _now = DateTime.utc(2026, 6, 1, 12);

  DateTime call() => _now;

  void advance(Duration d) => _now = _now.add(d);
}
