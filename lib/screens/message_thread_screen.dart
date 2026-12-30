/// APRS one-to-one message thread screen.
///
/// Chat-bubble layout with per-message delivery status and a compose bar
/// at the bottom. Routing follows the unconditional Serial > BLE > APRS-IS
/// hierarchy owned by `TxService` — there is no per-message override.
library;

import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../core/packet/aprs_text.dart';
import '../ui/utils/message_length_formatter.dart';
import '../core/callsign/callsign_utils.dart';
import '../services/message_service.dart';
import '../services/messaging_settings_service.dart';
import '../services/notification_service.dart';
import '../services/station_settings_service.dart';
import '../ui/utils/block_station.dart';
import '../ui/widgets/chat_bubble.dart';
import '../ui/widgets/message_actions.dart';

// ---------------------------------------------------------------------------
// Thread display items (message bubbles interleaved with day dividers)
// ---------------------------------------------------------------------------

sealed class _ThreadItem {}

final class _MessageItem extends _ThreadItem {
  _MessageItem(this.entry);
  final MessageEntry entry;
}

final class _DayDividerItem extends _ThreadItem {
  _DayDividerItem(this.date);
  final DateTime date;
}

/// Local-timezone calendar day for [dt], as a midnight `DateTime`.
///
/// Timestamps flow through the app as absolute instants (received packets are
/// stamped in UTC). Day-divider grouping must reflect the operator's *local*
/// calendar, so we convert to local time before discarding the clock — without
/// this, a packet received at 02:48 UTC would land on the next day for an
/// operator in a behind-UTC timezone.
DateTime localDayKey(DateTime dt) {
  final local = dt.toLocal();
  return DateTime(local.year, local.month, local.day);
}

List<_ThreadItem> _buildThreadItems(List<MessageEntry> messages) {
  if (messages.isEmpty) return const [];
  final items = <_ThreadItem>[];
  DateTime? lastDate;
  for (final m in messages) {
    final d = localDayKey(m.timestamp);
    if (lastDate == null || d != lastDate) {
      items.add(_DayDividerItem(d));
      lastDate = d;
    }
    items.add(_MessageItem(m));
  }
  return items;
}

class MessageThreadScreen extends StatefulWidget {
  const MessageThreadScreen({super.key, required this.peerCallsign});

  final String peerCallsign;

  @override
  State<MessageThreadScreen> createState() => _MessageThreadScreenState();
}

class _MessageThreadScreenState extends State<MessageThreadScreen> {
  final _inputCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  late final NotificationService _notifService;

