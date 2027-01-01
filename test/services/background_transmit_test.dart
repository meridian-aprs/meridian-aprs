/// Background-isolate TX parity (#138, ADR-075): both halves of the transmit
/// IPC, wired together with fake connections.
library;

import 'package:drift/drift.dart' show Value;
import 'package:flutter_foreground_task/flutter_foreground_task.dart'
    show TaskStarter;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meridian_aprs/config/app_version.dart';
import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/core/credentials/credential_key.dart';
import 'package:meridian_aprs/core/packet/aprs_packet.dart';
import 'package:meridian_aprs/database/meridian_database.dart';
import 'package:meridian_aprs/services/background_log.dart';
import 'package:meridian_aprs/services/background_service_manager.dart';
import 'package:meridian_aprs/services/beaconing_service.dart';
import 'package:meridian_aprs/services/meridian_connection_task.dart';
import 'package:meridian_aprs/services/station_settings_service.dart';
import 'package:meridian_aprs/services/tx_service.dart';

import '../helpers/fake_meridian_connection.dart';
import '../helpers/fake_secure_credential_store.dart';
import '../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ConnectionRegistry registry;
  late Map<ConnectionType, FakeMeridianConnection> conns;
  late BackgroundServiceManager manager;
  late MeridianConnectionTask task;
  late List<Map<dynamic, dynamic>> toMain;
  Future<void> Function()? duringLogin;
  late List<(String, PacketSource)> logged;
  late (String?, String?) shown; // Notification title and text.
  late List<({String host, int port, String login, String line})> oneShots;

  /// [mainAlive] false simulates Android having ended the app but not the
  /// service.
  Future<void> build({
    Map<String, Object> prefs = const {},
    Set<ConnectionType> connected = const {},
    Set<ConnectionType> beaconingOff = const {},
    bool mainAlive = true,
  }) async {
    SharedPreferences.setMockInitialValues({
      'user_callsign': 'W1AW',
      'user_ssid': 9,
      'user_is_licensed': true,
      'user_location_source': 1,
      'user_manual_lat': 40.0,
      'user_manual_lon': -75.0,
      'beacon_mode': BeaconMode.manual.index, // No timers in tests.
      ...prefs,
    });
    final store = FakeSecureCredentialStore();
    await store.write(CredentialKey.aprsIsPasscode, '12345');
    final settings = StationSettingsService(
      await SharedPreferences.getInstance(),
      store: store,
    );
    registry = ConnectionRegistry();
    conns = {};
    for (final type in ConnectionType.values) {
      final c = FakeMeridianConnection(
        id: type.name,
        displayName: type.name,
        type: type,
      );
      registry.register(c);
      conns[type] = c;
      if (connected.contains(type)) c.setStatus(ConnectionStatus.connected);
      if (beaconingOff.contains(type)) await c.setBeaconingEnabled(false);
    }
    logged = [];
    final tx = TxService(
      registry,
      settings,
      onSent: (line, source) => logged.add((line, source)),
    );
    manager = BackgroundServiceManager(
      registry: registry,
      beaconing: BeaconingService(settings, tx),
      tx: tx,
      sendToTask: (data) => task.onReceiveData(data),
      onFallbackSent: (line) => logged.add((line, PacketSource.aprsIs)),
    );
    toMain = [];
    shown = (null, null);
    duringLogin = null;
    oneShots = [];
    task = MeridianConnectionTask(
      credentialStore: store,
      updateNotification: ({title, text}) async =>
          shown = (title ?? shown.$1, text ?? shown.$2),
      ackTimeout: Duration(milliseconds: mainAlive ? 5000 : 20),
      sendToMain: (data) {
        toMain.add(data as Map);
        if (mainAlive) manager.debugDispatchTaskData(data);
      },
      oneShotSender:
          ({
            required host,
            required port,
            required loginLine,
            required line,
            required stillAllowed,
          }) async {
            await duringLogin?.call();
            if (!await stillAllowed()) throw StateError('not allowed');
            oneShots.add((
              host: host,
              port: port,
              login: loginLine,
              line: line,
            ));
          },
    );
  }

  Future<void> beacon() async {
    task.onReceiveData({'type': 'start_beaconing', 'last_beacon_ts': 0});
    await task.debugSendBeacon();
  }

  Set<ConnectionType> sentOn() => {
    for (final e in conns.entries)
      if (e.value.lastSentLine != null) e.key,
  };

  Future<bool> recorded() async =>
      (await SharedPreferences.getInstance()).getInt('bg_last_beacon_ts') !=
      null;

  bool reported(String type) => toMain.any((m) => m['type'] == type);

  group('service started by Android', () {
    const wasBeaconing = <String, Object>{
      'beaconing_active': true,
      'beacon_mode': 1, // auto
      'beacon_interval_s': 600,
    };

    /// Long enough for the main isolate to be taken for gone.
    Future<void> restart([TaskStarter starter = TaskStarter.system]) async {
      await task.onStart(DateTime.now(), starter);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      addTearDown(() => task.onDestroy(DateTime.now(), false));
    }

    test('continues beaconing over APRS-IS without the app', () async {
      await build(
        mainAlive: false,
        prefs: {...wasBeaconing, 'aprs_is_auto_connect': true},
      );
      await restart();
      expect(task.debugWantsBeaconing, isTrue);
      expect(task.debugBeaconTimer, isNotNull);

      await task.debugSendBeacon();
      expect(oneShots, hasLength(1));
      expect(shown.$1, 'Meridian — Beaconing via APRS-IS');
    });

    for (final (what, prefs) in <(String, Map<String, Object>)>[
      ('beaconing was off', {...wasBeaconing, 'beaconing_active': false}),
      ('the mode is manual', {...wasBeaconing, 'beacon_mode': 0}),
      ('the user is unlicensed', {...wasBeaconing, 'user_is_licensed': false}),
    ]) {
      test('does not beacon if $what', () async {
        await build(mainAlive: false, prefs: prefs);
        await restart();
        expect(task.debugWantsBeaconing, isFalse);
        expect(task.debugBeaconTimer, isNull);
        expect(shown, (
          'Meridian — Not connected',
          'Open Meridian to reconnect.',
        ));
      });
    }

    test('leaves beaconing to the app if it is running', () async {
      await build(prefs: wasBeaconing);
      await restart();
      expect(reported('task_restarted'), isTrue);
      expect(task.debugWantsBeaconing, isFalse);
      expect(shown, (null, null));
    });

    test('hands over when the app is opened', () async {
      await build(mainAlive: false, prefs: wasBeaconing);
      await restart();
      expect(task.debugWantsBeaconing, isTrue);
      manager.debugReclaimBeaconing();
      expect(task.debugWantsBeaconing, isFalse);
      expect(task.debugBeaconTimer, isNull);
    });

    test('a start by the app waits to be told', () async {
      await build(mainAlive: false, prefs: wasBeaconing);
      await restart(TaskStarter.developer);
      expect(reported('task_restarted'), isFalse);
      expect(task.debugWantsBeaconing, isFalse);
    });
  });

  group('beacon, main isolate alive', () {
    test('Classic BT is the only enabled connection', () async {
      const others = {
        ConnectionType.aprsIs,
        ConnectionType.bleTnc,
        ConnectionType.serialTnc,
      };
      await build(
        prefs: {
          for (final t in others) t.beaconingPrefsKey: false,
          'beacon_enabled_classic_bt_tnc': true,
        },
        connected: ConnectionType.values.toSet(),
        beaconingOff: others,
      );
      await beacon();
      expect(sentOn(), {ConnectionType.classicBtTnc});
      expect(await recorded(), isTrue);
    });

    test('BLE only: logged once, as BLE, never as APRS-IS', () async {
      await build(connected: {ConnectionType.bleTnc});
      await beacon();
      await pumpEventQueue();
      expect(logged.map((e) => e.$2), [PacketSource.bleTnc]);
    });

    test('skips a connected TNC with beaconing off', () async {
      await build(
        connected: {ConnectionType.serialTnc, ConnectionType.bleTnc},
        beaconingOff: {ConnectionType.serialTnc},
      );
      await beacon();
      expect(sentOn(), {ConnectionType.bleTnc});
    });

    test('nothing eligible: not sent, not reported, no fallback', () async {
      await build(
        prefs: {'aprs_is_auto_connect': true},
        connected: {ConnectionType.serialTnc},
        beaconingOff: {ConnectionType.serialTnc},
      );
      await beacon();
      expect(sentOn(), isEmpty);
      expect(oneShots, isEmpty);
      expect(await recorded(), isFalse);
    });

    test('APRS-IS uses the persistent connection, no second login', () async {
      await build(connected: {ConnectionType.aprsIs});
      await beacon();
      expect(sentOn(), {ConnectionType.aprsIs});
      expect(oneShots, isEmpty);
    });

    test('a failed send is not recorded and does not fall back', () async {
      await build(
        prefs: {'aprs_is_auto_connect': true},
        connected: {ConnectionType.bleTnc},
      );
      conns[ConnectionType.bleTnc]!.onSend = () async => throw StateError('x');
      await beacon();
      expect(await recorded(), isFalse);
      expect(oneShots, isEmpty);
    });

    test('a connection switched off mid-send is skipped', () async {
      await build(
        connected: {ConnectionType.bleTnc, ConnectionType.classicBtTnc},
      );
      conns[ConnectionType.bleTnc]!.onSend = () =>
          conns[ConnectionType.classicBtTnc]!.setBeaconingEnabled(false);
      await beacon();
      expect(sentOn(), {ConnectionType.bleTnc});
    });

    test('requests expire well before the task gives up on the ack', () async {
      await build(connected: {ConnectionType.aprsIs});
      final before = DateTime.now().millisecondsSinceEpoch;
      await beacon();
      final request = toMain.firstWhere((m) => m['type'] == 'transmit_beacon');
      // Ack timeout is 5 s here; the request must die at about half that.
      expect((request['expires_ms'] as int) - before, lessThan(4000));
    });

    test('unlicensed never asks to transmit', () async {
      await build(
        prefs: {'user_is_licensed': false},
        connected: ConnectionType.values.toSet(),
      );
      await beacon();
      expect(toMain, isEmpty);
      expect(sentOn(), isEmpty);
    });

    test('main isolate refuses requests when unlicensed', () async {
      await build(
        prefs: {'user_is_licensed': false},
        connected: ConnectionType.values.toSet(),
      );
      final expires = DateTime.now().millisecondsSinceEpoch + 10000;
      manager.debugDispatchTaskData({
        'type': 'transmit_beacon',
        'id': 0,
        'expires_ms': expires,
        'aprs_line': 'X',
      });
      manager.debugDispatchTaskData({
        'type': 'transmit_bulletin',
        'id': 1,
        'expires_ms': expires,
        'aprs_line': 'X',
        'via_rf': true,
        'via_aprs_is': true,
      });
      await pumpEventQueue();
      expect(sentOn(), isEmpty);
    });

    test('main isolate drops an expired request', () async {
      await build(connected: {ConnectionType.aprsIs});
      manager.debugDispatchTaskData({
        'type': 'transmit_beacon',
        'id': 0,
        'expires_ms': DateTime.now().millisecondsSinceEpoch - 1,
        'aprs_line': 'X',
      });
      await pumpEventQueue();
      expect(sentOn(), isEmpty);
    });
  });

  group('beacon, main isolate gone', () {
    test('uses configured server, app version and passcode', () async {
      await build(
        mainAlive: false,
        prefs: {
          'aprs_is_auto_connect': true,
          'aprs_is_server_override': 'example.org:10152',
        },
      );
      await beacon();
      expect(oneShots.single.host, 'example.org');
      expect(reported('aprs_is_fallback_sent'), isTrue);
      expect(oneShots.single.port, 10152);
      expect(
        oneShots.single.login,
        'user W1AW-9 pass 12345 vers meridian-aprs $kAppVersion\r\n',
      );
      expect(await recorded(), isTrue);
    });

    test('no fallback when the user disconnected APRS-IS', () async {
      await build(mainAlive: false, prefs: {'aprs_is_auto_connect': false});
      await beacon();
      expect(oneShots, isEmpty);
      expect(await recorded(), isFalse);
    });

    test('no fallback without a valid callsign', () async {
      await build(
        mainAlive: false,
        prefs: {'aprs_is_auto_connect': true, 'user_callsign': 'N0CALL'},
      );
      await beacon();
      expect(oneShots, isEmpty);
      expect(await recorded(), isFalse);
    });

    test('no fallback when APRS-IS beaconing is off', () async {
      await build(
        mainAlive: false,
        prefs: {'aprs_is_auto_connect': true, 'beacon_enabled_aprs_is': false},
      );
      await beacon();
      expect(oneShots, isEmpty);
    });

    test('no fallback when settings change while awaiting the ack', () async {
      for (final change in <String, bool>{
        'aprs_is_auto_connect': false,
        'beacon_enabled_aprs_is': false,
        'user_is_licensed': false,
      }.entries) {
        await build(mainAlive: false, prefs: {'aprs_is_auto_connect': true});
        final pending = beacon();
        await pumpEventQueue(times: 5);
        expect(reported('transmit_beacon'), isTrue);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(change.key, change.value);
        await pending;
        expect(oneShots, isEmpty, reason: change.key);
      }
    });

    test('license or identity changed during login stops the send', () async {
      for (final change in <Future<void> Function(SharedPreferences)>[
        (p) => p.setBool('user_is_licensed', false),
        (p) => p.setString('user_callsign', 'N1CALL'),
      ]) {
        await build(mainAlive: false, prefs: {'aprs_is_auto_connect': true});
        duringLogin = () async => change(await SharedPreferences.getInstance());
        await beacon();
        expect(oneShots, isEmpty);
        expect(await recorded(), isFalse);
      }
    });

    test('a reply meant for an earlier task instance is ignored', () async {
      await build(mainAlive: false, prefs: {'aprs_is_auto_connect': false});
      final pending = beacon();
      await pumpEventQueue(times: 5);
      task.onReceiveData({'type': 'transmit_ack', 'id': 0, 'accepted': true});
      task.onReceiveData({'type': 'transmit_result', 'id': 0, 'sent': true});
      await pending;
      expect(await recorded(), isFalse);
    });

    test('no fallback when beaconing stops while awaiting the ack', () async {
      await build(mainAlive: false, prefs: {'aprs_is_auto_connect': true});
      final pending = beacon();
      await pumpEventQueue(times: 5);
      expect(reported('transmit_beacon'), isTrue);
      task.onReceiveData({'type': 'stop_beaconing'});
      await pending;
      expect(oneShots, isEmpty);
    });
  });

  group('notification (#158)', () {
    const notConnected = 'Meridian — Not connected';
    const stopped = 'Beaconing stopped. Open Meridian to resume.';

    /// A heartbeat, and the notification update it starts.
    Future<void> heartbeat() async {
      task.onRepeatEvent(DateTime.now());
      await pumpEventQueue();
    }

    Future<void> startBeaconing() async {
      task.onReceiveData({
        'type': 'start_beaconing',
        'last_beacon_ts': DateTime.now().millisecondsSinceEpoch,
      });
      await pumpEventQueue();
      addTearDown(() => task.onReceiveData({'type': 'stop_beaconing'}));
    }

    final auto = {'beacon_mode': BeaconMode.auto.index};

    test('main isolate alive: only the text is updated', () async {
      await build(prefs: auto, connected: {ConnectionType.bleTnc});
      await startBeaconing();
      for (var i = 0; i < 3; i++) {
        await heartbeat();
      }
      expect(shown, (null, 'Beaconing · Last beacon: just now'));
    });

    test('a restarted app takes beaconing back from the service', () async {
      await build(prefs: auto, connected: {ConnectionType.bleTnc});
      await startBeaconing();
      expect(task.debugWantsBeaconing, isTrue);
      manager.debugReclaimBeaconing();
      expect(task.debugWantsBeaconing, isFalse);
    });

    test('unlicensed while beaconing: receive only', () async {
      await build(
        prefs: {...auto, 'user_is_licensed': false},
        connected: {ConnectionType.bleTnc},
      );
      await startBeaconing();
      await heartbeat();
      expect(shown, (null, 'Receive only'));
    });

    test('main isolate gone, no fallback: says beaconing stopped', () async {
      await build(
        mainAlive: false,
        prefs: {...auto, 'aprs_is_auto_connect': false},
      );
      await startBeaconing();
      await heartbeat(); // The first unanswered check could just be late.
      expect(shown.$1, isNull);
      await heartbeat();
      expect(shown, (notConnected, stopped));
    });

    test('an unanswered beacon shows it right away', () async {
      await build(
        mainAlive: false,
        prefs: {...auto, 'aprs_is_auto_connect': false},
      );
      await startBeaconing();
      await task.debugSendBeacon();
      expect(shown, (notConnected, stopped));
    });

    test('main isolate gone, fallback in use: says APRS-IS', () async {
      await build(
        mainAlive: false,
        prefs: {...auto, 'aprs_is_auto_connect': true},
      );
      await startBeaconing();
      await task.debugSendBeacon();
      expect(oneShots, hasLength(1));
      expect(shown, (
        'Meridian — Beaconing via APRS-IS',
        'Last beacon: just now',
      ));
    });

    test('main isolate gone without beaconing: just not connected', () async {
      await build(mainAlive: false);
      await heartbeat();
      await heartbeat();
      expect(shown, (notConnected, 'Open Meridian to reconnect.'));
    });

    test('main isolate gone after it paused beaconing: carries on', () async {
      // The night of 2026-12-31 (#100): the connection dropped, so the app
      // paused beaconing, and was gone before it could reconnect.
      await build(
        mainAlive: false,
        prefs: {
          ...auto,
          'beaconing_active': true,
          'aprs_is_auto_connect': true,
        },
      );
      await startBeaconing();
      task.onReceiveData({'type': 'stop_beaconing'});
      await heartbeat();
      expect(task.debugWantsBeaconing, isFalse);
      await heartbeat();
      expect(task.debugWantsBeaconing, isTrue);
      expect(task.debugBeaconTimer, isNotNull);
      await task.debugSendBeacon();
      expect(oneShots, hasLength(1));
      final log = await BackgroundLog.read();
      expect(log.skip(log.length - 4).map((l) => l.substring(20)), [
        'told to beacon',
        'told to stop beaconing',
        'the app does not answer',
        'beaconing without the app',
      ]);
    });

    test('a reconnect does not bring the next beacon forward', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await build(
        prefs: {
          ...auto,
          'beacon_interval_s': 600,
          'bg_last_beacon_ts': now - 60000,
        },
        connected: {ConnectionType.bleTnc},
      );
      // What the app knows: its own last beacon, hours ago.
      task.onReceiveData({
        'type': 'start_beaconing',
        'last_beacon_ts': now - 7200000,
      });
      addTearDown(() => task.onReceiveData({'type': 'stop_beaconing'}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(task.debugBeaconTimer?.isActive, isTrue);
      expect(reported('transmit_beacon'), isFalse);
      await heartbeat();
      expect(shown.$2, 'Beaconing · Last beacon: 1m ago');
    });

    test('main isolate gone after the user stopped: stays off', () async {
      await build(
        mainAlive: false,
        prefs: {
          ...auto,
          'beaconing_active': false,
          'aprs_is_auto_connect': true,
        },
      );
      await heartbeat();
      await heartbeat();
      expect(task.debugWantsBeaconing, isFalse);
    });

    test('a main isolate that was only slow takes beaconing back', () async {
      await build(
        mainAlive: false,
        prefs: {
          ...auto,
          'beaconing_active': true,
          'aprs_is_auto_connect': true,
        },
      );
      await heartbeat();
      await heartbeat();
      expect(task.debugWantsBeaconing, isTrue);
      // In the foreground, where the app beacons by itself.
      manager.debugDispatchTaskData(toMain.last);
      expect(toMain.last['main_gone'], isTrue);
      expect(task.debugWantsBeaconing, isFalse);
      expect(task.debugBeaconTimer, isNull);
    });

    test('hands the notification back when the main isolate answers', () async {
      await build(mainAlive: false);
      await heartbeat();
      await heartbeat();
      await heartbeat();
      expect(toMain.last['main_gone'], isTrue);
      task.onReceiveData({'type': 'main_alive'});
      await heartbeat();
      expect(toMain.last['main_gone'], isFalse);
    });
  });

  group('bulletins', () {
    late MeridianDatabase db;
    setUp(() => db = buildTestDatabase());
    tearDown(() => db.close());

    Future<int> tick({bool viaRf = true, bool viaAprsIs = true}) async {
      await db
          .into(db.outgoingBulletins)
          .insert(
            OutgoingBulletinsCompanion.insert(
              addressee: 'BLN0',
              body: 'hello',
              intervalSeconds: 0,
              createdAt: 0,
              viaRf: Value(viaRf),
              viaAprsIs: Value(viaAprsIs),
            ),
          );
      await task.debugProcessBulletins(db);
      return (await db.bulletinDao.getAllOutgoing()).single.transmissionCount;
    }

    test('go out on both transports, with the RF path', () async {
      await build(
        prefs: {'messaging_bulletin_path': 'WIDE2-1'},
        connected: {ConnectionType.aprsIs, ConnectionType.classicBtTnc},
      );
      expect(await tick(), 1);
      expect(sentOn(), {ConnectionType.aprsIs, ConnectionType.classicBtTnc});
      expect(conns[ConnectionType.classicBtTnc]!.lastSentDigipeaterPath, [
        'WIDE2-1',
      ]);
      expect(oneShots, isEmpty);
      expect(logged.map((e) => e.$2).toSet(), {
        PacketSource.aprsIs,
        PacketSource.classicBtTnc,
      });
      expect(logged, hasLength(2));
    });

    test('are not recorded as sent when nothing suitable is up', () async {
      await build(connected: {ConnectionType.aprsIs});
      expect(await tick(viaAprsIs: false), 0);
      expect(sentOn(), isEmpty);
    });

    test('are not recorded when the send fails', () async {
      await build(connected: {ConnectionType.bleTnc});
      conns[ConnectionType.bleTnc]!.onSend = () async => throw StateError('x');
      expect(await tick(), 0);
    });

    test('an edit during the send keeps its own transmission slot', () async {
      await build(connected: {ConnectionType.bleTnc});
      conns[ConnectionType.bleTnc]!.onSend = () async {
        final row = (await db.bulletinDao.getAllOutgoing()).single;
        await db.bulletinDao.updateOutgoingContent(id: row.id, body: 'new');
      };
      expect(await tick(), 0);
    });

    test('are not sent or recorded when unlicensed', () async {
      await build(
        prefs: {'user_is_licensed': false},
        connected: ConnectionType.values.toSet(),
      );
      expect(await tick(), 0);
      expect(toMain, isEmpty);
    });
  });
}
