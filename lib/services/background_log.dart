import 'package:shared_preferences/shared_preferences.dart';

/// The last things that happened to the Android background service, kept on the
/// phone to find out why a night ended early. Android's own log only goes back
/// about an hour.
///
/// Written by the background isolate only. Holds no positions or messages.
abstract final class BackgroundLog {
  static const _key = 'bg_service_log';
  static const _maxLines = 200;

  static Future<void> _last = Future.value();

  /// Kept here, since a `reload()` elsewhere can undo a write that is under way.
  static List<String>? _lines;

  static Future<void> add(String event, {DateTime? now}) =>
      _last = _last.then((_) async {
        final prefs = await SharedPreferences.getInstance();
        final lines = _lines ??= [...?prefs.getStringList(_key)];
        final time = (now ?? DateTime.now()).toIso8601String().substring(0, 19);
        lines.add('$time $event');
        if (lines.length > _maxLines) lines.removeAt(0);
        await prefs.setStringList(_key, [...lines]);
      });

  static Future<List<String>> read() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getStringList(_key) ?? const [];
  }
}
