import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../config/app_version.dart';
import '../../../ui/widgets/meridian_wordmark.dart';
import '../widgets/section_header.dart';

class AboutSettingsContent extends StatelessWidget {
  const AboutSettingsContent({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      children: [
        const SectionHeader('About'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Card.filled(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
              child: Center(
                child: Column(
                  children: [
                    const MeridianWordmark.horizontal(height: 64),
                    const SizedBox(height: 20),
                    Text(
                      'Version $kAppVersion',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'APRS for the Modern Ham',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '© 2026 Eric Pasch, KM4TJO  ·  GPL v3',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const _LinkTile(
          icon: Symbols.language,
          title: 'Website',
          subtitle: 'meridianaprs.com',
          url: 'https://meridianaprs.com',
        ),
        const _LinkTile(
          icon: Symbols.policy,
          title: 'Privacy policy',
          subtitle: 'meridianaprs.com/privacy',
          url: 'https://meridianaprs.com/privacy',
        ),
        const _LinkTile(
          icon: Symbols.code,
          title: 'Source code',
          subtitle: 'github.com/meridian-aprs/meridian-aprs',
          url: 'https://github.com/meridian-aprs/meridian-aprs',
        ),
        if (kIsWeb)
          const ListTile(
            leading: Icon(Symbols.lock_outline),
            title: Text('Passcode storage'),
            subtitle: Text(
              'Your browser keeps the passcode encrypted, but not in secure '
              'hardware as the phone and desktop apps can.',
            ),
          ),
        const SectionHeader('Acknowledgements'),
        const _LinkTile(
          title: 'Map data',
          subtitle: '© OpenStreetMap contributors (ODbL)',
          url: 'https://www.openstreetmap.org/copyright',
        ),
        const _LinkTile(
          title: 'Map tiles',
          subtitle: 'OpenFreeMap © OpenMapTiles',
          url: 'https://openfreemap.org',
        ),
        const _LinkTile(
          title: 'Map display',
          subtitle: 'flutter_map and MapLibre',
          url: 'https://github.com/fleaflet/flutter_map',
        ),
        const _LinkTile(
          title: 'APRS symbols',
          subtitle:
              'Drawn by Heikki Hannikainen (OH7LZB), some based on earlier '
              'work by others',
          url: 'https://github.com/hessu/aprs-symbols/blob/master/COPYRIGHT.md',
        ),
        const _LinkTile(
          title: 'APRS device list',
          subtitle:
              '© Heikki Hannikainen (OH7LZB) and contributors (CC BY-SA 2.0)',
          url: 'https://github.com/aprsorg/aprs-deviceid',
        ),
        const _LinkTile(
          title: 'Inter typeface',
          subtitle: '© The Inter Project Authors (SIL OFL 1.1)',
          url: 'https://rsms.me/inter/',
        ),
        ListTile(
          title: const Text('Open source licenses'),
          trailing: const Icon(Symbols.chevron_right),
          onTap: () => showLicensePage(
            context: context,
            applicationName: 'Meridian APRS',
            applicationVersion: kAppVersion,
            applicationLegalese: '© 2026 Eric Pasch, KM4TJO · GPL v3',
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}

class _LinkTile extends StatelessWidget {
  const _LinkTile({
    this.icon,
    required this.title,
    required this.subtitle,
    required this.url,
  });

  final IconData? icon;
  final String title;
  final String subtitle;
  final String url;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: icon == null ? null : Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: const Icon(Symbols.open_in_new, size: 16),
      onTap: () => _launchUri(Uri.parse(url), context),
    );
  }
}

Future<void> _launchUri(Uri uri, BuildContext context) async {
  if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not open ${uri.host}')));
    }
  }
}
