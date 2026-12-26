import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/connection/classic_bt_connection_impl.dart';
import 'package:meridian_aprs/core/connection/meridian_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Acts like the Android side: events are posted, so they arrive after the
/// reply to the call that caused them, and a disconnect cancels a connection
/// attempt in progress.
class _FakeNative extends MockStreamHandler {
  bool refuse = false;
  int _epoch = 0;
  MockStreamHandlerEventSink? _events;

  Future<Object?> onCall(MethodCall call) async {
    final attempt = ++_epoch;
    if (call.method == 'disconnect') _post('disconnected');
    if (call.method == 'connect') {
      _post('connecting');
      final refused = refuse;
      Future.delayed(const Duration(milliseconds: 20), () {
        if (attempt == _epoch) _post(refused ? 'error' : 'connected');
      });
    }
    return null;
  }

  void _post(String state) => Future.delayed(
    Duration.zero,
    () => _events?.success({'event': 'state', 'state': state}),
  );

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) =>
      _events = events;

  @override
  void onCancel(Object? arguments) => _events = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const method = MethodChannel('meridian/classic_bt');
  const events = EventChannel('meridian/classic_bt/rx');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _FakeNative native;
  late ClassicBtConnection conn;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    native = _FakeNative();
    messenger.setMockMethodCallHandler(method, native.onCall);
    messenger.setMockStreamHandler(events, native);
    conn = ClassicBtConnection();
  });

  tearDown(() async {
    await conn.dispose();
    messenger.setMockMethodCallHandler(method, null);
    messenger.setMockStreamHandler(events, null);
  });

  Future<void> connect() async {
    await conn.connectToDevice('AA:BB', name: 'TNC');
    await Future<void>.delayed(const Duration(milliseconds: 60));
  }

  test('connects', () async {
    await connect();
    expect(conn.status, ConnectionStatus.connected);
  });

  test('a retry after a refused connection is not cancelled', () async {
    native.refuse = true;
    await connect();
    expect(conn.status, ConnectionStatus.error);

    native.refuse = false;
    await connect();
    expect(conn.status, ConnectionStatus.connected);
  });

  test('connecting again while connected works', () async {
    await connect();
    await connect();
    expect(conn.status, ConnectionStatus.connected);
  });

  test('a refused retry is still reported', () async {
    native.refuse = true;
    await connect();
    await connect();
    expect(conn.status, ConnectionStatus.error);
  });
}
