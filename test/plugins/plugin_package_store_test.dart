import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:univox/plugins/plugin_package_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _buildZip(Map<String, String> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    final bytes = utf8.encode(entry.value);
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

void main() {
  late Directory tempDir;
  late Directory docsDir;
  late Directory pluginsDir;
  late PluginPackageStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('univox_store_test_');
    docsDir = Directory('${tempDir.path}/docs')..createSync(recursive: true);
    pluginsDir = Directory('${docsDir.path}/plugins');
    store = PluginPackageStore(
      rootDirOverride: pluginsDir,
      docsDirOverride: docsDir,
      assetLoader: (key) async {
        if (key.endsWith('manifest.json')) {
          return File(
            'assets/plugins/entry_sound/manifest.json',
          ).readAsString();
        }
        return File('assets/plugins/entry_sound/main.js').readAsString();
      },
    );
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'installs top-level wrapped zip and preserves data on upgrade',
    () async {
      final zip = _buildZip({
        'MyPlugin/manifest.json': jsonEncode({
          'schema_version': 1,
          'id': 'org.test.wrapped',
          'name': 'Wrapped',
          'version': '1.0.0',
          'entry': 'main.js',
          'permissions': ['commands'],
        }),
        'MyPlugin/main.js': 'univox.log("info", "v1")',
      });

      final installed = await store.installZipBytes(zip);
      expect(installed.manifest.id, 'org.test.wrapped');
      expect(File('${installed.dirPath}/main.js').existsSync(), isTrue);

      // Store a user setting file under data/
      final rel = await store.storeSettingFile(
        pluginId: 'org.test.wrapped',
        settingKey: 'clip',
        bytes: Uint8List.fromList([1, 2, 3, 4]),
        fileName: 'beep.wav',
      );
      expect(rel, 'data/clip.wav');

      // Upgrade same plugin: data/clip.wav must survive
      final zipV2 = _buildZip({
        'manifest.json': jsonEncode({
          'schema_version': 1,
          'id': 'org.test.wrapped',
          'name': 'Wrapped',
          'version': '2.0.0',
          'entry': 'main.js',
        }),
        'main.js': 'univox.log("info", "v2")',
      });
      await store.installZipBytes(zipV2);
      expect(File('${installed.dirPath}/data/clip.wav').existsSync(), isTrue);
      expect(
        File('${installed.dirPath}/main.js').readAsStringSync(),
        contains('v2'),
      );

      final list = await store.listInstalled();
      expect(list.single.manifest.version, '2.0.0');

      await store.uninstall('org.test.wrapped');
      expect(Directory(installed.dirPath).existsSync(), isFalse);
      expect(await store.listInstalled(), isEmpty);
    },
  );

  test(
    'rejects path traversal, missing manifest, and missing entry script',
    () {
      final traversalZip = _buildZip({
        '../evil.js': 'x',
        'manifest.json': jsonEncode({
          'schema_version': 1,
          'id': 'org.test.evil',
          'name': 'Evil',
          'version': '1.0.0',
          'entry': 'main.js',
        }),
      });
      expect(
        () => store.inspectZipBytes(traversalZip),
        throwsA(
          isA<PluginImportException>().having(
            (e) => e.error,
            'error',
            PluginImportError.unsafePath,
          ),
        ),
      );

      final noManifestZip = _buildZip({'main.js': 'return 1'});
      expect(
        () => store.inspectZipBytes(noManifestZip),
        throwsA(
          isA<PluginImportException>().having(
            (e) => e.error,
            'error',
            PluginImportError.missingManifest,
          ),
        ),
      );

      final noEntryZip = _buildZip({
        'manifest.json': jsonEncode({
          'schema_version': 1,
          'id': 'org.test.missing',
          'name': 'Missing',
          'version': '1.0.0',
          'entry': 'main.js',
        }),
      });
      expect(
        () => store.inspectZipBytes(noEntryZip),
        throwsA(
          isA<PluginImportException>().having(
            (e) => e.error,
            'error',
            PluginImportError.missingEntryScript,
          ),
        ),
      );
    },
  );

  test(
    'seeds bundled entry_sound plugin and migrates legacy Entry Sound prefs + WAV',
    () async {
      SharedPreferences.setMockInitialValues({
        'entry_sound_enabled': false,
        'entry_sound_local_echo': false,
        'entry_sound_name': 'airhorn.wav',
      });
      final legacyDir = Directory('${docsDir.path}/entry_sounds')
        ..createSync(recursive: true);
      File('${legacyDir.path}/default.wav').writeAsBytesSync([9, 8, 7, 6]);

      await store.seedBundledPlugins();

      final list = await store.listInstalled();
      expect(list.length, 1);
      expect(list.single.manifest.id, 'univox.entry_sound');
      expect(list.single.bundled, isTrue);

      final prefs = await SharedPreferences.getInstance();
      final cfg = PluginPackageStore.loadConfigSync(
        prefs,
        'univox.entry_sound',
      );
      expect(cfg['sound_file'], 'data/sound_file.wav');
      expect(cfg['sound_file_name'], 'airhorn.wav');
      expect(cfg['local_echo'], isFalse);
      expect(
        File('${list.single.dirPath}/data/sound_file.wav').readAsBytesSync(),
        [9, 8, 7, 6],
      );
      expect(
        prefs.getStringList(PluginPackageStore.enabledIdsKey),
        isNot(contains('univox.entry_sound')),
      );

      // Uninstalling bundled plugin prevents automatic re-seeding unless forced.
      await store.uninstall('univox.entry_sound');
      await store.seedBundledPlugins();
      expect(await store.listInstalled(), isEmpty);

      await store.seedBundledPlugins(force: true);
      expect(
        (await store.listInstalled()).single.manifest.id,
        'univox.entry_sound',
      );
    },
  );

  test(
    'upgrades legacy main.lua entry_sound package to main.js while preserving data and config',
    () async {
      final legacyPluginDir = Directory('${pluginsDir.path}/univox.entry_sound')
        ..createSync(recursive: true);
      File('${legacyPluginDir.path}/manifest.json').writeAsStringSync(
        jsonEncode({
          'schema_version': 1,
          'id': 'univox.entry_sound',
          'name': 'Entry Sound',
          'version': '1.0.0',
          'entry': 'main.lua',
        }),
      );
      File('${legacyPluginDir.path}/main.lua').writeAsStringSync('-- legacy');
      final dataDir = Directory('${legacyPluginDir.path}/data')
        ..createSync(recursive: true);
      File('${dataDir.path}/sound_file.wav').writeAsBytesSync([1, 3, 5, 7]);

      SharedPreferences.setMockInitialValues({
        PluginPackageStore.seededIdsKey: ['univox.entry_sound'],
        PluginPackageStore.installedIdsKey: ['univox.entry_sound'],
        PluginPackageStore.enabledIdsKey: ['univox.entry_sound'],
        '${PluginPackageStore.configPrefix}univox.entry_sound': jsonEncode({
          'sound_file': 'data/sound_file.wav',
          'gain': 1.25,
        }),
      });

      await store.seedBundledPlugins();

      final list = await store.listInstalled();
      expect(list.length, 1);
      expect(list.single.manifest.entry, 'main.js');
      expect(File('${legacyPluginDir.path}/main.js').existsSync(), isTrue);
      expect(File('${legacyPluginDir.path}/main.lua').existsSync(), isFalse);
      expect(File('${dataDir.path}/sound_file.wav').readAsBytesSync(), [
        1,
        3,
        5,
        7,
      ]);

      final prefs = await SharedPreferences.getInstance();
      final cfg = PluginPackageStore.loadConfigSync(
        prefs,
        'univox.entry_sound',
      );
      expect(cfg['sound_file'], 'data/sound_file.wav');
      expect(cfg['gain'], 1.25);
      expect(
        prefs.getStringList(PluginPackageStore.enabledIdsKey),
        contains('univox.entry_sound'),
      );
    },
  );

  test('packages and inspects in-repo example plugin archive', () async {
    final exampleDir = Directory('plugins/example');
    expect(exampleDir.existsSync(), isTrue);

    final archive = Archive();
    final basePrefix = exampleDir.path.endsWith(Platform.pathSeparator)
        ? exampleDir.path
        : '${exampleDir.path}${Platform.pathSeparator}';
    final files =
        exampleDir.listSync(recursive: true).whereType<File>().toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      if (name.endsWith('.md') || name.startsWith('.')) continue;
      final rel = file.path.substring(basePrefix.length).replaceAll('\\', '/');
      final bytes = file.readAsBytesSync();
      archive.addFile(ArchiveFile(rel, bytes.length, bytes));
    }
    final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive)!);

    final inspected = store.inspectZipBytes(zipBytes);
    expect(inspected.manifest.id, 'univox.example');
    expect(inspected.manifest.entry, 'main.js');
    expect(inspected.manifest.protocols, ['*']);
    expect(inspected.manifest.allowedHosts, [
      'api.example.com',
      '*.example.org',
    ]);
    expect(inspected.manifest.panelAction, 'open_panel');
    expect(inspected.manifest.commands.map((c) => c.name), ['example']);
    expect(inspected.manifest.toolbarActions.map((a) => a.id), ['open_panel']);
    expect(inspected.manifest.channelMenuActions.map((a) => a.id), [
      'inspect_channel',
    ]);
    expect(inspected.manifest.clientMenuActions.map((a) => a.id), [
      'greet_client',
    ]);
    expect(inspected.manifest.settings.map((s) => s.key), [
      'greeting',
      'show_toast',
      'display_mode',
      'max_notes',
    ]);
    expect(
      inspected.files.keys,
      containsAll(['manifest.json', 'main.js', 'helpers.js', 'ui.js']),
    );
    expect(inspected.files.keys.where((k) => k.endsWith('.md')), isEmpty);

    final installed = await store.installInspected(inspected);
    expect(installed.manifest.id, 'univox.example');
    expect(File('${installed.dirPath}/main.js').existsSync(), isTrue);
    expect(File('${installed.dirPath}/helpers.js').existsSync(), isTrue);
    expect(File('${installed.dirPath}/ui.js').existsSync(), isTrue);

    await store.uninstall('univox.example');
    expect(Directory(installed.dirPath).existsSync(), isFalse);
    expect(await store.listInstalled(), isEmpty);
  });

  test(
    'inspects protocol-restricted archive with allowed_hosts and panel_action',
    () {
      final zip = _buildZip({
        'manifest.json': jsonEncode({
          'schema_version': 1,
          'id': 'org.test.restricted',
          'name': 'Restricted Demo',
          'version': '1.0.0',
          'entry': 'main.js',
          'protocols': ['voxcore'],
          'permissions': ['network', 'rtmp.publish'],
          'allowed_hosts': ['*.example.com', 'api.example.org'],
          'panel_action': 'open_panel',
        }),
        'main.js': 'univox.log("info", "restricted");',
      });

      final inspected = store.inspectZipBytes(zip);
      expect(inspected.manifest.id, 'org.test.restricted');
      expect(inspected.manifest.entry, 'main.js');
      expect(inspected.manifest.protocols, ['voxcore']);
      expect(inspected.manifest.allowedHosts, [
        '*.example.com',
        'api.example.org',
      ]);
      expect(inspected.manifest.panelAction, 'open_panel');
      expect(inspected.files.keys, containsAll(['manifest.json', 'main.js']));
    },
  );
}
