import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// The name Meridian logs in to APRS-IS with when there is no licence.
///
/// APRS-IS wants every login to be unique, and servers refuse placeholders
/// such as `N0CALL`. So each installation makes up its own (ADR-085).
abstract final class ReceiveOnlyLogin {
  static const prefsKey = 'receive_only_login';

  /// No vowels, so that no words come out.
  static const _characters = '0123456789BCDFGHJKLMNPQRSTVWXZ';

  /// Nine characters, the most APRS-IS allows. Starting with three letters, it
  /// can't be anyone's callsign.
  static String create() {
    final random = Random.secure();
    return 'MDN${[for (var i = 0; i < 6; i++) _characters[random.nextInt(_characters.length)]].join()}';
  }

  /// The saved name, or [fallback], which is then saved.
  static Future<String> load(SharedPreferences prefs, String fallback) async {
    final saved = prefs.getString(prefsKey);
    if (saved != null) return saved;
    await prefs.setString(prefsKey, fallback);
    return fallback;
  }
}
