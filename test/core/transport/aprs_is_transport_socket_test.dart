import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/transport/aprs_is_transport.dart';
import 'package:meridian_aprs/core/transport/aprs_transport.dart';

/// Real-socket regressions for #137.
void main() {
  late ServerSocket server;
  late List<Socket> accepted;
  late Set<int> closed;
  late AprsIsTransport transport;

  setUp(() async {
    accepted = [];
    closed = {};
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      final index = accepted.length;
      accepted.add(s);
      s.done.ignore();
      s.listen(
        (_) {},
        onError: (_) => closed.add(index),
        onDone: () => closed.add(index),
      );
    });
    transport = AprsIsTransport(
      host: '127.0.0.1',
      port: server.port,
      loginLine: 'user N0CALL pass -1 vers test\r\n',
    );
  });

  tearDown(() async {
    await transport.dispose();
    for (final s in accepted) {
      s.destroy();
    }
    await server.close();
  });

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 200 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue);
  }

  test('a malformed UTF-8 byte does not drop the connection', () async {
    final lines = <String>[];
    transport.lines.listen(lines.add);
    await transport.connect();
    await until(() => accepted.length == 1);
    accepted[0].add([0x41, 0xFF, 0x0D, 0x0A, 0x42, 0x0D, 0x0A]);
    await until(() => lines.length == 2);
    expect(lines, ['A\u00FF', 'B']); // Read as Latin-1 (#142).
    expect(transport.currentStatus, ConnectionStatus.connected);
  });

  test('disconnect during a connect leaves nothing open', () async {
    final connecting = transport.connect();
    await Future<void>.delayed(Duration.zero);
    await transport.disconnect();
    await connecting;
    expect(transport.currentStatus, ConnectionStatus.disconnected);
    await until(() => closed.length == accepted.length);
  });

  test('overlapping connects end with one live socket', () async {
    await Future.wait([transport.connect(), transport.connect()]);
    expect(transport.currentStatus, ConnectionStatus.connected);
    await until(() => accepted.isNotEmpty);
    await until(() => accepted.length - closed.length == 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(transport.currentStatus, ConnectionStatus.connected);
  });

  test('reconnecting closes the previous socket', () async {
    await transport.connect();
    await until(() => accepted.length == 1);
    await transport.connect();
    await until(() => accepted.length == 2 && closed.contains(0));
    expect(closed, {0});
  });
}
