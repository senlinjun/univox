import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/channel.dart';
import '../models/rtmp_stream.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/ui/plugin_icon_resolver.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// Result values the sheet pops with so the caller can react after close.
const channelMenuJoin = 'join';
const channelMenuFileManager = 'file_manager';
const channelMenuWatchStream = 'watch_stream';
const channelMenuStartStream = 'start_stream';
const channelMenuStopStream = 'stop_stream';
const channelMenuCreateSub = 'create_sub';
const channelMenuEdit = 'edit';
const channelMenuMoveUp = 'move_up';
const channelMenuMoveDown = 'move_down';
const channelMenuDelete = 'delete';

/// Result values of [showServerMenu].
const serverMenuCreateChannel = 'create_channel';
const serverMenuEditServer = 'edit_server';

/// Bottom sheet opened by a long press (or swapped short tap) on a channel
/// row. First entry joins the channel, second opens its file management —
/// keep this order when adding further entries later.
Future<String?> showChannelMenu(
  BuildContext context,
  TsChannel channel, {
  bool canCreateChannel = false,
  bool canMoveUp = false,
  bool canMoveDown = false,
  RtmpStreamInfo? activeStream,
  bool canStopStream = false,
  bool showRtmpActions = false,
  List<ResolvedPluginAction> pluginActions = const [],
}) async {
  final al = AppLocalizations.of(context);
  return showModalBottomSheet<String>(
    context: context,
    backgroundColor: GraphiteColors.module,
    elevation: 0,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(GraphiteRadii.module),
      ),
    ),
    builder: (ctx) => SafeArea(
      child: Material(
        type: MaterialType.transparency,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const GraphiteSheetHandle(),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.tag, size: 17, color: GraphiteColors.ink),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        channel.name,
                        style: GraphiteType.moduleHead(),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              const GraphiteHairline(),
              _menuRow(ctx, Icons.login, al.menuEnterChannel, channelMenuJoin),
              if (channel.permissionHints == 0 ||
                  channel.canFileBrowse ||
                  channel.canFileUpload)
                _menuRow(
                  ctx,
                  Icons.folder_open_outlined,
                  al.menuFileManager,
                  channelMenuFileManager,
                ),
              if (showRtmpActions && activeStream != null)
                _menuRow(
                  ctx,
                  Icons.play_circle_outline,
                  al.rtmpWatchStream,
                  channelMenuWatchStream,
                )
              else if (showRtmpActions)
                _menuRow(
                  ctx,
                  Icons.sensors_rounded,
                  al.rtmpStartStream,
                  channelMenuStartStream,
                ),
              if (showRtmpActions && activeStream != null && canStopStream)
                _menuRow(
                  ctx,
                  Icons.stop_circle_outlined,
                  al.rtmpStopStream,
                  channelMenuStopStream,
                ),
              if (canCreateChannel)
                _menuRow(
                  ctx,
                  Icons.add_circle_outline,
                  al.menuCreateChannel,
                  channelMenuCreateSub,
                ),
              if (channel.permissionHints == 0 || channel.canModify)
                _menuRow(
                  ctx,
                  Icons.tune_rounded,
                  al.menuEditChannel,
                  channelMenuEdit,
                ),
              if (canMoveUp)
                _menuRow(
                  ctx,
                  Icons.arrow_upward_rounded,
                  al.menuMoveUp,
                  channelMenuMoveUp,
                ),
              if (canMoveDown)
                _menuRow(
                  ctx,
                  Icons.arrow_downward_rounded,
                  al.menuMoveDown,
                  channelMenuMoveDown,
                ),
              if (channel.permissionHints == 0 || channel.canDelete)
                _menuRow(
                  ctx,
                  Icons.delete_outline,
                  al.menuDeleteChannel,
                  channelMenuDelete,
                ),
              if (pluginActions.isNotEmpty) ...[
                const GraphiteHairline(),
                for (final item in pluginActions)
                  _menuRow(
                    ctx,
                    resolvePluginIcon(item.action.icon),
                    item.action.label,
                    'plugin:${item.pluginId}:${item.action.id}',
                  ),
              ],
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget _menuRow(BuildContext ctx, IconData icon, String label, String value) {
  return ListTile(
    leading: Icon(icon, size: 20, color: GraphiteColors.secondary),
    title: Text(label, style: GraphiteType.rowLabel(color: GraphiteColors.ink)),
    onTap: () => Navigator.of(ctx).pop(value),
  );
}

/// Bottom sheet for a tap / long-press / right-click on the server root node.
Future<String?> showServerMenu(
  BuildContext context, {
  required bool canCreateChannel,
}) async {
  final al = AppLocalizations.of(context);
  return showModalBottomSheet<String>(
    context: context,
    backgroundColor: GraphiteColors.module,
    elevation: 0,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(GraphiteRadii.module),
      ),
    ),
    builder: (ctx) => SafeArea(
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GraphiteSheetHandle(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Row(
                children: [
                  const Icon(
                    Icons.dns_outlined,
                    size: 17,
                    color: GraphiteColors.ink,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      al.menuServerTitle,
                      style: GraphiteType.moduleHead(),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const GraphiteHairline(),
            _menuRow(
              ctx,
              Icons.tune_rounded,
              al.menuEditServer,
              serverMenuEditServer,
            ),
            if (canCreateChannel)
              _menuRow(
                ctx,
                Icons.add_circle_outline,
                al.menuCreateChannel,
                serverMenuCreateChannel,
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    ),
  );
}
