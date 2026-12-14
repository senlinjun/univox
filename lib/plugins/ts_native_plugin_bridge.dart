import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../services/ts_ffi.dart';
import 'plugin_native_bridge.dart';

/// Production bridge forwarding to [TsNative].
class TsNativePluginBridge implements PluginNativeBridge {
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
    final raw = TsNative.pluginLoad(
      id: id,
      version: version,
      dirPath: dirPath,
      entryRel: entryRel,
      permissionsJson: jsonEncode(permissions),
      protocolsJson: jsonEncode(protocols),
      configJson: jsonEncode(config),
      allowedHostsJson: jsonEncode(allowedHosts),
    );
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      return PluginLoadResult(
        ok: decoded['ok'] == true,
        error: decoded['error'] as String?,
      );
    }
    return const PluginLoadResult(ok: false, error: 'invalid response');
  }

  @override
  List<Map<String, dynamic>> pollUiEvents() {
    final raw = TsNative.pluginPollUiEvents();
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded.whereType<Map<String, dynamic>>().toList();
    }
    return const [];
  }

  @override
  bool unloadPlugin(String id) => TsNative.pluginUnload(id);

  @override
  bool setConfig(String id, Map<String, dynamic> config) =>
      TsNative.pluginSetConfig(id, jsonEncode(config));

  @override
  PluginInvokeResult invokeHook(
    String id,
    String hook,
    Map<String, dynamic> payload,
  ) {
    final raw = TsNative.pluginInvoke(id, hook, jsonEncode(payload));
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      return PluginInvokeResult(
        ok: decoded['ok'] == true,
        handled: decoded['handled'] == true,
        error: decoded['error'] as String?,
      );
    }
    return const PluginInvokeResult(ok: false, error: 'invalid response');
  }

  @override
  List<PluginLogEntry> getLogs(String id) {
    final raw = TsNative.pluginGetLogs(id);
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(PluginLogEntry.fromJson)
          .toList();
    }
    return const [];
  }

  @override
  void clearLogs(String id) => TsNative.pluginClearLogs(id);

  @override
  int playLocalWav(Uint8List bytes, {double gain = 1.0}) {
    final ptr = malloc<Uint8>(bytes.length);
    try {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
      return TsNative.audioPlayLocalWav(ptr, bytes.length, gain);
    } finally {
      malloc.free(ptr);
    }
  }

  @override
  bool stopInject() => TsNative.audioStopInject();
}
