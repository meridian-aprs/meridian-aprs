import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../database/meridian_database.dart';
import '../../map/offline_areas.dart';
import '../../services/background_service_manager.dart';
import '../../services/backup_file.dart';
import '../../ui/utils/confirm_dialog.dart';
import '../../ui/utils/platform_route.dart';
import 'widgets/section_header.dart';

/// Lets the user choose files. Replaced in tests.
class BackupFilePicker {
  const BackupFilePicker();

  /// Returns whether the user saved the file.
  Future<bool> save(String name, Uint8List bytes) async =>
      await FilePicker.saveFile(fileName: name, bytes: bytes) != null;

  /// Returns null if the user chose nothing.
  Future<Uint8List?> open() async {
    // Any type: Android and iOS don't always recognize a JSON file from a
    // cloud drive, and would gray it out.
    final result = await FilePicker.pickFiles(withData: true);
    return result?.files.single.bytes;
  }
}

/// Saves a backup to a file, and restores one.
class BackupSection extends StatefulWidget {
  const BackupSection({
    super.key,
    this.picker = const BackupFilePicker(),
    this.directory = getApplicationSupportDirectory,
  });

  final BackupFilePicker picker;
  final Future<Directory> Function() directory;

  @override
  State<BackupSection> createState() => _BackupSectionState();
}

class _BackupSectionState extends State<BackupSection> {
  bool _busy = false;

  /// Runs [action], which returns what to tell the user, if anything.
  Future<void> _run(String failure, Future<String?> Function() action) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    String? message;
    try {
      message = await action();
    } on BackupException catch (e) {
      message = switch (e.problem) {
        BackupProblem.unreadable =>
          'This is not a Meridian backup, or it is damaged',
        BackupProblem.newer =>
          'This backup is from a newer version of Meridian. Update the app '
              'first.',
      };
    } on Object catch (e) {
      debugPrint('$failure: $e');
      message = failure;
    }
    if (mounted) setState(() => _busy = false);
    if (message != null) {
      messenger.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<String?> _backUp() async {
    final database = context.read<MeridianDatabase>();
    final offline = context.read<OfflineAreas?>();
    // Reads the areas if no map has yet. Without them the rest still counts.
    await offline?.loadOnce();
    final now = DateTime.now();
    final bytes = await BackupFile.create(
      prefs: await SharedPreferences.getInstance(),
      database: database,
      areas: offline?.forBackup ?? const [],
      now: now,
    );
    if (!await widget.picker.save(BackupFile.nameFor(now), bytes)) return null;
    return 'Backup saved. It holds your messages, so keep it private.';
  }

  Future<String?> _restore() async {
    final bytes = await widget.picker.open();
    if (bytes == null) return null;
    final file = await BackupFile.read(bytes);
    if (!mounted) return null;
    final date = MaterialLocalizations.of(
      context,
    ).formatMediumDate(file.createdAt.toLocal());
    final messages = switch (file.messageCount) {
      1 => '1 message',
      final n => '$n messages',
    };
    final confirmed = await confirmDestructive(
      context,
      title: 'Restore this backup?',
      message:
          '${file.callsign.isEmpty ? 'Backup' : '${file.callsign} backup'} '
          'from $date, with $messages.\n\n'
          'It replaces the messages, bulletins and settings on this device.',
      action: 'Replace',
    );
    if (!confirmed) return null;
    await scheduleRestore(bytes, await widget.directory());
    if (!mounted) return null;
    unawaited(
      Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
        buildPlatformRoute<void>((_) => const RestoreReadyScreen()),
        (_) => false,
      ),
    );
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionHeader('Backup'),
        ListTile(
          leading: const Icon(Symbols.save),
          title: const Text('Back up to a file'),
          subtitle: const Text(
            'Messages, bulletins, settings and the list of saved map areas. '
            'Your passcode is not included.',
          ),
          enabled: !_busy,
          onTap: () => unawaited(_run('Could not save the backup', _backUp)),
        ),
        ListTile(
          leading: const Icon(Symbols.settings_backup_restore),
          title: const Text('Restore from a file'),
          enabled: !_busy,
          onTap: () => unawaited(_run('Could not open the backup', _restore)),
        ),
      ],
    );
  }
}

/// The last screen before a restore, which happens when the app starts again.
/// There is no way back, so that nothing new is added only to be replaced.
class RestoreReadyScreen extends StatelessWidget {
  const RestoreReadyScreen({super.key});

  static Future<void> _close(BuildContext context) async {
    final service = context.read<BackgroundServiceManager>();
    try {
      await service.stopService();
    } on Object catch (e) {
      debugPrint('Could not stop the background service: $e');
    }
    exit(0);
  }

  @override
  Widget build(BuildContext context) {
    // Apple does not let an app close itself.
    final canClose = Theme.of(context).platform != TargetPlatform.iOS;
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Symbols.settings_backup_restore, size: 48),
                  const SizedBox(height: 16),
                  Text(
                    'Ready to restore',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Close Meridian and open it again to finish.',
                    textAlign: TextAlign.center,
                  ),
                  if (canClose) ...[
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: () => unawaited(_close(context)),
                      child: const Text('Close Meridian'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Tells the user how a restore went, and what is left to do.
Future<void> showRestoreOutcome(BuildContext context, RestoreOutcome outcome) =>
    showAdaptiveDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) => AlertDialog.adaptive(
        title: Text(switch (outcome) {
          RestoreOutcome.restored => 'Backup restored',
          RestoreOutcome.failed => 'Backup not restored',
        }),
        content: Text(switch (outcome) {
          RestoreOutcome.restored =>
            'Beaconing and scheduled bulletins are off, in case another '
                'device is still sending them.\n\n'
                'Check your passcode in Settings → My Station. Saved map areas '
                'have to be downloaded again in Settings → Map → Offline maps.',
          RestoreOutcome.failed =>
            'Something went wrong. Try restoring the file again.',
        }),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
