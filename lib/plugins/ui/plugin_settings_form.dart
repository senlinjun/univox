import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/generated/app_localizations.dart';
import '../plugin_manager.dart';
import '../plugin_manifest.dart';

/// Declarative settings form rendered from `manifest.settings`.
class PluginSettingsForm extends ConsumerWidget {
  final PluginRecord plugin;

  const PluginSettingsForm({super.key, required this.plugin});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fields = plugin.manifest.settings;
    if (fields.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < fields.length; i++) ...[
          if (i > 0) const Divider(height: 20, color: Color(0xFF2A2A4A)),
          _buildField(context, ref, fields[i]),
        ],
      ],
    );
  }

  Widget _buildField(
    BuildContext context,
    WidgetRef ref,
    PluginSettingField field,
  ) {
    final notifier = ref.read(pluginManagerProvider.notifier);
    final rawVal = plugin.config[field.key] ?? field.defaultValue;

    switch (field.type) {
      case PluginSettingType.boolToggle:
        final val = rawVal == true;
        return Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    field.label,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                  if (field.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      field.description,
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
            Switch(
              value: val,
              activeTrackColor: Colors.blue,
              onChanged: (v) =>
                  notifier.updateConfigValue(plugin.manifest.id, field.key, v),
            ),
          ],
        );

      case PluginSettingType.slider:
        final min = field.min;
        final max = field.max;
        final numVal = (rawVal is num ? rawVal.toDouble() : min).clamp(
          min,
          max,
        );
        final divisions = ((max - min) / field.step).round();
        final display = field.step >= 1
            ? numVal.toStringAsFixed(0)
            : numVal.toStringAsFixed(2);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    field.label,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
                Text(
                  display,
                  style: const TextStyle(
                    color: Colors.blueAccent,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
            if (field.description.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                field.description,
                style: const TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
            Slider(
              value: numVal,
              min: min,
              max: max,
              divisions: divisions > 0 && divisions <= 200 ? divisions : null,
              activeColor: Colors.blueAccent,
              onChanged: (v) =>
                  notifier.updateConfigValue(plugin.manifest.id, field.key, v),
            ),
          ],
        );

      case PluginSettingType.text:
        return _TextSettingRow(
          label: field.label,
          description: field.description,
          initialValue: rawVal is String ? rawVal : '',
          onSubmitted: (v) =>
              notifier.updateConfigValue(plugin.manifest.id, field.key, v),
        );

      case PluginSettingType.select:
        final current =
            (rawVal is String && field.options.any((o) => o.value == rawVal))
            ? rawVal
            : field.options.first.value;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              field.label,
              style: const TextStyle(color: Colors.white, fontSize: 14),
            ),
            if (field.description.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                field.description,
                style: const TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
            const SizedBox(height: 6),
            DropdownButtonFormField<String>(
              initialValue: current,
              dropdownColor: const Color(0xFF1A1A2E),
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                enabledBorder: OutlineInputBorder(
                  borderSide: BorderSide(color: Color(0xFF2A2A4A)),
                ),
              ),
              items: [
                for (final opt in field.options)
                  DropdownMenuItem(value: opt.value, child: Text(opt.label)),
              ],
              onChanged: (v) {
                if (v != null) {
                  notifier.updateConfigValue(plugin.manifest.id, field.key, v);
                }
              },
            ),
          ],
        );

      case PluginSettingType.file:
        final al = AppLocalizations.of(context);
        final relPath = rawVal is String ? rawVal : '';
        final displayName =
            plugin.config['${field.key}_name'] as String? ??
            (relPath.isNotEmpty ? relPath.split('/').last : '');
        final configured = relPath.isNotEmpty;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        field.label,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        configured ? displayName : al.pluginFileNotSelected,
                        style: const TextStyle(
                          color: Colors.grey,
                          fontSize: 12,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                if (configured && field.previewAudio)
                  IconButton(
                    tooltip: al.pluginFilePreview,
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.play_circle_outline, size: 22),
                    color: Colors.blueAccent,
                    onPressed: () =>
                        _previewFile(context, ref, plugin.manifest.id, relPath),
                  ),
              ],
            ),
            if (field.description.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                field.description,
                style: const TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _pickFile(context, ref, field),
                    icon: const Icon(Icons.upload_file, size: 18),
                    label: Text(al.pluginFilePick),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.blueAccent,
                      side: const BorderSide(color: Color(0xFF2A2A4A)),
                    ),
                  ),
                ),
                if (configured) ...[
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: () => notifier.clearFileSetting(
                      plugin.manifest.id,
                      field.key,
                    ),
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: Text(al.pluginFileClear),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.redAccent,
                      side: const BorderSide(color: Color(0xFF2A2A4A)),
                    ),
                  ),
                ],
              ],
            ),
          ],
        );
    }
  }

  Future<void> _pickFile(
    BuildContext context,
    WidgetRef ref,
    PluginSettingField field,
  ) async {
    PlatformFile? file;
    try {
      file = await FilePicker.pickFile(
        type: field.extensions.isNotEmpty ? FileType.custom : FileType.any,
        allowedExtensions: field.extensions.isNotEmpty
            ? field.extensions
            : null,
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

    await ref
        .read(pluginManagerProvider.notifier)
        .setFileSetting(
          pluginId: plugin.manifest.id,
          settingKey: field.key,
          bytes: bytes,
          fileName: file.name,
        );
  }

  Future<void> _previewFile(
    BuildContext context,
    WidgetRef ref,
    String pluginId,
    String relPath,
  ) async {
    final al = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final rc = await ref
        .read(pluginManagerProvider.notifier)
        .previewAudioFile(pluginId, relPath);
    if (rc != 0) {
      messenger.showSnackBar(SnackBar(content: Text(al.pluginFileInvalid)));
    }
  }
}

class _TextSettingRow extends StatefulWidget {
  final String label;
  final String description;
  final String initialValue;
  final ValueChanged<String> onSubmitted;

  const _TextSettingRow({
    required this.label,
    required this.description,
    required this.initialValue,
    required this.onSubmitted,
  });

  @override
  State<_TextSettingRow> createState() => _TextSettingRowState();
}

class _TextSettingRowState extends State<_TextSettingRow> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void didUpdateWidget(_TextSettingRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialValue != widget.initialValue &&
        _ctrl.text != widget.initialValue) {
      _ctrl.text = widget.initialValue;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.label,
          style: const TextStyle(color: Colors.white, fontSize: 14),
        ),
        if (widget.description.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            widget.description,
            style: const TextStyle(color: Colors.grey, fontSize: 12),
          ),
        ],
        const SizedBox(height: 6),
        TextField(
          controller: _ctrl,
          style: const TextStyle(color: Colors.white, fontSize: 14),
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
            enabledBorder: OutlineInputBorder(
              borderSide: BorderSide(color: Color(0xFF2A2A4A)),
            ),
          ),
          onSubmitted: widget.onSubmitted,
          onTapOutside: (_) => widget.onSubmitted(_ctrl.text),
        ),
      ],
    );
  }
}
