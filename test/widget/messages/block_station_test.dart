/// Blocking a station (ADR-081), through the services and the screens.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meridian_aprs/core/connection/connection_registry.dart';
import 'package:meridian_aprs/models/notification_preferences.dart';
import 'package:meridian_aprs/screens/bulletin_detail_screen.dart';
import 'package:meridian_aprs/screens/group_channel_screen.dart';
import 'package:meridian_aprs/screens/message_thread_screen.dart';
import 'package:meridian_aprs/services/bulletin_service.dart';
import 'package:meridian_aprs/services/bulletin_subscription_service.dart';
import 'package:meridian_aprs/services/group_subscription_service.dart';
import 'package:meridian_aprs/services/message_service.dart';
import 'package:meridian_aprs/services/messaging_settings_service.dart';
import 'package:meridian_aprs/services/notification_service.dart';
import 'package:meridian_aprs/services/station_service.dart';
import 'package:meridian_aprs/services/station_settings_service.dart';
import 'package:meridian_aprs/services/tx_service.dart';
import 'package:meridian_aprs/ui/widgets/compose_message_sheet.dart';
import 'package:meridian_aprs/ui/widgets/in_app_banner_overlay.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_secure_credential_store.dart';
import '../../helpers/test_database.dart';

class _RecordingTx extends TxService {
  _RecordingTx(super.registry, super.settings);
  final sent = <String>[];

  @override
  Future<bool> sendLine(
    String line, {
    ConnectionType? forceVia,
    List<String>? digipeaterPath,
  }) async {
    sent.add(line);
    return true;
  }
}

class _Fixture {
  late final SharedPreferences prefs;
  late final StationService stations;
  late final StationSettingsService station;
  late final MessagingSettingsService settings;
  late final BulletinService bulletins;
  late final MessageService messages;
  late final NotificationService notifications;
  late final _RecordingTx tx;
  final banner = InAppBannerController();

  static Future<_Fixture> create() async {
    final f = _Fixture();
    SharedPreferences.setMockInitialValues({
      'user_callsign': 'W1AW',
      'user_ssid': 9,
      'user_is_licensed': true,
    });
    final prefs = f.prefs = await SharedPreferences.getInstance();
    f.station = StationSettingsService(
      prefs,
      store: FakeSecureCredentialStore(),
    );
    final db = buildTestDatabase();
    f.stations = StationService(
      stationDao: db.stationDao,
      packetDao: db.packetDao,
    );
    f.tx = _RecordingTx(ConnectionRegistry(), f.station);
    f.settings = MessagingSettingsService(prefs: prefs);
    await f.settings.load();
    final groups = GroupSubscriptionService(prefs: prefs);
    await groups.load();
    f.bulletins = BulletinService(
      subscriptions: BulletinSubscriptionService(prefs: prefs),
      bulletinDao: db.bulletinDao,
      messagingSettings: f.settings,
      prefs: prefs,
    );
    f.messages = MessageService(
      f.station,
      f.tx,
      f.stations,
      groupSubscriptions: groups,
      bulletins: f.bulletins,
      messageDao: db.messageDao,
      messagingSettings: f.settings,
    );
    f.groups = groups;
    f.notifications = NotificationService(
      messageService: f.messages,
      prefs: prefs,
      navigatorKey: GlobalKey<NavigatorState>(),
      bannerController: f.banner,
    );
    await NotificationPreferences.defaults(optedIn: true).save(prefs);
    await f.notifications.setOptedIn(true);
    f.messages.addListener(f.notifications.handleMessageServiceChange);
    addTearDown(() async {
      f.messages.dispose();
      f.bulletins.dispose();
      await f.stations.stop();
      await db.close();
    });
    return f;
  }

  late final GroupSubscriptionService groups;

  Future<void> receive(String from, String to, String text) async {
    stations.ingestLine('$from>APMDN0::${to.padRight(9)}:$text');
    await pumpEventQueue();
  }

  Iterable<String> get acks => tx.sent.where((l) => l.contains(':ack'));

  Widget app(Widget child) => MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: station),
      ChangeNotifierProvider.value(value: settings),
      ChangeNotifierProvider.value(value: messages),
      ChangeNotifierProvider.value(value: bulletins),
      ChangeNotifierProvider.value(value: groups),
      ChangeNotifierProvider.value(value: notifications),
    ],
    child: MaterialApp(home: child),
  );
}

