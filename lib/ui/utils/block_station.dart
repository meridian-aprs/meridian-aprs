import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../core/callsign/callsign_utils.dart';
import '../../services/messaging_settings_service.dart';
import '../../services/station_settings_service.dart';
import 'confirm_dialog.dart';

/// Whether [callsign] is not the operator's own, with any SSID.
bool canBlock(BuildContext context, String callsign) {
  final own = context.read<StationSettingsService>().callsign;
  final base = stripSsid(callsign);
  return base.isNotEmpty && base != stripSsid(own);
}

/// Blocks [callsign] with all its SSIDs if the user confirms. Returns whether
/// they did.
Future<bool> confirmBlockStation(BuildContext context, String callsign) async {
  final settings = context.read<MessagingSettingsService>();
  final base = stripSsid(callsign);
  final confirmed = await confirmDestructive(
    context,
    title: 'Block $base?',
    message:
        'Messages and bulletins from $base, with any SSID, will be hidden, and '
        'new ones ignored. It stays on the map.\n\n'
        'You can unblock it in Settings → Messaging.',
    action: 'Block',
  );
  if (confirmed) await settings.blockStation(base);
  return confirmed;
}
