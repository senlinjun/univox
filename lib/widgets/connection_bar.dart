import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// 52pt transparent navigation bar for the active server session, matching
/// Graphite Query's Screen 4 header (`×` disconnect on left, centered server
/// title with `chevron.down` server menu trigger, status dot + guide on right).
class ConnectionBar extends StatelessWidget {
  final String serverName;
  final bool connected;
  final VoidCallback onDisconnect;
  final VoidCallback? onShowGuide;
  final VoidCallback? onServerMenu;
  final VoidCallback? onPlugins;

  const ConnectionBar({
    super.key,
    required this.serverName,
    required this.connected,
    required this.onDisconnect,
    this.onShowGuide,
    this.onServerMenu,
    this.onPlugins,
  });

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final label = connected ? serverName : al.disconnected;

    return GraphiteNavBar(
      title: label,
      showBack: false,
      onTitleTap: connected ? onServerMenu : null,
      leading: Tooltip(
        message: al.disconnect,
        child: InkWell(
          onTap: onDisconnect,
          borderRadius: BorderRadius.circular(GraphiteRadii.chip),
          child: const SizedBox(
            width: 36,
            height: 36,
            child: Icon(
              Icons.close_rounded,
              size: 20,
              color: GraphiteColors.ink,
            ),
          ),
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: connected ? GraphiteColors.ink : GraphiteColors.outline,
            ),
          ),
          if (onPlugins != null) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: al.pluginsTitle,
              child: InkWell(
                onTap: onPlugins,
                borderRadius: BorderRadius.circular(GraphiteRadii.chip),
                child: const SizedBox(
                  width: 36,
                  height: 36,
                  child: Icon(
                    Icons.extension_outlined,
                    size: 18,
                    color: GraphiteColors.secondary,
                  ),
                ),
              ),
            ),
          ],
          if (onShowGuide != null) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: al.guide,
              child: InkWell(
                onTap: onShowGuide,
                borderRadius: BorderRadius.circular(GraphiteRadii.chip),
                child: const SizedBox(
                  width: 36,
                  height: 36,
                  child: Icon(
                    Icons.help_outline_rounded,
                    size: 18,
                    color: GraphiteColors.secondary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
