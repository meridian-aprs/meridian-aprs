import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../../core/connection/ble_connection.dart';
import '../../core/transport/ble_constants.dart';

/// Explains that a TNC needs pairing, or pairing again, and offers ways
/// forward. Shows nothing while [connection] has no such issue.
class BlePairingNotice extends StatefulWidget {
  const BlePairingNotice({
    super.key,
    required this.connection,
    this.onUseClassic,
    this.onRepairFinished,
  });

  final BleConnection connection;

  /// Connects to the device over Classic Bluetooth. Null hides the option.
  /// Classic needs a pairing too, so it is only offered for a stale one.
  final void Function(BlePairingIssue device)? onUseClassic;

  /// Called once pairing has either connected or failed.
  final void Function(bool connected)? onRepairFinished;

  @override
  State<BlePairingNotice> createState() => _BlePairingNoticeState();
}

class _BlePairingNoticeState extends State<BlePairingNotice> {
  bool _repairing = false;
  bool _unpairFailed = false;

  Future<void> _repair() async {
    // This notice goes away once the old pairing is removed.
    final onFinished = widget.onRepairFinished;
    setState(() {
      _repairing = true;
      _unpairFailed = false;
    });
    try {
      await widget.connection.repair();
      onFinished?.call(true);
    } on BleUnpairFailedException {
      if (mounted) setState(() => _unpairFailed = true);
    } catch (_) {
      onFinished?.call(false);
    } finally {
      if (mounted) setState(() => _repairing = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.connection,
    builder: (context, _) {
      final device = widget.connection.pairingIssue;
      if (device == null) return const SizedBox.shrink();

      final theme = Theme.of(context);
      final name = (device.name ?? '').isEmpty ? 'the TNC' : device.name!;
      // Only Android lets an app remove a pairing.
      final canRepair =
          !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
      final stale = device.kind == BlePairingIssueKind.stale;
      final onUseClassic = stale ? widget.onUseClassic : null;
      final title = stale
          ? "Pairing with $name isn't working"
          : '$name may need pairing';
      final reason = stale
          ? 'It was found, but stopped responding when Meridian used the saved '
                'pairing. This can happen after a radio is turned off and on.'
          : "It isn't paired with this phone, and some radios won't transmit "
                'for a phone they are not paired with.';
      final action = stale ? 'Pair Again' : 'Pair';
      final next = !stale
          ? 'Put $name in pairing mode, then tap Pair. Your phone may ask '
                'you to confirm more than once.'
          : canRepair && !_unpairFailed
          ? 'Pair Again removes the saved pairing, including for Classic '
                'Bluetooth, then asks you to pair.'
          : 'Forget $name in your Bluetooth settings, then connect again.';

      return Card(
        margin: const EdgeInsets.only(bottom: 16),
        color: theme.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: theme.colorScheme.onErrorContainer),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                  ),
                ),
                const SizedBox(height: 4),
                Text(reason),
                const SizedBox(height: 8),
                Text(next),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    if (onUseClassic != null)
                      FilledButton(
                        onPressed: _repairing
                            ? null
                            : () => onUseClassic(device),
                        child: const Text('Use Classic Bluetooth'),
                      ),
                    if (canRepair)
                      OutlinedButton(
                        onPressed: _repairing ? null : _repair,
                        child: Text(_repairing ? 'Pairing…' : action),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
