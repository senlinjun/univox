import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:univox/plugins/plugin_manager.dart';
import 'package:univox/plugins/plugin_native_bridge.dart';
import 'package:univox/plugins/plugin_package_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakePluginNativeBridge implements PluginNativeBridge {
  final Map<String, Map<String, dynamic>> loadedConfigs = {};
  final Map<String, List<String>> loadedAllowedHosts = {};
  final List<({String id, String hook, Map<String, dynamic> payload})>
  invocations = [];
  final List<Map<String, dynamic>> queuedUiEvents = [];
  final Map<String, List<PluginLogEntry>> logs = {};
  int unloadedCount = 0;

  @override
  PluginLoadResult loadPlugin({
    required String id,
    required String version,
    required String dirPath,
    required String entryRel,
    required List<String> permissions,
    required List<String> protocols,
    required Map<String, dynamic> config,
    List<String> allowedHosts = const [],
  }) {
    loadedConfigs[id] = Map.of(config);
    loadedAllowedHosts[id] = List.of(allowedHosts);
    return const PluginLoadResult(ok: true);
  }

  @override
  List<Map<String, dynamic>> pollUiEvents() {
    final out = List<Map<String, dynamic>>.from(queuedUiEvents);
    queuedUiEvents.clear();
    return out;
  }

  @override
  bool unloadPlugin(String id) {
    unloadedCount++;
    return loadedConfigs.remove(id) != null;
  }

  @override
  bool setConfig(String id, Map<String, dynamic> config) {
    loadedConfigs[id] = Map.of(config);
    return true;
  }

  @override
  PluginInvokeResult invokeHook(
    String id,
    String hook,
    Map<String, dynamic> payload,
  ) {
    invocations.add((id: id, hook: hook, payload: payload));
    return const PluginInvokeResult(ok: true, handled: true);
  }

  @override
  List<PluginLogEntry> getLogs(String id) => logs[id] ?? const [];

  @override
  void clearLogs(String id) => logs.remove(id);

  @override
  int playLocalWav(Uint8List bytes, {double gain = 1.0}) => 0;

  @override
  bool stopInject() => true;
}

