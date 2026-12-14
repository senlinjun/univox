import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../plugin_manifest.dart';

String localizedPermissionDescription(
  AppLocalizations al,
  PluginPermission perm,
) => switch (perm) {
  PluginPermission.eventsRead => al.pluginPermEventsRead,
  PluginPermission.chatSend => al.pluginPermChatSend,
  PluginPermission.commands => al.pluginPermCommands,
  PluginPermission.moderation => al.pluginPermModeration,
  PluginPermission.notifications => al.pluginPermNotifications,
  PluginPermission.audioSfx => al.pluginPermAudioSfx,
  PluginPermission.audioInject => al.pluginPermAudioInject,
  PluginPermission.audioDsp => al.pluginPermAudioDsp,
  PluginPermission.storage => al.pluginPermStorage,
  PluginPermission.network => al.pluginPermNetwork,
  PluginPermission.rtmpPublish => al.pluginPermRtmpPublish,
};

String localizedProtocolScope(AppLocalizations al, List<String> protocols) {
  if (protocols.contains('*')) return al.pluginProtocolAll;
  return al.pluginProtocolRestricted(protocols.join(', '));
}

/// Modal confirmation dialog shown before installing a third-party plugin zip.
Future<bool> showPluginPermissionDialog(
  BuildContext context,
  PluginManifest manifest,
) async {
  final al = AppLocalizations.of(context);
  final result = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: const Color(0xFF1A1A2E),
      title: Text(
        al.pluginImportTitle,
        style: const TextStyle(color: Colors.white),
      ),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${manifest.name} v${manifest.version}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '${manifest.id} · ${manifest.author}',
              style: const TextStyle(color: Colors.grey, fontSize: 12),
            ),
            if (manifest.description.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                manifest.description,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ],
            const SizedBox(height: 8),
            Text(
              localizedProtocolScope(al, manifest.protocols),
              style: const TextStyle(color: Colors.blueAccent, fontSize: 12),
            ),
            if (manifest.permissions.isNotEmpty) ...[
              const Divider(height: 20, color: Color(0xFF2A2A4A)),
              Text(
                al.pluginPermissionsTitle,
                style: const TextStyle(
                  color: Colors.blueAccent,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),
              for (final perm in manifest.permissions)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        perm.isElevated
                            ? Icons.warning_amber_rounded
                            : Icons.check_circle_outline,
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
                            Row(
                              children: [
                                Text(
                                  perm.wireName,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (perm.isElevated) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.orangeAccent.withValues(
                                        alpha: 0.2,
                                      ),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      al.pluginElevatedBadge,
                                      style: const TextStyle(
                                        color: Colors.orangeAccent,
                                        fontSize: 10,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            Text(
                              localizedPermissionDescription(al, perm),
                              style: const TextStyle(
                                color: Colors.grey,
                                fontSize: 12,
                              ),
                            ),
                            if (perm == PluginPermission.network) ...[
                              const SizedBox(height: 4),
                              Text(
                                manifest.allowedHosts.isEmpty
                                    ? al.pluginAllowedHostsAny
                                    : al.pluginAllowedHostsList(
                                        manifest.allowedHosts.join(', '),
                                      ),
                                style: const TextStyle(
                                  color: Colors.orangeAccent,
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(al.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(al.pluginImportConfirm),
        ),
      ],
    ),
  );
  return result == true;
}