  @override
  void initState() {
    super.initState();
    _notifService = context.read<NotificationService>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<MessageService>().markRead(widget.peerCallsign);
      _notifService.setActiveThread(widget.peerCallsign);
    });
  }

  @override
  void dispose() {
    _notifService.setActiveThread(null);
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _send() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    _inputCtrl.clear();
    await context.read<MessageService>().sendMessage(widget.peerCallsign, text);
    _scrollToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final messageService = context.watch<MessageService>();
    final isLicensed = context.select<StationSettingsService, bool>(
      (s) => s.isLicensed,
    );
    final myAddr = context.select<StationSettingsService, String>(
      (s) => normalizeCallsign(s.fullAddress),
    );
    final showOther = context.select<MessageService, bool>(
      (s) => s.showOtherSsids,
    );

    final conv = messageService.conversationWith(widget.peerCallsign);
    final isBlocked = messageService.isBlocked(widget.peerCallsign);
    final allMessages = isBlocked
        ? const <MessageEntry>[]
        : conv?.messages ?? [];
    final messages = allMessages
        .where((m) => showOther || !m.isCrossSsid(myAddr))
        .toList();
    final items = _buildThreadItems(messages);

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Row(
          children: [
            _PeerAvatar(callsign: widget.peerCallsign),
            const SizedBox(width: 12),
            Expanded(
              child: Text(widget.peerCallsign, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
        actions: [
          if (!isBlocked && canBlock(context, widget.peerCallsign))
            IconButton(
              icon: const Icon(Symbols.block),
              tooltip: 'Block',
              onPressed: () =>
                  confirmBlockStation(context, widget.peerCallsign),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: isBlocked
                ? _BlockedThread(callsign: widget.peerCallsign)
                : messages.isEmpty
                ? const _EmptyThread()
                : ListView.builder(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.symmetric(
                      vertical: 12,
                      horizontal: 8,
                    ),
                    itemCount: items.length,
                    itemBuilder: (_, i) {
                      final item = items[i];
                      return switch (item) {
                        _DayDividerItem(date: final d) => _DayDivider(date: d),
                        _MessageItem(entry: final e) => _MessageBubble(
                          entry: e,
                          peerCallsign: widget.peerCallsign,
                          myAddr: myAddr,
                        ),
                      };
                    },
                  ),
          ),
          if (isBlocked)
            const SizedBox.shrink()
          else if (isLicensed)
            _ComposeBar(controller: _inputCtrl, onSend: _send)
          else
            const _UnlicensedComposeBar(),
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.entry,
    required this.peerCallsign,
    required this.myAddr,
  });

  final MessageEntry entry;
  final String peerCallsign;

  /// Operator's own normalized full address (e.g. 'KM4TJO' or 'KM4TJO-9').
  /// Used to detect cross-SSID messages and show the addressee badge.
  final String myAddr;

  String _ssidSuffix(String addressee) {
    final upper = addressee.trim().toUpperCase();
    final dashIdx = upper.lastIndexOf('-');
    return dashIdx == -1 ? upper : upper.substring(dashIdx);
  }

  @override
  Widget build(BuildContext context) {
    final isOut = entry.isOutgoing;

    // Direct bubbles add a trailing slot for:
    //   - cross-SSID addressee badge (incoming only)
    //   - ACK / retry / failure status icon (outgoing only)
    Widget? meta;
    if (!isOut && entry.isCrossSsid(myAddr)) {
      meta = _CrossSsidBadge(suffix: _ssidSuffix(entry.addressee!));
    } else if (isOut) {
      meta = MessageStatusIcon(entry: entry);
    }

    final bubble = ChatBubble(
      text: entry.text,
      timestamp: entry.timestamp,
      isOutgoing: isOut,
      metaTrailing: meta,
    );

    final canCancel =
        isOut &&
        (entry.status == MessageStatus.pending ||
            entry.status == MessageStatus.retrying);
    final canResend = isOut && entry.status == MessageStatus.failed;
    return MessageActions(
      onCancel: canCancel
          ? () => context.read<MessageService>().cancelMessage(
              entry.localId,
              peerCallsign,
            )
          : null,
      onResend: canResend
          ? () => context.read<MessageService>().resendMessage(
              entry.localId,
              peerCallsign,
            )
          : null,
      child: bubble,
    );
  }
}

/// Cross-SSID addressee indicator ("to -7") shown inside the meta slot of an
/// incoming direct-message bubble. Picks its colour from the surrounding
/// [DefaultTextStyle] / [IconTheme] so it blends with whichever bubble
/// colour-scheme it lands in.
class _CrossSsidBadge extends StatelessWidget {
  const _CrossSsidBadge({required this.suffix});
  final String suffix;

  @override
  Widget build(BuildContext context) {
    final baseColor = DefaultTextStyle.of(context).style.color ?? Colors.black;
    return Tooltip(
      message: 'Addressed to this SSID',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          border: Border.all(color: baseColor.withAlpha(120), width: 0.5),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: 'to ',
                style: TextStyle(color: baseColor.withAlpha(150)),
              ),
              TextSpan(
                text: suffix,
                style: TextStyle(
                  color: baseColor.withAlpha(220),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            style: const TextStyle(fontSize: 10),
          ),
        ),
      ),
    );
  }
}

class _ComposeBar extends StatefulWidget {
  const _ComposeBar({required this.controller, required this.onSend});

  final TextEditingController controller;
  final VoidCallback onSend;

  @override
  State<_ComposeBar> createState() => _ComposeBarState();
}

class _ComposeBarState extends State<_ComposeBar> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(() => setState(() {}));
  }

  int get _remaining =>
      kMaxMessageBytes - aprsTextLength(widget.controller.text);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final canSend = widget.controller.text.trim().isNotEmpty;

    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: theme.dividerColor, width: 0.5),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: TextField(
                controller: widget.controller,
                inputFormatters: [MessageLengthFormatter()],
                maxLines: null,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => widget.onSend(),
                decoration: InputDecoration(
                  hintText: 'Message',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  counterText: '',
                  suffix: Text(
                    '$_remaining',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: _remaining < 10
                          ? theme.colorScheme.error
                          : theme.colorScheme.outline,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              icon: const Icon(Icons.send_rounded),
              tooltip: 'Send',
              style: IconButton.styleFrom(foregroundColor: Colors.white),
              onPressed: canSend ? widget.onSend : null,
            ),
          ],
        ),
      ),
    );
  }
}

