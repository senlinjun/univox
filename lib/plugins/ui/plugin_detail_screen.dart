import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/generated/app_localizations.dart';
import '../../models/ts_state.dart';
import '../plugin_manager.dart';
import '../plugin_manifest.dart';
import '../plugin_native_bridge.dart';
import 'plugin_panel_screen.dart';
import 'plugin_permission_dialog.dart';
import 'plugin_settings_form.dart';

class PluginDetailScreen extends ConsumerStatefulWidget {
  final String pluginId;

  const PluginDetailScreen({super.key, required this.pluginId});

  @override
  ConsumerState<PluginDetailScreen> createState() => _PluginDetailScreenState();
}

class _PluginDetailScreenState extends ConsumerState<PluginDetailScreen> {
  List<PluginLogEntry> _logs = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshLogs());
  }

  void _refreshLogs() {
    if (!mounted) return;
    setState(() {
      _logs = ref.read(pluginManagerProvider.notifier).getLogs(widget.pluginId);
    });
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final plugin = ref.watch(
      pluginManagerProvider.select((s) => s.byId(widget.pluginId)),
    );

    if (plugin == null) {
      return Scaffold(
        appBar: AppBar(title: Text(al.pluginsTitle)),
        body: const SizedBox.shrink(),
      );
    }

    final notifier = ref.read(pluginManagerProvider.notifier);
    final m = plugin.manifest;

    return Scaffold(
      appBar: AppBar(title: Text(m.name)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              color: const Color(0xFF1A1A2E),
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${m.name} v${m.version}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${m.id} · ${m.author}',
                                style: const TextStyle(
                                  color: Colors.grey,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: plugin.enabled,
                          activeTrackColor: Colors.blue,
                          onChanged: (v) async {
                            await notifier.setEnabled(m.id, v);
                            _refreshLogs();
                          },
                        ),
                      ],
                    ),
                    if (m.description.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        m.description,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      localizedProtocolScope(al, m.protocols),
                      style: const TextStyle(
                        color: Colors.blueAccent,
                        fontSize: 12,
                      ),
                    ),
                    if (plugin.faultError != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: Colors.redAccent.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Text(
                          plugin.faultError!,
                          style: const TextStyle(
                            color: Colors.redAccent,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                    if (m.panelAction != null &&
                        plugin.enabled &&
                        plugin.loaded) ...[
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          icon: const Icon(Icons.open_in_new, size: 17),
                          label: Text(al.pluginOpenPanel),
                          onPressed: () {
                            final conn = ref.read(tsConnectionProvider);
                            notifier.invokeUiAction(m.id, m.panelAction!, {
                              'offline': !conn.connected,
                              'protocol': conn.activeProtocol.wireValue,
                            });
                            final wide =
                                MediaQuery.sizeOf(context).width >= 720;
                            showPluginPanel(context, asDialog: wide);
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (m.settings.isNotEmpty) ...[
              const SizedBox(height: 20),
              _sectionTitle(al.pluginSettingsTitle),
              const SizedBox(height: 8),
              Card(
                color: const Color(0xFF1A1A2E),
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: PluginSettingsForm(plugin: plugin),
                ),
              ),
            ],
            if (m.permissions.isNotEmpty) ...[
              const SizedBox(height: 20),
              _sectionTitle(al.pluginPermissionsTitle),
              const SizedBox(height: 8),
              Card(
                color: const Color(0xFF1A1A2E),
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final perm in m.permissions)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Row(
                            children: [
                              Icon(
                                perm.isElevated
                                    ? Icons.warning_amber_rounded
                                    : Icons.verified_user_outlined,
                                size: 16,
                                color: perm.isElevated
                                    ? Colors.orangeAccent
                                    : Colors.blueAccent,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${perm.wireName} — ${localizedPermissionDescription(al, perm)}',
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12.5,
                                      ),
                                    ),
                                    if (perm == PluginPermission.network)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 2),
                                        child: Text(
                                          m.allowedHosts.isEmpty
                                              ? al.pluginAllowedHostsAny
                                              : al.pluginAllowedHostsList(
                                                  m.allowedHosts.join(', '),
                                                ),
                                          style: const TextStyle(
                                            color: Colors.orangeAccent,
                                            fontSize: 11.5,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),
            Row(
              children: [
                _sectionTitle(al.pluginLogsTitle),
                const Spacer(),
                TextButton(
                  onPressed: _refreshLogs,
                  child: Text(al.pluginLogsRefresh),
                ),
                TextButton(
                  onPressed: () {
                    notifier.clearLogs(m.id);
                    _refreshLogs();
                  },
                  child: Text(al.pluginLogsClear),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Card(
              color: const Color(0xFF1A1A2E),
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: _logs.isEmpty
                    ? Text(
                        al.pluginLogsEmpty,
                        style: const TextStyle(
                          color: Colors.grey,
                          fontSize: 12,
                        ),
                      )
                    : SizedBox(
                        height: 180,
                        child: ListView.builder(
                          itemCount: _logs.length,
                          itemBuilder: (_, idx) {
                            final e = _logs[_logs.length - 1 - idx];
                            final color = e.level == 'error'
                                ? Colors.redAccent
                                : e.level == 'warn'
                                ? Colors.orangeAccent
                                : Colors.white70;
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                '[${e.level}] ${e.message}',
                                style: TextStyle(
                                  color: color,
                                  fontFamily: 'monospace',
                                  fontSize: 11.5,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 24),
            OutlinedButton.icon(
              onPressed: () => _confirmUninstall(context, m.id, m.name),
              icon: const Icon(Icons.delete_outline, size: 18),
              label: Text(al.pluginUninstall),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.redAccent,
                side: const BorderSide(color: Colors.redAccent),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) => Text(
    text,
    style: const TextStyle(
      color: Colors.blueAccent,
      fontSize: 13,
      fontWeight: FontWeight.bold,
      letterSpacing: 0.5,
    ),
  );

  Future<void> _confirmUninstall(
    BuildContext context,
    String id,
    String name,
  ) async {
    final al = AppLocalizations.of(context);
    final nav = Navigator.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A2E),
        title: Text(
          al.pluginUninstall,
          style: const TextStyle(color: Colors.white),
        ),
        content: Text(
          al.pluginUninstallConfirm(name),
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(al.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              al.delete,
              style: const TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await ref.read(pluginManagerProvider.notifier).uninstallPlugin(id);
      if (mounted) nav.pop();
    }
  }
}
