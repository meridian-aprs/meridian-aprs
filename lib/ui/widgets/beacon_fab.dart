import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../services/beaconing_service.dart';
import '../../theme/meridian_colors.dart';

/// Maps the current [BeaconingService] state to the callbacks a [BeaconFAB]
/// should fire on tap and long-press.
///
/// This dispatch is the regression-prone part of the FAB UX (#86): in
/// `auto` / `smart` modes a tap must start or stop the timed/SmartBeaconing
/// loop, **never** trigger a one-shot beacon. Encoded
/// here so the same logic is exercised by both [MobileScaffold] and the
/// widget test in `test/widget/beacon_fab_test.dart`.
({Future<void> Function() onTap, Future<void> Function()? onLongPress})
beaconFabCallbacksFor(BuildContext context, BeaconingService beaconing) {
  if (beaconing.mode == BeaconMode.manual) {
    Future<void> send() => sendManualBeacon(context, beaconing);
    return (onTap: send, onLongPress: send);
  }
  return (
    onTap: beaconing.isActive
        ? beaconing.stopBeaconing
        : beaconing.startBeaconing,
    onLongPress: null,
  );
}

/// Sends a beacon for a button press, or says how long to wait before the next.
Future<void> sendManualBeacon(
  BuildContext context,
  BeaconingService beaconing,
) async {
  final wait = await beaconing.beaconManually();
  if (wait == null || !context.mounted) return;
  final seconds = (wait.inMilliseconds / 1000).ceil();
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(
          'You just sent a beacon. Try again in $seconds '
          '${seconds == 1 ? 'second' : 'seconds'}.',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
}

/// A large FAB that represents the beacon transmit action.
///
/// - Idle/manual: primary blue background, broadcasting icon.
/// - Active ([isBeaconing] == true): pulsing danger red, mode label.
///
/// The hero tag is fixed to `'beacon_fab'` to avoid conflicts in scaffolds
/// that show multiple FABs.
class BeaconFAB extends StatefulWidget {
  const BeaconFAB({
    super.key,
    required this.isBeaconing,
    required this.onTap,
    this.mode = BeaconMode.manual,
    this.lastBeaconAt,
    this.onLongPress,
    this.noBeaconTarget = false,
  });

  final bool isBeaconing;
  final Future<void> Function() onTap;
  final BeaconMode mode;
  final DateTime? lastBeaconAt;

  /// Called when a long-press fires.
  final Future<void> Function()? onLongPress;

  /// True when beaconing is active but no connected transport has beaconing
  /// enabled. The FAB shows a warning subtitle in this state.
  final bool noBeaconTarget;

  @override
  State<BeaconFAB> createState() => _BeaconFABState();
}

class _BeaconFABState extends State<BeaconFAB>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  late final Animation<double> _scaleAnim;

  Timer? _agoTimer;
  bool _isSending = false;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _scaleAnim = Tween<double>(
      begin: 1.0,
      end: 1.12,
    ).animate(CurvedAnimation(parent: _animCtrl, curve: Curves.easeOut));
    _startAgoTimer();
  }

  @override
  void didUpdateWidget(BeaconFAB old) {
    super.didUpdateWidget(old);
    if (old.lastBeaconAt != widget.lastBeaconAt) {
      _animCtrl.forward(from: 0).then((_) => _animCtrl.reverse());
      _startAgoTimer();
    }
  }

  void _startAgoTimer() {
    _agoTimer?.cancel();
    if (widget.lastBeaconAt != null) {
      _agoTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    _agoTimer?.cancel();
    super.dispose();
  }

  String get _label {
    if (!widget.isBeaconing) return 'Beacon';
    return switch (widget.mode) {
      BeaconMode.auto => 'Beaconing (Auto)',
      BeaconMode.smart => 'Beaconing (Smart)',
      BeaconMode.manual => 'Beaconing',
    };
  }

  String get _tooltip => switch (widget.mode) {
    BeaconMode.manual => 'Manual beacon',
    BeaconMode.auto => 'Auto beacon',
    BeaconMode.smart => 'SmartBeaconing™',
  };

  /// What a tap does, for screen readers.
  String get _actionLabel {
    if (_isSending) return 'Sending beacon';
    if (widget.mode == BeaconMode.manual) return 'Send beacon';
    return widget.isBeaconing ? 'Stop beaconing' : 'Start beaconing';
  }

  String? _agoText() {
    if (widget.lastBeaconAt == null) return null;
    final diff = DateTime.now().difference(widget.lastBeaconAt!);
    if (diff.inSeconds < 60) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    return '${diff.inHours}h ago';
  }

  Future<void> _handleTap() => _run(widget.onTap);

  Future<void> _handleLongPress() async {
    if (widget.onLongPress case final action?) await _run(action);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_isSending) return;
    HapticFeedback.mediumImpact();
    setState(() => _isSending = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bgColor = widget.isBeaconing
        ? MeridianColors.danger
        : colorScheme.primary;
    final fgColor = widget.isBeaconing ? Colors.white : colorScheme.onPrimary;

    final ago = _agoText();

    return ScaleTransition(
      scale: _scaleAnim,
      child: Semantics(
        label: _actionLabel,
        value: [
          if (widget.isBeaconing && widget.noBeaconTarget)
            'Not sending: turn on beaconing for a connection'
          else if (ago != null)
            'Last beacon $ago',
        ].join(),
        button: true,
        enabled: !_isSending,
        onTap: _isSending ? null : _handleTap,
        excludeSemantics: true,
        child: Tooltip(
          message: _tooltip,
          child: GestureDetector(
            onLongPress: widget.onLongPress != null ? _handleLongPress : null,
            child: FloatingActionButton.extended(
              heroTag: 'beacon_fab',
              backgroundColor: bgColor,
              foregroundColor: fgColor,
              onPressed: _isSending ? null : _handleTap,
              icon: _isSending
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator.adaptive(
                        strokeWidth: 2.5,
                        // Colors the iOS spinner. Elsewhere it would add a
                        // track behind the arc.
                        backgroundColor:
                            Theme.of(context).platform == TargetPlatform.iOS
                            ? fgColor
                            : null,
                        valueColor: AlwaysStoppedAnimation(fgColor),
                      ),
                    )
                  : Icon(
                      widget.isBeaconing
                          ? Symbols.wifi_tethering
                          : Symbols.podcasts,
                    ),
              label: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_label),
                  if (widget.isBeaconing && widget.noBeaconTarget)
                    Text(
                      'No TX path — enable in Connection',
                      style: TextStyle(
                        fontSize: 10,
                        color: MeridianColors.warning,
                      ),
                    )
                  else if (ago != null)
                    Text(
                      ago,
                      style: TextStyle(
                        fontSize: 10,
                        color: fgColor.withAlpha(180),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
