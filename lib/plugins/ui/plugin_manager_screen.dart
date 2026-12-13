import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/generated/app_localizations.dart';
import '../plugin_manager.dart';
import '../plugin_package_store.dart';
import 'plugin_detail_screen.dart';
import 'plugin_permission_dialog.dart';

class PluginManagerScreen extends ConsumerWidget {
  const PluginManagerScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final al = AppLocalizations.of(context);
    final state = ref.watch(pluginManagerProvider);
    final notifier = ref.read(pluginManagerProvider.notifier);

    return Scaffold(
      appBar: AppBar(
        title: Text(al.pluginsTitle),
        actions: [
          IconButton(
            tooltip: al.pluginsImport,
            icon: const Icon(Icons.add),
            onPressed: () => _importPlugin(context, ref),
          ),
          PopupMenuButton<String>(
            color: const Color(0xFF1A1A2E),
            onSelected: (value) async {
              if (value == 'restore') {
                await notifier.restoreBundledPlugins();
                if (context.mounted) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text(al.pluginsRestored)));
                }
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'restore',
                child: Text(
                  al.pluginsRestoreBundled,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: state.plugins.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.extension_outlined,
                        size: 48,
                        color: Colors.grey,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        al.pluginsEmpty,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        al.pluginsEmptyHint,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.grey,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton.icon(
                        onPressed: () => _importPlugin(context, ref),
                        icon: const Icon(Icons.upload_file),
                        label: Text(al.pluginsImport),
                      ),
                    ],
                  ),
                ),
              )
            : ListView.separated(
                padding: const EdgeInsets.all(16),
                itemCount: state.plugins.length,
                separatorBuilder: (_, __) => const SizedBox(height: 10),
                itemBuilder: (context, idx) {
                  final p = state.plugins[idx];
                  final m = p.manifest;
                  final statusColor = p.faultError != null
                      ? Colors.redAccent
                      : (p.enabled && p.loaded)
                      ? Colors.green
                      : Colors.grey;
                  final statusLabel = p.faultError != null
                      ? al.pluginFaultStatus
                      : (p.enabled && p.loaded)
                      ? al.pluginActiveStatus
                      : al.pluginDisabledStatus;

                  return Card(
                    color: const Color(0xFF1A1A2E),
                    margin: EdgeInsets.zero,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => PluginDetailScreen(pluginId: m.id),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: statusColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          m.name,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 15,
                                            fontWeight: FontWeight.bold,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        'v${m.version}',
                                        style: const TextStyle(
                                          color: Colors.grey,
                                          fontSize: 12,
                                        ),
                                      ),
                                      if (p.bundled) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.blueAccent.withValues(
                                              alpha: 0.2,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                          ),
                                          child: Text(
                                            al.pluginBundledBadge,
                                            style: const TextStyle(
                                              color: Colors.blueAccent,
                                              fontSize: 10,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                Switch(
                                  value: p.enabled,
                                  activeTrackColor: Colors.blue,
                                  onChanged: (v) =>
                                      notifier.setEnabled(m.id, v),
                                ),
                              ],
                            ),
                            if (m.description.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                m.description,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12.5,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Text(
                                  statusLabel,
                                  style: TextStyle(
                                    color: statusColor,
                                    fontSize: 11.5,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Text(
                                  localizedProtocolScope(al, m.protocols),
                                  style: const TextStyle(
                                    color: Colors.grey,
                                    fontSize: 11.5,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }

  Future<void> _importPlugin(BuildContext context, WidgetRef ref) async {
    final al = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);

    PlatformFile? file;
    try {
      file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['zip', 'univoxplugin'],
      );
    } catch (_) {
      file = null;
    }
    if (file == null) return;

    Uint8List? bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (_) {
      bytes = null;
    }
    if (bytes == null || bytes.isEmpty || !context.mounted) return;

    final notifier = ref.read(pluginManagerProvider.notifier);
    final InspectedPluginPackage inspected;
    try {
      inspected = notifier.inspectZipBytes(bytes);
    } on PluginImportException catch (e) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            al.pluginImportInvalid(
              e.detail.isNotEmpty ? e.detail : '${e.error}',
            ),
          ),
        ),
      );
      return;
    }

    final approved = await showPluginPermissionDialog(
      context,
      inspected.manifest,
    );
    if (!approved || !context.mounted) return;

    await notifier.installInspected(inspected, enable: true);
    if (context.mounted) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(al.pluginImportSuccess(inspected.manifest.name)),
        ),
      );
    }
  }
}
