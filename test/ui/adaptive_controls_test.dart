import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// These look out of place on iOS unless made with their `.adaptive`
/// constructor, which is easy to forget (#62).
void main() {
  test('controls with an adaptive version use it', () {
    final plain = RegExp(
      r'\b(Switch|SwitchListTile|Slider|Checkbox|CheckboxListTile|Radio|'
      r'RadioListTile|CircularProgressIndicator)(<\w+>)?\(',
    );
    final found = [
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File && file.path.endsWith('.dart'))
          for (final (i, line) in file.readAsLinesSync().indexed)
            if (!line.trimLeft().startsWith('//') && plain.hasMatch(line))
              '${file.path}:${i + 1}: ${line.trim()}',
    ];
    expect(found, isEmpty);
  });
}
