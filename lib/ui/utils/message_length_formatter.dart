import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import '../../core/packet/aprs_text.dart';

/// Limits a message field to [kMaxMessageBytes] as sent, where an accented
/// letter takes two bytes and an emoji four or more.
///
/// Cuts what was typed or pasted, never the text around it.
class MessageLengthFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    var excess = aprsTextLength(newValue.text) - kMaxMessageBytes;
    if (excess <= 0) return newValue;

    // Whole characters, so that an emoji is never split.
    final before = oldValue.text.characters.toList();
    final after = newValue.text.characters.toList();
    var start = 0;
    while (start < before.length &&
        start < after.length &&
        before[start] == after[start]) {
      start++;
    }
    var tail = 0;
    while (tail < before.length - start &&
        tail < after.length - start &&
        before[before.length - 1 - tail] == after[after.length - 1 - tail]) {
      tail++;
    }
    var end = after.length - tail;
    while (excess > 0 && end > start) {
      excess -= aprsTextLength(after[--end]);
    }
    final kept = after.take(end).join();
    return TextEditingValue(
      text: kept + after.skip(after.length - tail).join(),
      selection: TextSelection.collapsed(offset: kept.length),
    );
  }
}
