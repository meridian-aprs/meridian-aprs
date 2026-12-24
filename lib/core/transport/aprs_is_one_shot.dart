import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Opens a short-lived APRS-IS connection, logs in, transmits [line] and
/// closes.
///
/// Only for use when the persistent [AprsIsTransport] is unreachable; a second
/// login with the same callsign can disturb the first.
///
/// [loginLine] must end in `\r\n`; [line] must not. Waits for the server's
/// `# logresp` before sending. Throws if the connection fails, no `logresp`
/// arrives within [timeout], or the login is unverified (the server would
/// silently discard the packet).
Future<void> sendAprsIsOneShot({
  required String host,
  required int port,
  required String loginLine,
  required String line,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final socket = await Socket.connect(host, port, timeout: timeout);
  try {
    socket.done.ignore();
    socket.write(loginLine);
    final logresp = await socket
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .firstWhere((l) => l.startsWith('# logresp'))
        .timeout(timeout);
    if (logresp.contains('unverified')) {
      throw const SocketException('APRS-IS login unverified');
    }
    // firstWhere cancelled the read side; the write side is still open.
    socket.write('$line\r\n');
    await socket.flush();
    await socket.close();
  } finally {
    socket.destroy();
  }
}
