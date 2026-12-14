import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'plugin_manifest.dart';
import 'plugin_native_bridge.dart';
import 'plugin_package_store.dart';
import 'ts_native_plugin_bridge.dart';
import 'ui/plugin_panel_controller.dart';

class PluginRecord {
  final PluginManifest manifest;
  final String dirPath;
  final bool bundled;
  final bool enabled;
  final bool loaded;
  final String? faultError;
  final Map<String, dynamic> config;

  const PluginRecord({
    required this.manifest,
    required this.dirPath,
    required this.bundled,
    required this.enabled,
    required this.loaded,
    this.faultError,
    required this.config,
  });

  PluginRecord copyWith({
    PluginManifest? manifest,
    String? dirPath,
    bool? bundled,
    bool? enabled,
    bool? loaded,
    Object? faultError = _sentinel,
    Map<String, dynamic>? config,
  }) => PluginRecord(
    manifest: manifest ?? this.manifest,
    dirPath: dirPath ?? this.dirPath,
    bundled: bundled ?? this.bundled,
    enabled: enabled ?? this.enabled,
    loaded: loaded ?? this.loaded,
    faultError: faultError == _sentinel
        ? this.faultError
        : faultError as String?,
    config: config ?? this.config,
  );
}

const _sentinel = Object();

class ResolvedPluginAction {
  final String pluginId;
  final String pluginName;
  final PluginUiActionContribution action;

  const ResolvedPluginAction({
    required this.pluginId,
    required this.pluginName,
    required this.action,
  });
}

class ResolvedPluginCommand {
  final String pluginId;
  final PluginCommandContribution command;

  const ResolvedPluginCommand({required this.pluginId, required this.command});
}

class PluginManagerState {
  final bool initialized;
  final List<PluginRecord> plugins;

  const PluginManagerState({this.initialized = false, this.plugins = const []});

  PluginManagerState copyWith({
    bool? initialized,
    List<PluginRecord>? plugins,
  }) => PluginManagerState(
    initialized: initialized ?? this.initialized,
    plugins: plugins ?? this.plugins,
  );

  PluginRecord? byId(String id) {
    for (final p in plugins) {
      if (p.manifest.id == id) return p;
    }
    return null;
  }

  List<ResolvedPluginAction> toolbarActionsFor(String activeProtocol) => [
    for (final p in plugins)
      if (p.enabled && p.loaded)
        for (final a in p.manifest.toolbarActions)
          if (p.manifest.contributionMatches(
            a.protocols,
            a.requiresCapability,
            activeProtocol,
          ))
            ResolvedPluginAction(
              pluginId: p.manifest.id,
              pluginName: p.manifest.name,
              action: a,
            ),
  ];

  List<ResolvedPluginAction> channelMenuActionsFor(String activeProtocol) => [
    for (final p in plugins)
      if (p.enabled && p.loaded)
        for (final a in p.manifest.channelMenuActions)
          if (p.manifest.contributionMatches(
            a.protocols,
            a.requiresCapability,
            activeProtocol,
          ))
            ResolvedPluginAction(
              pluginId: p.manifest.id,
              pluginName: p.manifest.name,
              action: a,
            ),
  ];

  List<ResolvedPluginAction> clientMenuActionsFor(String activeProtocol) => [
    for (final p in plugins)
      if (p.enabled && p.loaded)
        for (final a in p.manifest.clientMenuActions)
          if (p.manifest.contributionMatches(
            a.protocols,
            a.requiresCapability,
            activeProtocol,
          ))
            ResolvedPluginAction(
              pluginId: p.manifest.id,
              pluginName: p.manifest.name,
              action: a,
            ),
  ];

  List<ResolvedPluginCommand> commandsFor(String activeProtocol) => [
    for (final p in plugins)
      if (p.enabled && p.loaded)
        for (final c in p.manifest.commands)
          if (p.manifest.contributionMatches(
            c.protocols,
            c.requiresCapability,
            activeProtocol,
          ))
            ResolvedPluginCommand(pluginId: p.manifest.id, command: c),
  ];
}

final pluginNativeBridgeProvider = Provider<PluginNativeBridge>(
  (ref) => TsNativePluginBridge(),
);

final pluginPackageStoreProvider = Provider<PluginPackageStore>(
  (ref) => PluginPackageStore(),
);

