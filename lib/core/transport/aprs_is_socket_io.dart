import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import 'aprs_is_socket.dart';

/// Connects directly to the server.
Future<AprsIsSocket> openAprsIsSocket(
  String host,
  int port, {
  required Duration timeout,
}) async => _TcpSocket(await Socket.connect(host, port, timeout: timeout));

class _TcpSocket implements AprsIsSocket {
  _TcpSocket(this._socket) {
    // Socket also implements IOSink, whose .done future completes with the
    // same SocketException when the OS aborts the connection (e.g. Android
    // kills TCP sockets on screen lock). [input] already reports it; ignoring
    // .done prevents the same error from also reaching the zone as an unhandled
    // exception.
    _socket.done.ignore();

    // Disable Nagle so short APRS lines flush immediately, and ask the
    // kernel to send TCP keepalive probes so half-dead sockets surface as
    // an error instead of hanging silently (Issue #76). SO_KEEPALIVE is a
    // best-effort hint — some platforms may not honour it through dart:io.
    _socket.setOption(SocketOption.tcpNoDelay, true);
    try {
      _socket.setRawOption(
        RawSocketOption.fromBool(
          RawSocketOption.levelSocket,
          // SO_KEEPALIVE, which dart:io has no constant for: 9 on Linux and
          // Android, 8 on Apple platforms and Windows.
          Platform.isLinux || Platform.isAndroid ? 9 : 8,
          true,
        ),
      );
    } catch (e) {
      debugPrint('AprsIsTransport: SO_KEEPALIVE not honoured: $e');
    }
  }

  final Socket _socket;

  @override
  Stream<List<int>> get input => _socket.cast<List<int>>();

  @override
  void write(String text) {
    try {
      _socket.write(text);
    } on SocketException {
      // Died just before the write. [input] reports it separately.
    }
  }

  @override
  Future<void> close() => _socket.close();

  @override
  void destroy() => _socket.destroy();
}
