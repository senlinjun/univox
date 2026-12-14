import 'dart:typed_data';

class PluginLogEntry {
  final int tsMs;
  final String level;
  final String message;

  const PluginLogEntry({
    required this.tsMs,
    required this.level,
    required this.message,
  });

  factory PluginLogEntry.fromJson(Map<String, dynamic> json) => PluginLogEntry(
    tsMs: (json['ts_ms'] as num?)?.toInt() ?? 0,
    level: json['level'] as String? ?? 'info',
    message: json['message'] as String? ?? '',
  );
}

class PluginLoadResult {
  final bool ok;
  final String? error;

  const PluginLoadResult({required this.ok, this.error});
}

class PluginInvokeResult {
  final bool ok;
  final bool handled;
  final String? error;

  const PluginInvokeResult({
    required this.ok,
    this.handled = false,
    this.error,
  });
}

/// Abstract bridge to the native Rust plugin host & audio engine.
/// Overridden with a pure-Dart fake in unit tests so `DynamicLibrary.open`
/// is never triggered inside the test isolate.
abstract class PluginNativeBridge {
  PluginLoadResult loadPlugin({
    required String id,
    required String version,
    required String dirPath,
    required String entryRel,
    required List<String> permissions,
    required List<String> protocols,
    required Map<String, dynamic> config,
    List<String> allowedHosts = const [],
  });

  List<Map<String, dynamic>> pollUiEvents();

  bool unloadPlugin(String id);

  bool setConfig(String id, Map<String, dynamic> config);

  PluginInvokeResult invokeHook(
    String id,
    String hook,
    Map<String, dynamic> payload,
  );

  List<PluginLogEntry> getLogs(String id);

  void clearLogs(String id);

  int playLocalWav(Uint8List bytes, {double gain = 1.0});

  bool stopInject();
}
