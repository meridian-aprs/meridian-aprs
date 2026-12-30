/// Send-status icon and context menu for outgoing message bubbles, shared by
/// the direct-message thread and the group channel.
library;

import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/message_service.dart';

class MessageStatusIcon extends StatelessWidget {
  const MessageStatusIcon({super.key, required this.entry});

  final MessageEntry entry;

  @override
  Widget build(BuildContext context) {
    return switch (entry.status) {
      MessageStatus.pending => const Icon(Symbols.hourglass_empty, size: 14),
      MessageStatus.acked => Icon(
        Symbols.check_circle,
        size: 14,
        color: Colors.green.shade600,
      ),
      MessageStatus.retrying => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Symbols.refresh, size: 14, color: Colors.orange),
          const SizedBox(width: 2),
          Text(
            '${entry.retryCount}/5',
            style: const TextStyle(fontSize: 10, color: Colors.orange),
          ),
        ],
      ),
      MessageStatus.failed => const Icon(
        Symbols.cancel,
        size: 14,
        color: Colors.red,
      ),
      MessageStatus.rejected => const Icon(
        Symbols.block,
        size: 14,
        color: Colors.red,
      ),
      MessageStatus.cancelled => Icon(
        Symbols.do_not_disturb_on,
        size: 14,
        color: Colors.grey.shade500,
      ),
    };
  }
}

/// Opens a menu on long press (mobile) or right click (desktop) with whichever
/// actions are given. With none, just shows [child].
class MessageActions extends StatelessWidget {
  const MessageActions({
    super.key,
    required this.child,
    this.onCancel,
    this.onResend,
    this.onBlockSender,
  });

  final Widget child;
  final VoidCallback? onCancel;
  final VoidCallback? onResend;
  final VoidCallback? onBlockSender;

  void _showMenu(BuildContext context, Offset globalPosition) {
    // Platform-standard long-press haptic feedback; a no-op on desktop.
    HapticFeedback.vibrate();

    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromRect(
        globalPosition & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        if (onCancel != null)
          PopupMenuItem(
            value: onCancel,
            child: const ListTile(
              leading: Icon(Symbols.cancel_schedule_send),
              title: Text('Cancel'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        if (onResend != null)
          PopupMenuItem(
            value: onResend,
            child: const ListTile(
              leading: Icon(Symbols.send),
              title: Text('Resend'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        if (onBlockSender != null)
          PopupMenuItem(
            value: onBlockSender,
            child: const ListTile(
              leading: Icon(Symbols.block),
              title: Text('Block sender'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
      ],
    ).then((action) {
      if (context.mounted) action?.call();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (onCancel == null && onResend == null && onBlockSender == null) {
      return child;
    }
    return Semantics(
      onLongPressHint: 'show actions',
      child: GestureDetector(
        onLongPressStart: (d) => _showMenu(context, d.globalPosition),
        onSecondaryTapUp: (d) => _showMenu(context, d.globalPosition),
        child: child,
      ),
    );
  }
}
