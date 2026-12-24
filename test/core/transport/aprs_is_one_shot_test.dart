import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/transport/aprs_is_one_shot.dart';

void main() {
  late ServerSocket server;
  late List<String> received;
  late Completer<void> closed;

  /// Starts a server that answers the login with [response] (null: silence).
  Future<void> serve(String? response) async {
    received = [];
    closed = Completer<void>();
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      s.done.ignore();
      s.write('# test server\r\n');
      s
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (l) {
              received.add(l);
              if (received.length == 1 && response != null) {
                s.write('$response\r\n');
              }
            },
            onError: (_) {},
            onDone: () {
              s.destroy();
              closed.complete();
            },
          );
    });
  }

  Future<void> send({Duration timeout = const Duration(seconds: 5)}) =>
      sendAprsIsOneShot(
        host: '127.0.0.1',
        port: server.port,
        loginLine: 'user N0CALL pass 1 vers test\r\n',
        line: 'N0CALL>APMDN0:>hi',
        timeout: timeout,
      );

  tearDown(() => server.close());

  test('sends the packet after a verified logresp', () async {
    await serve('# logresp N0CALL verified, server TEST');
    await send();
    await closed.future.timeout(const Duration(seconds: 5));
    expect(received, ['user N0CALL pass 1 vers test', 'N0CALL>APMDN0:>hi']);
  });

  test('throws without sending when unverified', () async {
    await serve('# logresp N0CALL unverified, server TEST');
    await expectLater(send(), throwsA(isA<SocketException>()));
    await closed.future.timeout(const Duration(seconds: 5));
    expect(received, hasLength(1));
  });

  test('throws without sending when no logresp arrives', () async {
    await serve(null);
    await expectLater(
      send(timeout: const Duration(milliseconds: 200)),
      throwsA(isA<TimeoutException>()),
    );
    await closed.future.timeout(const Duration(seconds: 5));
    expect(received, hasLength(1));
  });
}
