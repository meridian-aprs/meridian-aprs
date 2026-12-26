/// Tests for `MessageService.sendGroupMessage` (v0.17 PR 4, ADR-056).
///
/// Verifies wire-format, digipeater path override, no wire ID, and own-SSID
/// echo into the group conversation.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meridian_aprs/core/connection/connection_registry.dart';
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

class _SendCapture {
  _SendCapture(this.line, this.digipeaterPath, this.forceVia);
  final String line;
  final List<String>? digipeaterPath;
  final ConnectionType? forceVia;
}

class _CapturingTxService extends TxService {
  _CapturingTxService(super.registry, super.settings, this.sends);
  final List<_SendCapture> sends;

  /// Null: send works. False: nothing connected. True: the connection drops.
  bool? failByThrowing;

  @override
  Future<bool> sendLine(
    String aprsLine, {
    ConnectionType? forceVia,
    List<String>? digipeaterPath,
  }) async {
    if (failByThrowing == true) throw StateError('dropped mid-send');
    if (failByThrowing == false) return false;
    sends.add(_SendCapture(aprsLine, digipeaterPath, forceVia));
    return true;
  }
}

Future<MessageService> _buildService({
  required List<_SendCapture> sends,
}) async => (await _build(sends)).service;

Future<
  ({
    MessageService service,
    _CapturingTxService tx,
    Future<MessageService> Function() restart,
  })
>
_build(List<_SendCapture> sends) async {
  SharedPreferences.setMockInitialValues({
    'user_callsign': 'W1ABC',
    'user_ssid': 7,
    'user_is_licensed': true,
  });
  final prefs = await SharedPreferences.getInstance();
  final settings = StationSettingsService(
    prefs,
    store: FakeSecureCredentialStore(),
  );
  final registry = ConnectionRegistry();
  final tx = _CapturingTxService(registry, settings, sends);
  final db = buildTestDatabase();

  final groups = GroupSubscriptionService(prefs: prefs);
  await groups.load();
  final bulletinSubs = BulletinSubscriptionService(prefs: prefs);
  await bulletinSubs.load();
  final bulletins = BulletinService(
    subscriptions: bulletinSubs,
    bulletinDao: db.bulletinDao,
    prefs: prefs,
  );
  await bulletins.load();

  final stationService = StationService(
    stationDao: db.stationDao,
    packetDao: db.packetDao,
  );
  addTearDown(() async {
    await stationService.stop();
    await db.close();
  });

  MessageService create() => MessageService(
    settings,
    tx,
    stationService,
    groupSubscriptions: groups,
    bulletins: bulletins,
    messageDao: db.messageDao,
  );
  return (
    service: create(),
    tx: tx,
    restart: () async {
      final service = create();
      await service.loadHistory();
      return service;
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('encodes group message with correct pad and no wire ID', () async {
    final sends = <_SendCapture>[];
    final service = await _buildService(sends: sends);
    await service.sendGroupMessage('CQ', 'CQ CQ — anyone on freq?');

    expect(sends, hasLength(1));
    final line = sends.first.line;
    expect(line, contains('::CQ       :CQ CQ — anyone on freq?'));
    // No wire ID — groups are never ACKed.
    expect(line, isNot(contains('{')));
  });

  test('threads digipeater path override through to sendLine', () async {
    final sends = <_SendCapture>[];
    final service = await _buildService(sends: sends);
    await service.sendGroupMessage(
      'CLUB',
      'Net starting',
      rfPath: const ['WIDE1-1', 'WIDE2-1'],
    );
    expect(sends.first.digipeaterPath, ['WIDE1-1', 'WIDE2-1']);
  });

  test('null rfPath passes null through (encoder default applies)', () async {
    final sends = <_SendCapture>[];
    final service = await _buildService(sends: sends);
    await service.sendGroupMessage('CQ', 'x');
    expect(sends.first.digipeaterPath, isNull);
  });

  test('appends own-SSID echo to the group conversation', () async {
    final sends = <_SendCapture>[];
    final service = await _buildService(sends: sends);
    await service.sendGroupMessage('CQ', 'hello group');

    final conv = service.conversationForGroup('CQ');
    expect(conv, isNotNull);
    expect(conv!.messages, hasLength(1));
    final entry = conv.messages.first;
    expect(entry.isOutgoing, isTrue);
    expect(entry.text, 'hello group');
    expect(entry.category, MessageCategory.group);
    expect(entry.groupName, 'CQ');
    // No wire ID — mirrors the wire format.
    expect(entry.wireId, isNull);
    // Marked as delivered (no ACK to wait for).
    expect(entry.status, MessageStatus.acked);
  });

  test('empty group name is a no-op', () async {
    final sends = <_SendCapture>[];
    final service = await _buildService(sends: sends);
    await service.sendGroupMessage('', 'x');
    expect(sends, isEmpty);
  });

  test('uppercases the group name before encoding', () async {
    final sends = <_SendCapture>[];
    final service = await _buildService(sends: sends);
    await service.sendGroupMessage('cq', 'x');
    expect(sends.first.line, contains('::CQ       :x'));
  });

  for (final throws in [true, false]) {
    final how = throws ? 'the connection drops mid-send' : 'nothing takes it';

    test('a group message is kept as failed when $how (#159)', () async {
      final f = await _build([]);
      f.tx.failByThrowing = throws;
      await f.service.sendGroupMessage('CQ', 'hello');

      final entry = f.service.conversationForGroup('CQ')!.messages.single;
      expect(entry.status, MessageStatus.failed);

      final reloaded = (await f.restart()).conversationForGroup('CQ')!;
      expect(reloaded.messages.single.text, 'hello');
      expect(reloaded.messages.single.status, MessageStatus.failed);
    });

    test('a direct message is kept for retry when $how (#159)', () async {
      final f = await _build([]);
      addTearDown(f.service.dispose);
      f.tx.failByThrowing = throws;
      await f.service.sendMessage('K9XYZ', 'hello');

      final entry = f.service.conversationWith('K9XYZ')!.messages.single;
      expect(entry.status, MessageStatus.pending);
      final reloaded = (await f.restart()).conversationWith('K9XYZ')!;
      expect(reloaded.messages.single.text, 'hello');
    });
  }

  test('a failed group message can be resent, once', () async {
    final sends = <_SendCapture>[];
    final f = await _build(sends);
    f.tx.failByThrowing = true;
    await f.service.sendGroupMessage('CQ', 'hello');
    final entry = f.service.conversationForGroup('CQ')!.messages.single;

    // Still down: stays failed.
    await f.service.resendGroupMessage(entry.localId, 'CQ');
    expect(entry.status, MessageStatus.failed);

    f.tx.failByThrowing = null;
    await Future.wait([
      f.service.resendGroupMessage(entry.localId, 'cq', rfPath: ['WIDE1-1']),
      f.service.resendGroupMessage(entry.localId, 'cq', rfPath: ['WIDE1-1']),
    ]);
    expect(entry.status, MessageStatus.acked);
    expect(sends.single.line, contains('::CQ       :hello'));
    expect(sends.single.digipeaterPath, ['WIDE1-1']);

    final reloaded = (await f.restart()).conversationForGroup('CQ')!;
    expect(reloaded.messages.single.status, MessageStatus.acked);
  });
}
