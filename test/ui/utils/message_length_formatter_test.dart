import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:meridian_aprs/ui/utils/message_length_formatter.dart';

void main() {
  TextEditingValue at(String text, int offset) => TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: offset),
  );

  /// Inserts [typed] into [text] at [offset], as the field would.
  TextEditingValue insert(String text, int offset, String typed) =>
      MessageLengthFormatter().formatEditUpdate(
        at(text, offset),
        at(text.replaceRange(offset, offset, typed), offset + typed.length),
      );

  test('allows 67 bytes, not 67 characters', () {
    expect(insert('a' * 66, 66, 'b').text, '${'a' * 66}b');
    expect(insert('a' * 66, 66, '\u00E9').text, 'a' * 66);
    expect(insert('', 0, '\u00E9' * 67).text, '\u00E9' * 33);
  });

  test('never splits an emoji', () {
    const family = '\u{1F468}\u200D\u{1F469}\u200D\u{1F467}'; // 18 bytes
    expect(insert('a' * 50, 50, family).text, 'a' * 50);
    expect(insert('', 0, family * 4).text, family * 3);
  });

  test('cuts the insertion, not the text after it', () {
    final result = insert('${'a' * 30}${'z' * 30}', 30, 'b' * 20);
    expect(result.text, '${'a' * 30}${'b' * 7}${'z' * 30}');
    expect(result.selection.baseOffset, 37);
  });

  test('text that is already too long can still be shortened', () {
    final result = MessageLengthFormatter().formatEditUpdate(
      at('a' * 80, 80),
      at('a' * 79, 79),
    );
    expect(result.text, 'a' * 79);
  });
}
