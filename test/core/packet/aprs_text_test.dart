import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/core/packet/aprs_text.dart';

void main() {
  test('length counts bytes', () {
    expect(aprsTextLength('cafe'), 4);
    expect(aprsTextLength('caf\u00E9'), 5);
    expect(aprsTextLength('\u{1F600}'), 4);
  });

  test('any byte can be decoded', () {
    for (var b = 0; b < 256; b++) {
      expect(decodeAprsText([b]), String.fromCharCode(b));
    }
  });

  Future<List<String>> lines(List<List<int>> chunks) =>
      Stream.fromIterable(chunks).transform(aprsLineDecoder()).toList();

  test('each line is decoded on its own', () async {
    final bytes = [
      ...utf8.encode('caf\u00E9 \u2705\r\n'),
      ...latin1.encode('caf\u00E9\r\n'),
      ...utf8.encode('\u{1F600}\n'),
    ];
    const want = ['caf\u00E9 \u2705', 'caf\u00E9', '\u{1F600}'];
    expect(await lines([bytes]), want);
    // Split anywhere, even within a character or a line ending.
    expect(
      await lines([
        for (final b in bytes) [b],
      ]),
      want,
    );
  });

  test('empty lines are dropped, an unfinished last line is kept', () async {
    expect(await lines(['a\r\n\r\n\nb'.codeUnits]), ['a', 'b']);
  });
}
