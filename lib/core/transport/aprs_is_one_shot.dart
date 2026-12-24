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
///
/// [stillAllowed] is asked immediately before the packet is written, after the
/// connect and login waits; returning false abandons the send with an error.
Future<void> sendAprsIsOneShot({
  required String host,
  required int port,
  required String loginLine,
  required String line,
  required Future<bool> Function() stillAllowed,
  Duration timeout = const Duration(seconds: 15),
  Duration closeGrace = const Duration(seconds: 5),
}) async {
  final socket = await Socket.connect(host, port, timeout: timeout);
  final logresp = Completer<String>();
  final closed = Completer<void>();
  // Keeps reading until the end: closing a socket with unread data resets the
  // connection, and a reset can discard the packet before the server reads it.
  final sub = socket
      .cast<List<int>>()
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .listen(
        (l) {
          if (!logresp.isCompleted && l.startsWith('# logresp')) {
            logresp.complete(l);
          }
        },
        onError: (Object e) {
          if (!logresp.isCompleted) logresp.completeError(e);
          if (!closed.isCompleted) closed.complete();
        },
        onDone: () {
          if (!logresp.isCompleted) {
            logresp.completeError(
              const SocketException('APRS-IS closed before logresp'),
            );
          }
          if (!closed.isCompleted) closed.complete();
        },
      );
  try {
    socket.done.ignore();
    socket.write(loginLine);
    // `user CALL pass …` must be answered by `# logresp CALL verified…`.
    final callsign = loginLine.split(' ')[1].toUpperCase();
    final reply = (await logresp.future.timeout(
      timeout,
    )).split(RegExp(r'[ ,]+'));
    if (reply.length < 4 ||
        reply[2].toUpperCase() != callsign ||
        reply[3] != 'verified') {
      throw const SocketException('APRS-IS login not verified');
    }
    if (!await stillAllowed()) throw StateError('Send no longer allowed');
    socket.write('$line\r\n');
    await socket.flush();
    // Half-close, then give the server time to read everything and hang up.
    await socket.close();
    await closed.future.timeout(closeGrace, onTimeout: () {});
  } finally {
    logresp.future.ignore();
    await sub.cancel();
    socket.destroy();
  }
}
