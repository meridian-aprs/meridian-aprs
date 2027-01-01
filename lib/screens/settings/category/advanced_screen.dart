import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../../../services/background_log.dart';
import '../../../ui/utils/platform_route.dart';
import '../advanced_mode_controller.dart';
import '../ble_diagnostics_screen.dart';

class AdvancedSettingsContent extends StatelessWidget {
  const AdvancedSettingsContent({super.key});

  @override
  Widget build(BuildContext context) {
    final advanced = context.watch<AdvancedModeController>();

    return ListView(
      children: [
        SwitchListTile.adaptive(
          title: const Text('Advanced User Mode'),
          subtitle: const Text('Show advanced settings throughout the app.'),
          secondary: const Icon(Symbols.tune),
          value: advanced.isEnabled,
          onChanged: (v) =>
              context.read<AdvancedModeController>().setEnabled(v),
        ),
        if (advanced.isEnabled) ...[
          const Divider(),
          ListTile(
            leading: const Icon(Symbols.bluetooth_searching),
            title: const Text('BLE Diagnostics'),
            subtitle: const Text(
              'Live event log for debugging BLE TNC drops in the background.',
            ),
            trailing: const Icon(Symbols.chevron_right),
            onTap: () => Navigator.of(
              context,
            ).push(buildPlatformRoute((_) => const BleDiagnosticsScreen())),
          ),
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
            ListTile(
              leading: const Icon(Symbols.content_copy),
              title: const Text('Copy background log'),
              subtitle: const Text(
                'When the background service started, stopped or lost the app. '
                'Contains no positions or messages.',
              ),
              onTap: () => _copyBackgroundLog(context),
            ),
        ],
        const SizedBox(height: 16),
      ],
    );
  }

  Future<void> _copyBackgroundLog(BuildContext context) async {
    final lines = await BackgroundLog.read();
    if (lines.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          lines.isEmpty ? 'Nothing logged yet' : 'Copied ${lines.length} lines',
        ),
      ),
    );
  }
}