final pluginManagerProvider =
    NotifierProvider<PluginManagerNotifier, PluginManagerState>(
      PluginManagerNotifier.new,
    );

class PluginManagerNotifier extends Notifier<PluginManagerState> {
  Future<void>? _initFuture;

  PluginNativeBridge get _bridge => ref.read(pluginNativeBridgeProvider);
  PluginPackageStore get _store => ref.read(pluginPackageStoreProvider);

  @override
  PluginManagerState build() => const PluginManagerState();

  /// Seeds bundled plugins (including legacy Entry Sound migration) and loads
  /// all enabled dynamic plugins into the Rust JavaScript host.
  Future<void> init() {
    if (state.initialized) return Future.value();
    return _initFuture ??= _doInit();
  }

  Future<void> _doInit() async {
    try {
      await _store.seedBundledPlugins();
      await _reloadAllFromDisk();
    } finally {
      _initFuture = null;
    }
  }

  Future<void> _reloadAllFromDisk() async {
    final prefs = await SharedPreferences.getInstance();
    final enabledIds =
        (prefs.getStringList(PluginPackageStore.enabledIdsKey) ??
                const <String>[])
            .toSet();
    final installed = await _store.listInstalled();

    final records = <PluginRecord>[];
    for (final pkg in installed) {
      final mergedCfg = _mergedConfig(prefs, pkg.manifest);
      final enabled = enabledIds.contains(pkg.manifest.id);
      var loaded = false;
      String? fault;
      if (enabled) {
        final res = _loadIntoNative(pkg.manifest, pkg.dirPath, mergedCfg);
        loaded = res.ok;
        fault = res.ok ? null : res.error;
      }
      records.add(
        PluginRecord(
          manifest: pkg.manifest,
          dirPath: pkg.dirPath,
          bundled: pkg.bundled,
          enabled: enabled,
          loaded: loaded,
          faultError: fault,
          config: mergedCfg,
        ),
      );
    }
    state = PluginManagerState(initialized: true, plugins: records);
  }

  Map<String, dynamic> _mergedConfig(
    SharedPreferences prefs,
    PluginManifest manifest,
  ) {
    final defaults = manifest.defaultConfig();
    final saved = PluginPackageStore.loadConfigSync(prefs, manifest.id);
    return {...defaults, ...saved};
  }

  PluginLoadResult _loadIntoNative(
    PluginManifest manifest,
    String dirPath,
    Map<String, dynamic> config,
  ) {
    return _bridge.loadPlugin(
      id: manifest.id,
      version: manifest.version,
      dirPath: dirPath,
      entryRel: manifest.entry,
      permissions: manifest.permissions.map((p) => p.wireName).toList(),
      protocols: manifest.protocols,
      config: config,
      allowedHosts: manifest.allowedHosts,
    );
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final rec = state.byId(id);
    if (rec == null) return;

    final prefs = await SharedPreferences.getInstance();
    final enabledSet =
        (prefs.getStringList(PluginPackageStore.enabledIdsKey) ??
                const <String>[])
            .toSet();

    var loaded = false;
    String? fault;
    if (enabled) {
      enabledSet.add(id);
      final res = _loadIntoNative(rec.manifest, rec.dirPath, rec.config);
      loaded = res.ok;
      fault = res.ok ? null : res.error;
    } else {
      enabledSet.remove(id);
      _bridge.unloadPlugin(id);
    }

    await prefs.setStringList(
      PluginPackageStore.enabledIdsKey,
      enabledSet.toList(),
    );
    state = state.copyWith(
      plugins: [
        for (final p in state.plugins)
          if (p.manifest.id == id)
            p.copyWith(enabled: enabled, loaded: loaded, faultError: fault)
          else
            p,
      ],
    );
  }

  Future<void> updateConfigValue(String id, String key, dynamic value) async {
    final rec = state.byId(id);
    if (rec == null) return;
    final nextCfg = {...rec.config, key: value};
    await _persistConfig(id, nextCfg);
    if (rec.loaded) {
      _bridge.setConfig(id, nextCfg);
    }
    state = state.copyWith(
      plugins: [
        for (final p in state.plugins)
          if (p.manifest.id == id) p.copyWith(config: nextCfg) else p,
      ],
    );
  }

