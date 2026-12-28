// Tool: update_map_licenses.dart
// Collects the licenses of everything compiled into the map engine, for the
// open source licenses page. Run it after updating the maplibre package.
//
// Usage (run from project root, needs `tar`):
//   dart run tool/update_map_licenses.dart
//
// Each release of the engine publishes a list of its components per platform.
// This reads the lists for the platforms Meridian runs on, and takes the
// license files out of each component's source package.
//
// Exits 0 on success, 1 on any failure, such as a component without a license.

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

const _output = 'assets/licenses/map_engine.txt';

/// Between entries. Each is a line with component names, a blank line, and the
/// license text.
final _separator = '\n${'-' * 80}\n';

const _platforms = {
  'android-arm',
  'android-arm64',
  'android-x64',
  'ios-arm64',
  'linux-gnu-arm64',
  'linux-gnu-x64',
  'macos-arm64',
  'macos-x64',
  'windows-arm64',
  'windows-x64',
};

/// Source packages that leave out their license file, and where it is.
const _elsewhere = {
  'geo-traits': 'georust/geo/HEAD/LICENSE-MIT',
  'hotpath': 'hotpath-rs/hotpath/HEAD/LICENSE.txt',
  'hotpath-macros': 'hotpath-rs/hotpath/HEAD/LICENSE.txt',
  'i_key_sort': 'iShape-Rust/iKeySort/HEAD/LICENSE',
  'i_overlay': 'iShape-Rust/iOverlay/HEAD/LICENSE-MIT',
  'jni': 'jni-rs/jni-rs/HEAD/LICENSE-MIT',
  'jni-macros': 'jni-rs/jni-rs/HEAD/LICENSE-MIT',
  'jni-sys-macros': 'jni-rs/jni-sys/HEAD/LICENSE-MIT',
  'mlt-core': 'maplibre/maplibre-tile-spec/HEAD/LICENSE-MIT',
  'spirv': 'gfx-rs/rspirv/HEAD/LICENSE',
  'wuff': 'nicoburns/wuff/HEAD/LICENSE',
  // Its repository has none either. It may be used under Apache 2.0.
  'usize_cast': 'apache/.github/HEAD/LICENSE',
};

final _client = http.Client();

Future<List<int>> _get(String url) async {
  for (var attempt = 1; ; attempt++) {
    try {
      final response = await _client.get(Uri.parse(url));
      if (response.statusCode == 200) return response.bodyBytes;
      if (response.statusCode < 500) {
        throw StateError('HTTP ${response.statusCode} for $url');
      }
    } on http.ClientException {
      if (attempt == 3) rethrow;
    }
    if (attempt == 3) throw StateError('No answer for $url');
    await Future<void>.delayed(Duration(seconds: attempt));
  }
}

Future<String> _raw(String path) async =>
    utf8.decode(await _get('https://raw.githubusercontent.com/$path'));

/// The folder of the native package, which describes the release it uses.
Future<Uri> _engine() async {
  final config =
      jsonDecode(await File('.dart_tool/package_config.json').readAsString())
          as Map<String, Object?>;
  final package = (config['packages'] as List)
      .cast<Map<String, Object?>>()
      .singleWhere((p) => p['name'] == 'maplibre_native_ffi');
  return Uri.parse('${package['rootUri']}/');
}

final _licenseFile = RegExp(
  r'^(un)?(licen[sc]e|copying|copyright|notice|authors)',
  caseSensitive: false,
);
final _notForMit = RegExp(
  r'^(licen[sc]e-(apache|zlib|0bsd|cc0)|unlicense)',
  caseSensitive: false,
);

/// The license texts in the source package of [name].
Future<List<String>> _fromCrate(
  String name,
  String version,
  String license,
  Directory temp,
) async {
  final id = '$name-$version';
  final file = File('${temp.path}/$id.crate');
  await file.writeAsBytes(
    await _get(
      'https://static.crates.io/crates/$name/${Uri.encodeComponent(id)}.crate',
    ),
  );
  final list = await Process.run('tar', ['-tzf', file.path]);
  if (list.exitCode != 0) throw StateError('tar: ${list.stderr}');
  var paths = [
    for (final path in LineSplitter.split(list.stdout as String))
      if (_licenseFile.hasMatch(path.split('/').last) &&
          !path.endsWith('/') &&
          !path.endsWith('.rs'))
        path,
  ];
  // Where we may choose, MIT is the shortest.
  if (license.contains(' OR ') &&
      !license.contains(' AND ') &&
      paths.any((p) => p.toUpperCase().contains('/LICENSE-MIT'))) {
    paths = [
      for (final path in paths)
        if (!_notForMit.hasMatch(path.split('/').last)) path,
    ];
  }
  final texts = <String>[];
  for (final path in paths) {
    final text = await Process.run('tar', [
      '-xzOf',
      file.path,
      path,
    ], stdoutEncoding: utf8);
    if (text.exitCode != 0) throw StateError('tar: ${text.stderr}');
    texts.add(text.stdout as String);
  }
  return texts;
}

