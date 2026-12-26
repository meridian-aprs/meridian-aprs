import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meridian_aprs/config/app_version.dart';

void main() {
  test('kAppVersion matches pubspec.yaml (#147)', () {
    final version = RegExp(
      r'^version: ([^+\s]+)\+\d+$',
      multiLine: true,
    ).firstMatch(File('pubspec.yaml').readAsStringSync());
    expect(version?.group(1), kAppVersion);
  });
}