Uint8List _zipOf(Map<String, String> files) {
  final archive = Archive();
  for (final e in files.entries) {
    final b = utf8.encode(e.value);
    archive.addFile(ArchiveFile(e.key, b.length, b));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

void main() {
  late Directory tempDir;
  late FakePluginNativeBridge fakeBridge;
  late PluginPackageStore store;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('univox_pm_test_');
    final docsDir = Directory('${tempDir.path}/docs')..createSync();
    fakeBridge = FakePluginNativeBridge();
    store = PluginPackageStore(
      rootDirOverride: Directory('${docsDir.path}/plugins'),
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
    container = ProviderContainer(
      overrides: [
        pluginNativeBridgeProvider.overrideWithValue(fakeBridge),
        pluginPackageStoreProvider.overrideWithValue(store),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'init loads bundled plugin, updates config, filters by protocol, and routes /help + commands',
    () async {
      final notifier = container.read(pluginManagerProvider.notifier);
      await notifier.init();

      var state = container.read(pluginManagerProvider);
      expect(state.initialized, isTrue);
      expect(state.byId('univox.entry_sound')?.enabled, isTrue);
      expect(state.byId('univox.entry_sound')?.loaded, isTrue);
      expect(
        fakeBridge.loadedConfigs.containsKey('univox.entry_sound'),
        isTrue,
      );

      // Install a VoxCore-capable + all-protocol plugin with commands and UI actions.
      final zip = _zipOf({
        'manifest.json': jsonEncode({
          'schema_version': 1,
          'id': 'org.demo.helper',
          'name': 'Helper',
          'version': '1.0.0',
          'entry': 'main.js',
          'permissions': ['commands', 'chat.send'],
          'settings': [
            {
              'key': 'prefix',
              'type': 'text',
              'label': 'Prefix',
              'default': '!',
            },
          ],
          'commands': [
            {'name': 'ping', 'usage': '/ping', 'description': 'Pong locally'},
            {
              'name': 'stream',
              'usage': '/stream',
              'description': 'VoxCore only',
              'requires_capability': 'rtmp_stream',
            },
          ],
          'toolbar_actions': [
            {'id': 'tb1', 'label': 'TB', 'icon': 'bolt'},
          ],
          'channel_menu': [
            {
              'id': 'ch_live',
              'label': 'Live Clip',
              'icon': 'live_tv',
              'requires_capability': 'rtmp_stream',
            },
          ],
          'client_menu': [
            {'id': 'poke_hi', 'label': 'Wave', 'icon': 'waving_hand'},
          ],
        }),
        'main.js': 'univox.log("info", "loaded")',
      });
      final inspected = notifier.inspectZipBytes(zip);
      await notifier.installInspected(inspected, enable: true);

      // Update config and verify it pushes to native bridge.
      await notifier.updateConfigValue('org.demo.helper', 'prefix', '?');
      expect(fakeBridge.loadedConfigs['org.demo.helper']?['prefix'], '?');

      state = container.read(pluginManagerProvider);
      expect(state.toolbarActionsFor('ts3').length, 1);
      expect(state.channelMenuActionsFor('ts3'), isEmpty);
      expect(state.channelMenuActionsFor('voxcore').length, 1);
      expect(state.clientMenuActionsFor('ts3').length, 1);

      // Slash command filtering: /stream hidden on TS3, available on VoxCore.
      final sysMsgs = <String>[];
      expect(
        notifier.tryHandleSlashCommand(
          rawText: '/help',
          conversation: 'channel',
          activeProtocol: 'ts3',
          onSystemMessage: (_, msg) => sysMsgs.add(msg),
        ),
        isTrue,
      );
      expect(sysMsgs.single, contains('/ping'));
      expect(sysMsgs.single, isNot(contains('/stream')));

      expect(
        notifier.tryHandleSlashCommand(
          rawText: '/ping hello',
          conversation: 'channel',
          activeProtocol: 'ts3',
          onSystemMessage: (_, msg) => sysMsgs.add(msg),
        ),
        isTrue,
      );
      expect(fakeBridge.invocations.last.id, 'org.demo.helper');
      expect(fakeBridge.invocations.last.hook, 'command');
      expect(fakeBridge.invocations.last.payload['args'], 'hello');

      // Non-matching slash text falls through to normal chat (returns false).
      expect(
        notifier.tryHandleSlashCommand(
          rawText: '/unknown_cmd',
          conversation: 'channel',
          activeProtocol: 'ts3',
          onSystemMessage: (_, msg) => sysMsgs.add(msg),
        ),
        isFalse,
      );
    },
  );

  test('handles plugin_host_call and auto-disables on plugin_fault', () async {
    final notifier = container.read(pluginManagerProvider.notifier);
    await notifier.init();

    final sys = <String>[];
    final notifies = <String>[];
    final toasts = <String>[];

    notifier.handleRustPluginEvent(
      {
        'type': 'plugin_host_call',
        'plugin_id': 'univox.entry_sound',
        'action': 'toast',
        'payload': {'message': 'hello toast'},
      },
      onSystemMessage: (_, m) => sys.add(m),
      onNotify: (t, b) => notifies.add('$t:$b'),
      onToast: toasts.add,
    );
    expect(toasts, ['hello toast']);

    notifier.handleRustPluginEvent(
      {
        'type': 'plugin_fault',
        'plugin_id': 'univox.entry_sound',
        'error': 'instruction budget exceeded',
        'disabled': true,
      },
      onSystemMessage: (_, m) => sys.add(m),
      onNotify: (t, b) => notifies.add('$t:$b'),
      onToast: toasts.add,
    );

    final rec = container
        .read(pluginManagerProvider)
        .byId('univox.entry_sound')!;
    expect(rec.enabled, isFalse);
    expect(rec.loaded, isFalse);
    expect(rec.faultError, 'instruction budget exceeded');
  });

  test('invokeUiEvent forwards ui_event hook and drains ui events', () async {
    final notifier = container.read(pluginManagerProvider.notifier);
    await notifier.init();

    fakeBridge.queuedUiEvents.add({
      'type': 'ui_open_panel',
      'plugin_id': 'univox.entry_sound',
      'spec': {'title': 'Panel'},
    });
    final res = notifier.invokeUiEvent('univox.entry_sound', {
      'event_type': 'click',
      'id': 'btn1',
    });
    expect(res.ok, isTrue);
    expect(fakeBridge.invocations.last.hook, 'ui_event');
    expect(fakeBridge.invocations.last.payload['id'], 'btn1');
    expect(fakeBridge.queuedUiEvents, isEmpty);
  });
}
