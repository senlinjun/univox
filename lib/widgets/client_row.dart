import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/client.dart';
import '../models/group.dart';
import '../models/privilege.dart';
import '../services/avatar_cache.dart';
import '../theme/graphite_query_tokens.dart';

/// A single client row: status icon (+ talking dot), nickname and the
/// identity/status badges. Rendered nested under its channel inside the
/// channel tree, so [channelNeededTalkPower] must be the row's OWN channel's
/// `needed_talk_power` — talk power is per channel, not global.
class ClientRow extends ConsumerWidget {
  final TsClient client;

  /// The client's channel restricts talking when > 0; only then is a
  /// denied-talk-power icon shown.
  final int channelNeededTalkPower;

  /// All server groups on this server (used to resolve a client's primary
  /// server-group identity by name tier). Empty while the group list is
  /// unavailable — privileged badges then stay hidden.
  final List<TsServerGroup> serverGroups;

  /// Left content padding (ListTile's default is 16). The channel tree
  /// passes an indent matching the channel depth.
  final double indent;

  final VoidCallback? onTap;

  const ClientRow({
    super.key,
    required this.client,
    this.channelNeededTalkPower = 0,
    this.serverGroups = const [],
    this.indent = 16,
    this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final al = AppLocalizations.of(context);
    final avatarPath = ref.watch(avatarCacheProvider)[client.avatarHash];
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.only(left: indent, right: 16),
      leading: SizedBox(
        width: 24,
        height: 24,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            if (avatarPath != null)
              // Away/muted clients keep the dimmed look their status icon had.
              Opacity(
                opacity: client.away || client.inputMuted || client.outputMuted
                    ? 0.4
                    : 1.0,
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: client.isTalking
                        ? Border.all(color: GraphiteColors.teal, width: 1.5)
                        : null,
                  ),
                  child: ClipOval(
                    child: Image.file(
                      File(avatarPath),
                      width: 20,
                      height: 20,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.low,
                      gaplessPlayback: true,
                    ),
                  ),
                ),
              )
            else
              Center(
                child: Icon(
                  _clientIcon(client),
                  size: 17,
                  color: _clientColor(client),
                ),
              ),
            if (client.isTalking)
              Positioned(
                right: 1,
                bottom: 1,
                child: Container(
                  width: 5,
                  height: 5,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: GraphiteColors.teal,
                  ),
                ),
              ),
          ],
        ),
      ),
      title: Text(
        client.nickname,
        style: GraphiteType.rowLabel(
          color: client.away ? GraphiteColors.tertiary : GraphiteColors.ink,
          fontWeight: client.isTalking ? FontWeight.w500 : FontWeight.w400,
          fontSize: 14.5,
        ),
      ),
      trailing: _buildStatusIcons(context, client, al),
      onTap: onTap,
    );
  }

  /// Right-side status badges (monochrome Ink / Secondary, no colored hues).
  Widget _buildStatusIcons(
    BuildContext context,
    TsClient client,
    AppLocalizations al,
  ) {
    final icons = <Widget>[];
    void add(IconData icon, Color color, String tooltip) {
      icons.add(
        Tooltip(
          message: tooltip,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Icon(icon, size: 13, color: color),
          ),
        ),
      );
    }

    if (client.isQueryAdmin) {
      add(
        Icons.admin_panel_settings_outlined,
        GraphiteColors.ink,
        al.serverQueryAdmin,
      );
    } else if (client.isQuery) {
      add(Icons.terminal, GraphiteColors.secondary, al.serverQuery);
    }

    final privilegedGroup = _primaryServerGroup(client);
    if (privilegedGroup != null) {
      final tier = privilegeTierOf([privilegedGroup.name]);
      if (tier != PrivilegeTier.none) {
        add(
          tier == PrivilegeTier.admin
              ? Icons.admin_panel_settings_outlined
              : Icons.security_outlined,
          GraphiteColors.ink,
          al.serverGroups(privilegedGroup.name),
        );
      }
    }

    if (client.isChannelCommander) {
      add(
        Icons.military_tech_outlined,
        GraphiteColors.ink,
        al.channelCommander,
      );
    }
    if (client.isPrioritySpeaker) {
      add(
        Icons.keyboard_voice_outlined,
        GraphiteColors.ink,
        al.prioritySpeaker,
      );
    }
    if (client.isRecording) {
      add(Icons.fiber_manual_record_rounded, GraphiteColors.ink, al.recording);
    }

    if (channelNeededTalkPower > 0 && !client.talkPowerGranted) {
      add(Icons.mic_off_outlined, GraphiteColors.secondary, al.talkPowerDenied);
    }

    if (icons.isEmpty) return const SizedBox.shrink();
    return Row(mainAxisSize: MainAxisSize.min, children: icons);
  }

  TsServerGroup? _primaryServerGroup(TsClient client) {
    if (serverGroups.isEmpty || client.serverGroupIds.isEmpty) return null;
    TsServerGroup? best;
    var bestTier = PrivilegeTier.none;
    for (final g in serverGroups) {
      if (!client.serverGroupIds.contains(g.id)) continue;
      final tier = privilegeTierOf([g.name]);
      if (tier.index > bestTier.index) {
        bestTier = tier;
        best = g;
      }
    }
    return best;
  }

  IconData _clientIcon(TsClient client) {
    if (client.away) return Icons.access_time_rounded;
    if (client.outputMuted) return Icons.headset_off_outlined;
    if (client.inputMuted) return Icons.mic_off_outlined;
    return Icons.person_outline_rounded;
  }

  Color _clientColor(TsClient client) {
    if (client.away) return GraphiteColors.tertiary;
    if (client.inputMuted || client.outputMuted) {
      return GraphiteColors.secondary;
    }
    if (client.isTalking) return GraphiteColors.teal;
    return GraphiteColors.text;
  }
}