  Future<void> setFileSetting({
    required String pluginId,
    required String settingKey,
    required Uint8List bytes,
    required String fileName,
  }) async {
    final rec = state.byId(pluginId);
    if (rec == null) return;
    final rel = await _store.storeSettingFile(
      pluginId: pluginId,
      settingKey: settingKey,
      bytes: bytes,
      fileName: fileName,
    );
    final nextCfg = {
      ...rec.config,
      settingKey: rel,
      '${settingKey}_name': fileName,
    };
    await _persistConfig(pluginId, nextCfg);
    if (rec.loaded) {
      _bridge.setConfig(pluginId, nextCfg);
    }
    state = state.copyWith(
      plugins: [
        for (final p in state.plugins)
          if (p.manifest.id == pluginId) p.copyWith(config: nextCfg) else p,
      ],
    );
  }

  Future<void> clearFileSetting(String pluginId, String settingKey) async {
    final rec = state.byId(pluginId);
    if (rec == null) return;
    final oldRel = rec.config[settingKey];
    if (oldRel is String && oldRel.isNotEmpty) {
      await _store.clearSettingFile(pluginId: pluginId, relPath: oldRel);
    }
    final nextCfg = {...rec.config, settingKey: '', '${settingKey}_name': ''};
    await _persistConfig(pluginId, nextCfg);
    if (rec.loaded) {
      _bridge.setConfig(pluginId, nextCfg);
    }
    state = state.copyWith(
      plugins: [
        for (final p in state.plugins)
          if (p.manifest.id == pluginId) p.copyWith(config: nextCfg) else p,
      ],
    );
  }