const _dayDividerMonths = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];
const _dayDividerWeekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

/// Day-divider label for the local day [date] (a [localDayKey] value),
/// relative to [now] (defaults to the current local time). Returns "Today",
/// "Yesterday", or a dated form such as "Mon, Jun 1".
String dayDividerLabel(DateTime date, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final yesterday = today.subtract(const Duration(days: 1));
  if (date == today) return 'Today';
  if (date == yesterday) return 'Yesterday';
  final wd = _dayDividerWeekdays[date.weekday - 1];
  final mo = _dayDividerMonths[date.month - 1];
  if (date.year == n.year) return '$wd, $mo ${date.day}';
  return '$wd, $mo ${date.day}, ${date.year}';
}

/// Centered day marker (e.g. "Today", "Yesterday", "Mon, Apr 20") shown
/// between message bubbles whenever the calendar date changes.
class _DayDivider extends StatelessWidget {
  const _DayDivider({required this.date});

  final DateTime date;

  String _label() => dayDividerLabel(date);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          Expanded(
            child: Divider(
              color: theme.colorScheme.outlineVariant.withAlpha(120),
              height: 1,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(
              _label(),
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.outline,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
          ),
          Expanded(
            child: Divider(
              color: theme.colorScheme.outlineVariant.withAlpha(120),
              height: 1,
            ),
          ),
        ],
      ),
    );
  }
}

class _BlockedThread extends StatelessWidget {
  const _BlockedThread({required this.callsign});

  final String callsign;

  @override
  Widget build(BuildContext context) {
    final base = stripSsid(callsign);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'You blocked $base.',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () =>
                context.read<MessagingSettingsService>().unblockStation(base),
            child: const Text('Unblock'),
          ),
        ],
      ),
    );
  }
}

class _EmptyThread extends StatelessWidget {
  const _EmptyThread();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Text(
        'No messages yet.\nSay hello!',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyMedium,
      ),
    );
  }
}

/// Shown in place of [_ComposeBar] when the user is unlicensed.
class _UnlicensedComposeBar extends StatelessWidget {
  const _UnlicensedComposeBar();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: theme.dividerColor, width: 0.5),
          ),
        ),
        child: Text(
          'An amateur radio license is required to send messages.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.outline,
          ),
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}

/// Small SSID avatar shown in the thread's AppBar title, matching the
/// conversation-list avatar style for continuity.
class _PeerAvatar extends StatelessWidget {
  const _PeerAvatar({required this.callsign});

  final String callsign;

  String _ssidLabel(String c) {
    final upper = c.trim().toUpperCase();
    final dashIdx = upper.lastIndexOf('-');
    return dashIdx == -1 ? '0' : upper.substring(dashIdx);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return CircleAvatar(
      radius: 16,
      backgroundColor: theme.colorScheme.primaryContainer,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          _ssidLabel(callsign),
          style: TextStyle(
            color: theme.colorScheme.onPrimaryContainer,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
