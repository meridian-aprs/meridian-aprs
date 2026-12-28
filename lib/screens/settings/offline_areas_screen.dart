import 'dart:async';

import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../map/offline_areas.dart';
import '../../ui/utils/confirm_dialog.dart';
import '../../ui/utils/platform_route.dart';
import 'offline_area_picker_screen.dart';

/// Lists the map areas saved for offline use, and adds, updates and deletes
/// them.
class OfflineAreasScreen extends StatefulWidget {
  const OfflineAreasScreen({super.key});

  @override
  State<OfflineAreasScreen> createState() => _OfflineAreasScreenState();
}

class _OfflineAreasScreenState extends State<OfflineAreasScreen> {
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await context.read<OfflineAreas>().load();
    } on Object catch (e) {
      debugPrint('Could not read the offline areas: $e');
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final offline = context.watch<OfflineAreas>();
    final areas = offline.areas;
    final id = offline.activeId;
    // A new area is listed once its download has begun and ended.
    final downloadingNew = id != null && !areas.any((a) => a.id == id);
    return Scaffold(
      appBar: AppBar(title: const Text('Offline maps')),
      body: ListView(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              'Saved areas show in full detail without a network. '
              'The rest of the map shows only main features.',
            ),
          ),
          ListTile(
            leading: const Icon(Symbols.add),
            title: const Text('Save an area'),
            enabled: offline.loaded && id == null,
            onTap: () => Navigator.of(
              context,
            ).push(buildPlatformRoute((_) => const OfflineAreaPickerScreen())),
          ),
          const Divider(),
          if (_failed)
            const ListTile(
              leading: Icon(Symbols.error),
              title: Text('Could not read the saved areas'),
            )
          else if (!offline.loaded)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator.adaptive()),
            )
          else if (areas.isEmpty && !downloadingNew && offline.problem == null)
            const ListTile(title: Text('No saved areas')),
          if (downloadingNew)
            _AreaTile(name: offline.activeName ?? '', active: true),
          // An area that was over the limit is not kept, so it has no row.
          if (offline.problemId != null &&
              id == null &&
              !areas.any((a) => a.id == offline.problemId))
            ListTile(
              leading: const Icon(Symbols.error),
              title: const Text('The area was not saved'),
              subtitle: Text(_describe(offline.problem!)),
            ),
          for (final area in areas)
            _AreaTile(
              key: ValueKey(area.id),
              name: area.name,
              area: area,
              active: area.id == id,
            ),
        ],
      ),
    );
  }
}

String _describe(OfflineAreaProblem problem) => switch (problem) {
  OfflineAreaProblem.connection => 'Waiting for a connection',
  OfflineAreaProblem.server => 'The map server has a problem. Trying again',
  OfflineAreaProblem.tooLarge =>
    'It is over the limit of 50 MB for one area. Save a smaller one.',
  OfflineAreaProblem.stalled =>
    'The download stopped. Check your connection and free storage space.',
  OfflineAreaProblem.updateUnavailable =>
    'Could not reach the map server. The saved map still works.',
};

enum _Action { update, delete }

class _AreaTile extends StatelessWidget {
  const _AreaTile({
    super.key,
    required this.name,
    required this.active,
    this.area,
  });

  final String name;
  final bool active;

  /// Null for a new area that is still downloading.
  final OfflineArea? area;

  @override
  Widget build(BuildContext context) {
    final offline = context.watch<OfflineAreas>();
    final area = this.area;
    final problem = active || offline.problemId == area?.id
        ? offline.problem
        : null;
    final progress = offline.progress;
    final idle = offline.activeId == null;

    final String status;
    if (active) {
      status = progress == null
          ? 'Downloading'
          : 'Downloading, ${(progress * 100).floor()}%';
    } else {
      final size = '${(area!.bytes / 1e6).toStringAsFixed(1)} MB';
      final date = area.savedAt;
      status = area.ready && date != null
          ? '$size, saved ${MaterialLocalizations.of(context).formatMediumDate(date.toLocal())}'
          : '$size, not finished';
    }

    return ListTile(
      leading: Icon(active || area!.ready ? Symbols.map : Symbols.warning),
      title: Text(name),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(status),
          if (problem != null) Text(_describe(problem)),
          if (active)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: LinearProgressIndicator(value: progress),
            ),
        ],
      ),
      trailing: active
          ? IconButton(
              icon: const Icon(Symbols.stop_circle),
              tooltip: 'Stop',
              onPressed: () => unawaited(offline.stop()),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!area!.ready)
                  IconButton(
                    icon: const Icon(Symbols.download),
                    tooltip: 'Resume',
                    onPressed: idle
                        ? () => unawaited(offline.resume(area.id))
                        : null,
                  ),
                PopupMenuButton<_Action>(
                  onSelected: (action) => switch (action) {
                    _Action.update => unawaited(offline.update(area.id)),
                    _Action.delete => unawaited(_delete(context, area)),
                  },
                  itemBuilder: (_) => [
                    if (area.ready)
                      PopupMenuItem(
                        value: _Action.update,
                        enabled: idle,
                        child: const Text('Update'),
                      ),
                    const PopupMenuItem(
                      value: _Action.delete,
                      child: Text('Delete'),
                    ),
                  ],
                ),
              ],
            ),
    );
  }

  Future<void> _delete(BuildContext context, OfflineArea area) async {
    final offline = context.read<OfflineAreas>();
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await confirmDestructive(
      context,
      title: 'Delete ${area.name}?',
      message: 'The area will no longer show in full detail offline.',
      action: 'Delete',
    );
    if (!confirmed) return;
    try {
      await offline.delete(area.id);
    } on Object catch (e) {
      debugPrint('Could not delete an offline area: $e');
      messenger.showSnackBar(
        const SnackBar(content: Text('Could not delete the area')),
      );
    }
  }
}