void main() {
  test('new messages from any SSID are ignored and not acknowledged', () async {
    final f = await _Fixture.create();
    await f.settings.blockStation('n0bad-5');
    await f.receive('N0BAD-7', 'W1AW-9', 'hi{001');
    await f.receive('N0BAD', 'CQ', 'hi all');
    await f.receive('N0BAD-1', 'BLN1', 'buy now');

    expect(f.messages.allConversations, isEmpty);
    expect(f.messages.groupConversations, isEmpty);
    expect(f.bulletins.allBulletins, isEmpty);
    expect(f.tx.sent, isEmpty);
    expect(f.banner.current, isNull);

    // A similar callsign is someone else.
    await f.receive('N0BADX', 'W1AW-9', 'hello{001');
    expect(f.messages.conversations.single.peerCallsign, 'N0BADX');
    expect(f.acks, hasLength(1));
  });

  test('older ones are hidden, not unread, and come back', () async {
    final f = await _Fixture.create();
    await f.receive('N0BAD-7', 'W1AW-9', 'one{001');
    await f.receive('N0BAD', 'CQ', 'two');
    await f.receive('K1OK', 'CQ', 'three');
    await f.receive('N0BAD-1', 'BLN1', 'four');
    expect(f.messages.totalUnread, 1);
    expect(f.messages.totalGroupUnread, 2);

    await f.settings.blockStation('N0BAD');
    final group = f.messages.conversationForGroup('CQ')!;
    expect(f.messages.conversations, isEmpty);
    expect(f.messages.totalUnread, 0);
    expect(f.messages.totalGroupUnread, 1);
    expect(f.messages.visibleMessages(group).single.text, 'three');
    expect(f.bulletins.bulletins, isEmpty);
    expect(f.bulletins.unreadCount, 0);

    f.banner.dismiss();
    await f.settings.unblockStation('N0BAD');
    expect(f.messages.conversations.single.messages.single.text, 'one');
    expect(f.messages.visibleMessages(group), hasLength(2));
    expect(f.bulletins.bulletins.single.body, 'four');
    expect(f.banner.current, isNull);
  });

  test('retries to it stop, and its ACK still counts', () async {
    final f = await _Fixture.create();
    await f.messages.sendMessage('N0BAD', 'one');
    await f.settings.blockStation('N0BAD');
    final sent = f.messages.conversationWith('N0BAD')!.messages.single;
    expect(sent.status, MessageStatus.cancelled);

    await f.receive('N0BAD', 'W1AW-9', 'ack${sent.wireId}');
    expect(sent.status, MessageStatus.acked);
  });

  test('the list is kept', () async {
    final f = await _Fixture.create();
    await f.settings.blockStation('N0BAD');
    final again = MessagingSettingsService(prefs: f.prefs);
    await again.load();
    expect(again.blockedStations, {'N0BAD'});
  });

  test('muting hides bulletins only', () async {
    final f = await _Fixture.create();
    await f.receive('N0LOUD-1', 'BLN1', 'before');
    await f.settings.addMutedBulletinSource('N0LOUD-1');
    await f.receive('N0LOUD-1', 'BLN2', 'after');
    await f.receive('N0LOUD-2', 'BLN3', 'other SSID');
    await f.receive('N0LOUD-1', 'W1AW-9', 'hi{001');
    expect(f.bulletins.bulletins.single.body, 'other SSID');
    expect(f.messages.conversations, hasLength(1));

    await f.settings.addMutedBulletinSource('N0LOUD');
    expect(f.bulletins.bulletins, isEmpty);
  });

  testWidgets('block and unblock from a conversation', (tester) async {
    final f = (await tester.runAsync(_Fixture.create))!;
    await tester.runAsync(() => f.receive('N0BAD-7', 'W1AW-9', 'rude{001'));
    await tester.pumpWidget(
      f.app(const MessageThreadScreen(peerCallsign: 'N0BAD-7')),
    );
    await tester.pump();
    expect(find.text('rude'), findsOneWidget);

    await tester.tap(find.byTooltip('Block'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('rude'), findsOneWidget);

    await tester.tap(find.byTooltip('Block'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Block'));
    await tester.pumpAndSettle();
    expect(find.text('rude'), findsNothing);
    expect(find.text('You blocked N0BAD.'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);

    await tester.tap(find.text('Unblock'));
    await tester.pumpAndSettle();
    expect(find.text('rude'), findsOneWidget);
  });

  testWidgets('block from a group message and a bulletin', (tester) async {
    final f = (await tester.runAsync(_Fixture.create))!;
    await tester.runAsync(() async {
      await f.receive('N0BAD', 'CQ', 'rude');
      await f.receive('K1OK', 'CQ', 'nice');
      await f.receive('N0SPAM', 'BLN1', 'buy now');
    });
    await tester.pumpWidget(f.app(const GroupChannelScreen(groupName: 'CQ')));
    await tester.pump();
    await tester.longPress(find.text('rude'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Block sender'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Block'));
    await tester.pumpAndSettle();
    expect(find.text('rude'), findsNothing);
    expect(find.text('nice'), findsOneWidget);

    await tester.pumpWidget(
      f.app(BulletinDetailScreen(bulletinId: f.bulletins.bulletins.single.id)),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Block sender'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Block'));
    await tester.pumpAndSettle();
    expect(f.settings.blockedStations, {'N0BAD', 'N0SPAM'});
  });

  testWidgets("the operator's own callsign can't be blocked", (tester) async {
    final f = (await tester.runAsync(_Fixture.create))!;
    await tester.pumpWidget(
      f.app(const MessageThreadScreen(peerCallsign: 'W1AW-5')),
    );
    expect(find.byTooltip('Block'), findsNothing);
  });

  testWidgets('a new message to a blocked station is refused', (tester) async {
    final f = (await tester.runAsync(_Fixture.create))!;
    await tester.runAsync(() => f.settings.blockStation('N0BAD'));
    await tester.pumpWidget(
      f.app(
        const Scaffold(body: ComposeMessageSheet(initialCallsign: 'N0BAD-3')),
      ),
    );
    await tester.enterText(find.byType(TextFormField).last, 'hello');
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(find.text('You blocked this station'), findsOneWidget);
    expect(f.tx.sent, isEmpty);
  });
}
