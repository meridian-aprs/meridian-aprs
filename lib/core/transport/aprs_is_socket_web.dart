import 'dart:async';
import 'dart:convert';

import 'package:web_socket/web_socket.dart';

import 'aprs_is_socket.dart';

/// Connects through the relay in `worker/`, at the address the app came from.
///
/// The relay chooses the server, so that it can't be used to reach others.
/// [host] and [port] are ignored.
Future<AprsIsSocket> openAprsIsSocket(
  String host,
  int port, {
  required Duration timeout,
}) => openRelaySocket(relayUrl(Uri.base), timeout: timeout);

Uri relayUrl(Uri page) => Uri(
  scheme: page.isScheme('https') ? 'wss' : 'ws',
  host: page.host,
  port: page.hasPort ? page.port : null,
  path: '/aprs-is',
);

/// Completes once the relay has reached APRS-IS.
Future<AprsIsSocket> openRelaySocket(
  Uri url, {
  required Duration timeout,
}) async {
  final connecting = WebSocket.connect(url);
  try {
    return _RelaySocket(await connecting.timeout(timeout));
  } on TimeoutException {
    // If it still connects, don't leave it open: that would be a second login.
    connecting.then((s) => _RelaySocket(s).destroy()).ignore();
    rethrow;
  }
}

class _RelaySocket implements AprsIsSocket {
  _RelaySocket(this._socket);

  final WebSocket _socket;

  @override
  late final Stream<List<int>> input = _socket.events
      .where((e) => e is BinaryDataReceived)
      .map<List<int>>((e) => (e as BinaryDataReceived).data);

  @override
  void write(String text) {
    try {
      _socket.sendBytes(utf8.encode(text));
    } on WebSocketConnectionClosed {
      // [input] has ended too.
    }
  }

  @override
  Future<void> close() async {
    try {
      await _socket.close();
    } on WebSocketConnectionClosed {
      // Already done.
    }
  }

  @override
  void destroy() => close().ignore();
}