  Future<void> _persistConfig(String id, Map<String, dynamic> cfg) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '${PluginPackageStore.configPrefix}$id',
      jsonEncode(cfg),
    );
  }

  InspectedPluginPackage inspectZipBytes(Uint8List bytes) =>
      _store.inspectZipBytes(bytes);

  Future<PluginRecord> installInspected(
    InspectedPluginPackage pkg, {
    bool enable = true,
  }) async {
    final installed = await _store.installInspected(pkg);
    final prefs = await SharedPreferences.getInstance();
    final enabledSet =
        (prefs.getStringList(PluginPackageStore.enabledIdsKey) ??
                const <String>[])
            .toSet();
    if (enable) {
      enabledSet.add(installed.manifest.id);
    }
    await prefs.setStringList(
      PluginPackageStore.enabledIdsKey,
      enabledSet.toList(),
    );

    final cfg = _mergedConfig(prefs, installed.manifest);
    var loaded = false;
    String? fault;
    if (enable) {
      final res = _loadIntoNative(installed.manifest, installed.dirPath, cfg);
      loaded = res.ok;
      fault = res.ok ? null : res.error;
    }

    final record = PluginRecord(
      manifest: installed.manifest,
      dirPath: installed.dirPath,
      bundled: installed.bundled,
      enabled: enable,
      loaded: loaded,
      faultError: fault,
      config: cfg,
    );
    state = state.copyWith(
      plugins: [
        for (final p in state.plugins)
          if (p.manifest.id != record.manifest.id) p,
        record,
      ],
    );
    return record;
  }

  Future<void> uninstallPlugin(String id) async {
    _bridge.unloadPlugin(id);
    await _store.uninstall(id);
    state = state.copyWith(
      plugins: state.plugins.where((p) => p.manifest.id != id).toList(),
    );
  }

  Future<void> restoreBundledPlugins() async {
    await _store.seedBundledPlugins(force: true);
    await _reloadAllFromDisk();
  }

  void handleRustPluginEvent(
    Map<String, dynamic> event, {
    required void Function(String conversation, String message) onSystemMessage,
    required void Function(String title, String body) onNotify,
    required void Function(String message) onToast,
  }) {
    final type = event['type'] as String? ?? '';
    if (type == 'plugin_host_call') {
      final action = event['action'] as String? ?? '';
      final payload =
          event['payload'] as Map<String, dynamic>? ??
          const <String, dynamic>{};
      switch (action) {
        case 'chat_system_message':
          final conv = payload['conversation'] as String? ?? 'channel';
          final msg = payload['message'] as String? ?? '';
          if (msg.isNotEmpty) onSystemMessage(conv, msg);
        case 'notify':
          final title = payload['title'] as String? ?? '';
          final body = payload['body'] as String? ?? '';
          onNotify(title, body);
        case 'toast':
          final msg = payload['message'] as String? ?? '';
          if (msg.isNotEmpty) onToast(msg);
      }
      return;
    }

    if (type == 'plugin_fault') {
      final id = event['plugin_id'] as String? ?? '';
      final err = event['error'] as String? ?? 'Plugin error';
      final disabled = event['disabled'] == true;
      state = state.copyWith(
        plugins: [
          for (final p in state.plugins)
            if (p.manifest.id == id)
              p.copyWith(
                faultError: err,
                enabled: disabled ? false : p.enabled,
                loaded: disabled ? false : p.loaded,
              )
            else
              p,
        ],
      );
      if (disabled) {
        SharedPreferences.getInstance().then((prefs) async {
          final enabledSet =
              (prefs.getStringList(PluginPackageStore.enabledIdsKey) ??
                      const <String>[])
                  .toSet()
                ..remove(id);
          await prefs.setStringList(
            PluginPackageStore.enabledIdsKey,
            enabledSet.toList(),
          );
        });
      }
    }
  }

  /// Intercepts slash commands starting with `/`. Returns true when handled
  /// locally by `/help` or a plugin command so the message is not sent to chat.
  bool tryHandleSlashCommand({
    required String rawText,
    required String conversation,
    required String activeProtocol,
    required void Function(String conversation, String message) onSystemMessage,
  }) {
    final trimmed = rawText.trim();
    if (!trimmed.startsWith('/')) return false;

    final body = trimmed.substring(1).trim();
    if (body.isEmpty) return false;

    final space = body.indexOf(RegExp(r'\s'));
    final cmdName = (space < 0 ? body : body.substring(0, space)).toLowerCase();
    final args = space < 0 ? '' : body.substring(space + 1).trim();

    final cmds = state.commandsFor(activeProtocol);
    if (cmdName == 'help') {
      if (cmds.isEmpty) {
        onSystemMessage(conversation, '/help — no plugin commands active');
      } else {
        final lines = cmds
            .map(
              (c) => c.command.description.isNotEmpty
                  ? '${c.command.usage} — ${c.command.description}'
                  : c.command.usage,
            )
            .join('\n');
        onSystemMessage(conversation, lines);
      }
      return true;
    }

    for (final entry in cmds) {
      if (entry.command.name.toLowerCase() == cmdName) {
        final res = _bridge.invokeHook(entry.pluginId, 'command', {
          'command': cmdName,
          'args': args,
          'conversation': conversation,
          'protocol': activeProtocol,
        });
        pollPluginUiEvents();
        if (!res.ok && res.error != null) {
          onSystemMessage(conversation, '/$cmdName error: ${res.error}');
        }
        return true;
      }
    }
    return false;
  }

  PluginInvokeResult invokeUiAction(
    String pluginId,
    String actionId,
    Map<String, dynamic> payload,
  ) {
    final res = _bridge.invokeHook(pluginId, 'ui_action', {
      'action_id': actionId,
      ...payload,
    });
    pollPluginUiEvents();
    return res;
  }

  PluginInvokeResult invokeUiEvent(
    String pluginId,
    Map<String, dynamic> event,
  ) {
    final res = _bridge.invokeHook(pluginId, 'ui_event', event);
    pollPluginUiEvents();
    return res;
  }

  void pollPluginUiEvents() {
    List<Map<String, dynamic>> events;
    try {
      events = _bridge.pollUiEvents();
    } catch (_) {
      return;
    }
    if (events.isEmpty) return;
    final panelCtrl = ref.read(pluginPanelProvider.notifier);
    for (final ev in events) {
      final pid = ev['plugin_id'] as String? ?? '';
      final pluginName = state.byId(pid)?.manifest.name ?? pid;
      panelCtrl.handleUiEvent(ev, pluginName: pluginName);
    }
  }

  List<PluginLogEntry> getLogs(String id) => _bridge.getLogs(id);

  void clearLogs(String id) => _bridge.clearLogs(id);

  /// Plays a WAV file stored inside [pluginId]'s directory locally via Rust SFX.
  Future<int> previewAudioFile(String pluginId, String relPath) async {
    final rec = state.byId(pluginId);
    if (rec == null || relPath.isEmpty || relPath.contains('..')) return 3;
    final norm = relPath.replaceAll('\\', '/');
    if (norm.startsWith('/') || norm.contains(':')) return 3;
    final file = File('${rec.dirPath}/$norm');
    if (!await file.exists()) return 3;
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) return 3;
    return _bridge.playLocalWav(bytes);
  }
}
