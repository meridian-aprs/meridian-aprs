import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/packet/aprs_text.dart';
import 'package:meridian_aprs/core/transport/aprs_is_socket_web.dart';

/// The browser's connection. The package under it also works outside a browser.
void main() {
  const timeout = Duration(seconds: 5);
  late HttpServer server;
  late Uri url;

  Future<void> serve(void Function(HttpRequest) handler) async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(handler);
    url = relayUrl(Uri.parse('http://127.0.0.1:${server.port}/#/map'));
  }

  tearDown(() => server.close(force: true));

  test('uses the address the app came from', () async {
    await serve((_) {});
    expect(
      relayUrl(Uri.parse('https://app.example.com/index.html?a=1#/b')),
      Uri.parse('wss://app.example.com/aprs-is'),
    );
    expect('$url', 'ws://127.0.0.1:${server.port}/aprs-is');
  });

  test('sends and receives bytes, and ends when the relay closes', () async {
    final received = <Object?>[];
    await serve((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      ws.listen((data) {
        received.add(data);
        ws.add([0x41, 0xFF, 0x0D]);
        ws.add([0x0A, 0x42, 0x0D, 0x0A]);
        ws.close();
      });
    });
    final socket = await openRelaySocket(url, timeout: timeout);
    final lines = socket.input.transform(aprsLineDecoder()).toList();
    socket.write('é\r\n');
    expect(await lines, ['A\u00FF', 'B']);
    expect(received, [
      [0xC3, 0xA9, 0x0D, 0x0A],
    ]);
    // Neither may throw on a closed connection.
    socket.write('late');
    await socket.close();
    socket.destroy();
  });

  test('fails when the relay refuses', () async {
    await serve((request) {
      request.response.statusCode = HttpStatus.badGateway;
      request.response.close();
    });
    await expectLater(
      openRelaySocket(url, timeout: timeout),
      throwsA(anything),
    );
  });

  test('a connection that comes too late is closed', () async {
    late Future<void> closed;
    await serve((request) async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final ws = await WebSocketTransformer.upgrade(request);
      closed = ws.drain<void>();
    });
    await expectLater(
      openRelaySocket(url, timeout: const Duration(milliseconds: 50)),
      throwsA(anything),
    );
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await closed.timeout(timeout);
  });
}
