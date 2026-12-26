/// Text encoding for APRS, the same on RF and APRS-IS (ADR-077).
///
/// We send UTF-8. Stations send either UTF-8 or Latin-1 and nothing says which,
/// so received bytes that aren't valid UTF-8 are read as Latin-1.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// Longest message or bulletin text, in bytes (APRS 1.0.1 chapter 14).
const kMaxMessageBytes = 67;

Uint8List encodeAprsText(String text) => utf8.encode(text);

/// The length of [text] on the air.
int aprsTextLength(String text) => utf8.encode(text).length;

/// Never throws: every byte is valid Latin-1.
String decodeAprsText(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return latin1.decode(bytes);
  }
}

/// Splits an APRS-IS byte stream into lines and decodes each on its own, so
/// that one Latin-1 packet doesn't affect the others. Drops empty lines.
///
/// Holds the unfinished line, so use a new one for each connection.
StreamTransformer<List<int>, String> aprsLineDecoder() {
  final pending = BytesBuilder();
  void flush(EventSink<String> sink) {
    if (pending.isNotEmpty) sink.add(decodeAprsText(pending.takeBytes()));
  }

  return StreamTransformer.fromHandlers(
    handleData: (chunk, sink) {
      var start = 0;
      for (var i = 0; i < chunk.length; i++) {
        if (chunk[i] != 0x0A && chunk[i] != 0x0D) continue;
        pending.add(chunk.sublist(start, i));
        flush(sink);
        start = i + 1;
      }
      pending.add(chunk.sublist(start));
    },
    handleDone: (sink) {
      flush(sink);
      sink.close();
    },
  );
}
