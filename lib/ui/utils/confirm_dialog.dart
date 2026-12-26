import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

/// Asks the user to confirm something that can't be undone, in the style of
/// their platform. Returns whether they did.
Future<bool> confirmDestructive(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async {
  final confirmed = await showAdaptiveDialog<bool>(
    context: context,
    // As in a Material dialog. iOS would require a choice.
    barrierDismissible: true,
    builder: (context) {
      void close(bool result) => Navigator.of(context).pop(result);
      final theme = Theme.of(context);
      final isCupertino =
          theme.platform == TargetPlatform.iOS ||
          theme.platform == TargetPlatform.macOS;
      return AlertDialog.adaptive(
        title: Text(title),
        content: Text(message),
        actions: isCupertino
            ? [
                CupertinoDialogAction(
                  onPressed: () => close(false),
                  child: const Text('Cancel'),
                ),
                CupertinoDialogAction(
                  isDestructiveAction: true,
                  onPressed: () => close(true),
                  child: Text(action),
                ),
              ]
            : [
                TextButton(
                  onPressed: () => close(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => close(true),
                  style: FilledButton.styleFrom(
                    backgroundColor: theme.colorScheme.error,
                    foregroundColor: theme.colorScheme.onError,
                  ),
                  child: Text(action),
                ),
              ],
      );
    },
  );
  return confirmed ?? false;
}
