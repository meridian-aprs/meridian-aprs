import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Android falls back to another icon, or drops the notification, when one of
/// these names is wrong. Nothing else notices.
void main() {
  test('every Android notification uses the notification icon', () {
    String read(String path) => File(path).readAsStringSync();
    const main = 'android/app/src/main';

    expect(File('$main/res/drawable/ic_notification.xml').existsSync(), isTrue);
    expect(
      read('lib/services/notification_service.dart'),
      contains("'@drawable/ic_notification'"),
    );
    expect(
      read('$main/kotlin/com/meridianaprs/meridian_aprs/MainActivity.kt'),
      contains('setSmallIcon(R.drawable.ic_notification)'),
    );

    // The foreground service finds it through the manifest.
    final name = RegExp(
      r"metaDataName: '([^']+)'",
    ).firstMatch(read('lib/services/background_service_manager.dart'))![1]!;
    expect(
      read('$main/AndroidManifest.xml'),
      matches(
        RegExp(
          'android:name="${RegExp.escape(name)}"\\s+'
          'android:resource="@drawable/ic_notification"',
        ),
      ),
    );
  });
}