Future<List<String>> _licensesOf(
  Map<String, Object?> component,
  Directory temp,
) async {
  final name = component['name'] as String;
  final version = component['version'] as String;
  final purl = component['purl'] as String;
  final license =
      ((component['licenses'] as List).single as Map)['expression'] as String;
  if (purl.startsWith('pkg:cargo/')) {
    final texts = await _fromCrate(name, version, license, temp);
    if (texts.isNotEmpty) return texts;
    if (name == 'block2' || name.startsWith('objc2')) {
      return [await _raw('madsmtm/objc2/HEAD/LICENSE-MIT.txt')];
    }
    final path = _elsewhere[name];
    if (path == null) throw StateError('No license found for $name $version');
    return [await _raw(path)];
  }
  if (name.startsWith('mln-rs')) {
    final source = '$_mlnRs/$_mlnRsCommit';
    return [
      await _raw('$source/LICENSE.md'),
      if (name == 'mln-rs-builtins')
        await _raw('$source/crates/core/builtins/LICENSE-ISC'),
      if (name == 'mln-rs-style')
        await _raw('$source/crates/core/style/LICENSE-ISC'),
      if (name == 'mln-rs-engine')
        await _raw('$source/crates/core/engine/LICENSE-Unicode'),
    ];
  }
  switch (name) {
    case 'rust-std':
      final tag = version.split(' ')[1];
      return [
        await _raw('rust-lang/rust/$tag/COPYRIGHT'),
        await _raw('rust-lang/rust/$tag/LICENSE-MIT'),
      ];
    case 'dxc':
      final source = 'microsoft/DirectXShaderCompiler/v$version';
      return [
        await _raw('$source/LICENSE.TXT'),
        await _raw('$source/ThirdPartyNotices.txt'),
      ];
    case 'msvc-runtime':
      // Part of Windows development tools; its terms ask for no notice.
      return const [];
  }
  throw StateError('No license known for $name $version ($license)');
}

const _mlnRs = 'maplibre/mln-rs';
late final String _mlnRsCommit;

Future<void> main() async {
  final temp = await Directory.systemTemp.createTemp('map_licenses');
  try {
    final engine = await _engine();
    final release =
        jsonDecode(
              await File.fromUri(
                engine.resolve('hook/native_release.json'),
              ).readAsString(),
            )
            as Map<String, Object?>;

    final components = <String, Map<String, Object?>>{};
    final found = <String>{};
    for (final artifact in release['artifacts'] as List) {
      final sbom = (artifact as Map)['sbom'] as Map?;
      final platform = (sbom?['file'] as String?)
          ?.replaceFirst('maplibre-native-c-', '')
          .replaceFirst('.cdx.json', '');
      if (sbom == null || !_platforms.contains(platform)) continue;
      found.add(platform!);
      final list =
          jsonDecode(utf8.decode(await _get(sbom['url'] as String))) as Map;
      for (final c
          in (list['components'] as List).cast<Map<String, Object?>>()) {
        // The rest comes with the operating system.
        if (c['purl'] case final String purl) components[purl] = c;
      }
    }
    if (found.length != _platforms.length) {
      throw StateError('No list for ${_platforms.difference(found)}');
    }
    _mlnRsCommit =
        components.values.singleWhere((c) => c['name'] == 'mln-rs')['version']
            as String;

    // Several components share a text.
    final users = <String, Set<String>>{};
    final queue = components.values.toList();
    Future<void> work() async {
      while (queue.isNotEmpty) {
        final component = queue.removeLast();
        for (final text in await _licensesOf(component, temp)) {
          final clean = const LineSplitter()
              .convert(text)
              .map((line) => line.trimRight())
              .join('\n')
              .trim();
          if (clean.contains(_separator)) {
            throw StateError('${component['name']} contains the separator');
          }
          users.putIfAbsent(clean, () => {}).add(component['name'] as String);
        }
      }
    }

    await Future.wait([for (var i = 0; i < 12; i++) work()]);
    users
        .putIfAbsent(
          (await File.fromUri(engine.resolve('LICENSE')).readAsString()).trim(),
          () => {},
        )
        .add('maplibre-native-ffi');

    final entries = [
      for (final MapEntry(key: text, value: names) in users.entries)
        '${(names.toList()..sort()).join(', ')}\n\n$text',
    ]..sort();
    await File(_output).writeAsString(
      '${['maplibre_native_ffi ${release['version']}', ...entries].join(_separator)}\n',
    );
    stdout.writeln(
      'Wrote ${entries.length} licenses of ${components.length} components.',
    );
  } catch (e) {
    stderr.writeln('ERROR: $e');
    exitCode = 1;
  } finally {
    _client.close();
    await temp.delete(recursive: true);
  }
}
