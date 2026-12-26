import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/generated/app_localizations.dart';

import '../models/channel.dart';
import '../models/client.dart';
import '../models/group.dart';
import '../models/privilege.dart';
import '../models/recording_settings.dart';
import '../models/rtmp_stream.dart';
import '../models/server_info.dart';
import '../models/ts_state.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/ui/plugin_icon_resolver.dart';
import '../plugins/ui/plugin_manager_screen.dart';
import '../plugins/ui/plugin_panel_controller.dart';
import '../plugins/ui/plugin_panel_screen.dart';
import '../screens/file_manager_screen.dart';
import '../screens/rtmp_player_screen.dart';
import '../services/avatar_cache.dart';
import '../services/avatar_upload.dart';
import '../services/foreground_service.dart';
import '../services/recording_service.dart';
import '../services/rtmp_service.dart';
import '../services/ts_ffi.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';
import '../widgets/channel_edit_screen.dart';
import '../widgets/channel_menu.dart';
import '../widgets/channel_password_dialog.dart';
import '../widgets/channel_tree.dart';
import '../widgets/chat_panel.dart';
import '../widgets/connection_bar.dart';
import '../widgets/position_edit_screen.dart';
import '../widgets/privilege_key_dialog.dart';
import '../widgets/rtmp_publish_dialog.dart';
import '../widgets/server_edit_screen.dart';
import '../widgets/spotlight_tour.dart';
import '../widgets/voice_settings_panel.dart';

class ServerScreen extends ConsumerStatefulWidget {
  const ServerScreen({super.key});

  @override
  ConsumerState<ServerScreen> createState() => _ServerScreenState();
}

class _ServerScreenState extends ConsumerState<ServerScreen> {
  /// Cached server-group list for the user-list privilege badges. Refreshed
  /// only when the server (name) changes or the list is still empty (the
  /// group list arrives shortly after connect, not with the first roster).
  List<TsServerGroup> _serverGroups = const [];
  String _serverGroupsKey = '';

  // Targets for the first-use spotlight guide.
  final GlobalKey _micKey = GlobalKey();
  final GlobalKey _recordKey = GlobalKey();
  final GlobalKey _speakerKey = GlobalKey();
  final GlobalKey _chatKey = GlobalKey();
  final GlobalKey _treeKey = GlobalKey();
  final GlobalKey _treeBodyKey = GlobalKey();

  /// Loads (and caches) the server group list for the privilege badges.
  /// Cheap guard: only FFI when the server changed or the list is still
  /// empty (which happens while the servergrouplist answer is in flight).
  void _maybeRefreshServerGroups() {
    final conn = ref.read(tsConnectionProvider);
    if (!conn.connected) return;
    if (_serverGroupsKey == conn.serverName && _serverGroups.isNotEmpty) {
      return;
    }
    _serverGroupsKey = conn.serverName;
    try {
      _serverGroups = TsNative.getServerGroups()
          .map(TsServerGroup.fromJson)
          .toList();
    } catch (_) {
      _serverGroups = const [];
    }
  }

  /// Show the control-bar guide the first time the server screen is opened.
  /// Deferred to the first successful connect (see [_onConnected]).
  Future<void> _maybeAutoShowGuide() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('tour_server_shown') ?? false) return;
    await prefs.setBool('tour_server_shown', true);
    if (!mounted) return;
    await _showGuide();
  }

  /// Runs right after the first successful connect: shows the OEM
  /// battery/auto-start guide first, then the spotlight tour.
  Future<void> _onConnected() async {
    await _maybeShowOemGuide();
    if (!mounted) return;
    await _maybeAutoShowGuide();
    if (!mounted) return;
    // The server asked for a privilege key (typically the very first login
    // on a fresh server): prompt after the guides so the dialogs don't
    // overlap. No-op when a token was already submitted with clientinit.
    if (ref.read(tsConnectionProvider).askForPrivilegeKey) {
      await _showPrivilegeKeyDialog();
    }
  }

  /// Opens the privilege-key prompt and, on submit, redeems the key.
  Future<void> _showPrivilegeKeyDialog() async {
    ref.read(tsConnectionProvider.notifier).clearAskForPrivilegeKey();
    if (!mounted) return;
    final token = await showPrivilegeKeyDialog(context);
    if (!mounted || token == null || token.trim().isEmpty) return;
    await _submitPrivilegeKey(token.trim());
  }

  /// Sends the key and reports the outcome. The server only acks the
  /// command — an invalid or used key may be silently ignored, so the own
  /// server groups are polled for a change before claiming success.
  Future<void> _submitPrivilegeKey(String token) async {
    final al = AppLocalizations.of(context);
    final before = _ownServerGroups();
    final error = await ref
        .read(tsConnectionProvider.notifier)
        .usePrivilegeKey(token);
    if (!mounted) return;
    if (error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    var granted = false;
    for (var i = 0; i < 12; i++) {
      await Future.delayed(const Duration(milliseconds: 500));
      if (!mounted) return;
      final now = _ownServerGroups();
      if (now.length != before.length || now.any((g) => !before.contains(g))) {
        granted = true;
        break;
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          granted ? al.privilegeKeyGranted : al.privilegeKeyNoEffect,
        ),
      ),
    );
  }

  /// The own client's current server group ids (empty when unknown).
  Set<int> _ownServerGroups() {
    final st = ref.read(tsConnectionProvider);
    final own = st.clients.where((c) => c.id == st.ownClientId).firstOrNull;
    return own?.serverGroupIds.toSet() ?? {};
  }

  Future<void> _showGuide() async {
    final al = AppLocalizations.of(context);
    // The channel-tree step needs the left panel mounted, which only exists
    // while connected (a missing target would stall the tour with no bubble).
    final connected = ref.read(tsConnectionProvider).connected;
    await showSpotlightTour(context, [
      TourStep(
        targetKey: _micKey,
        padding: 4,
        title: al.guideMicTitle,
        description: al.guideMicDesc,
      ),
      TourStep(
        targetKey: _recordKey,
        padding: 4,
        title: al.guideRecordTitle,
        description: al.guideRecordDesc,
      ),
      TourStep(
        targetKey: _speakerKey,
        padding: 4,
        title: al.guideSpeakerTitle,
        description: al.guideSpeakerDesc,
      ),
      TourStep(
        targetKey: _chatKey,
        padding: 4,
        title: al.guideChatTitle,
        description: al.guideChatDesc,
      ),
      // The bubble caps its description at 4 lines, so the merged tree is
      // explained in three short steps instead of one long paragraph.
      if (connected) ...[
        TourStep(
          targetKey: _treeKey,
          padding: 4,
          title: al.guideChannelsTitle,
          description: al.guideChannelsDesc,
        ),
        TourStep(
          targetKey: _treeBodyKey,
          padding: 4,
          title: al.guideMembersTitle,
          description: al.guideMembersDesc,
        ),
        TourStep(
          targetKey: _treeBodyKey,
          padding: 4,
          title: al.guideMemberActionsTitle,
          description: al.guideMemberActionsDesc,
        ),
      ],
    ]);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(tsConnectionProvider.select((s) => s.connected), (prev, next) {
      if (prev == true && !next && mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
      if (prev == false && next && mounted) {
        _onConnected();
      }
    });
    // Pop on connect failure (connecting finished without success)
    ref.listen(tsConnectionProvider.select((s) => s.connecting), (prev, next) {
      if (prev == true && !next && mounted) {
        final st = ref.read(tsConnectionProvider);
        if (!st.connected) {
          Navigator.of(context).pop(st.error);
        }
      }
    });
    final conn = ref.watch(tsConnectionProvider);
    _maybeRefreshServerGroups();
    // Wrong password on a channel join: the selection was already rolled
    // back in ts_state — re-open the prompt with an error message and let
    // the user retry (or cancel to stay where they are).
    ref.listen(tsConnectionProvider.select((s) => s.failedPasswordChannelId), (
      prev,
      next,
    ) async {
      if (next == null || !mounted) return;
      final st = ref.read(tsConnectionProvider);
      final name =
          st.channels.where((c) => c.id == next).firstOrNull?.name ?? '';
      final al = AppLocalizations.of(context);
      final pw = await showChannelPasswordDialog(
        context,
        channelName: name,
        errorMessage: al.channelPasswordWrong,
      );
      if (!mounted) return;
      ref.read(tsConnectionProvider.notifier).clearPasswordRejection();
      if (pw == null || pw.isEmpty) return;
      ref.read(tsConnectionProvider.notifier).selectChannel(next, password: pw);
    });
    // Incoming poke: the in-app popup (the app's only popup). Fires on every
    // platform, regardless of the notification settings.
    ref.listen(tsConnectionProvider.select((s) => s.pokeInfo), (prev, next) {
      if (next == null || !mounted) return;
      _showPokeReceivedDialog(next);
    });
    ref.listen(tsConnectionProvider.select((s) => s.pluginToastMessage), (
      prev,
      next,
    ) {
      if (next == null || next.isEmpty || !mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(next)));
      ref.read(tsConnectionProvider.notifier).clearPluginToast();
    });
    ref.listen(pluginPanelProvider.select((s) => s.openGeneration), (
      prev,
      next,
    ) {
      if (next == prev || next == 0 || !mounted) return;
      final panel = ref.read(pluginPanelProvider);
      if (!panel.open) return;
      final wide = MediaQuery.sizeOf(context).width >= kAdaptiveDialogMinWidth;
      showPluginPanel(context, asDialog: wide);
    });
    final connNotifier = ref.read(tsConnectionProvider.notifier);
    final pluginState = ref.watch(pluginManagerProvider);
    final activeProto = conn.activeProtocol.wireValue;
    final toolbarActions = conn.connected
        ? pluginState.toolbarActionsFor(activeProto)
        : const <ResolvedPluginAction>[];

    final currentChannelName =
        conn.channels
            .where((c) => c.id == conn.ownChannelId)
            .firstOrNull
            ?.name ??
        '';

    return Scaffold(
      // bottom: false — the bottom controls bar extends into the gesture-nav
      // inset itself (see _buildControls), the body must not pad it away.
      body: Column(
        children: [
          ConnectionBar(
            serverName: conn.serverName,
            connected: conn.connected,
            onDisconnect: () {
              connNotifier.disconnect();
            },
            onShowGuide: _showGuide,
            onServerMenu: _onServerMenu,
            onPlugins: conn.connected
                ? () => _onToolbarPlugins(toolbarActions, activeProto)
                : null,
          ),
          if (conn.connected && currentChannelName.isNotEmpty)
            _buildEditorialHeader(conn, currentChannelName),
          if (conn.connected && conn.isVoxCore) _buildRtmpBanner(conn),
          Expanded(
            child: conn.connecting
                ? const Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: GraphiteColors.ink,
                    ),
                  )
                : _buildLeftPanel(conn, connNotifier),
          ),
          _buildChatBar(conn),
          _buildControls(conn, connNotifier),
        ],
      ),
    );
  }

  Widget _buildEditorialHeader(TsConnectionState conn, String channelName) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        GraphiteSpacing.margin,
        12,
        GraphiteSpacing.margin,
        10,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '${AppLocalizations.of(context).channels} ',
                    style: GraphiteType.threadTitle(fontSize: 22),
                  ),
                  TextSpan(
                    text: channelName,
                    style: GraphiteType.accentSerif(fontSize: 25),
                  ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '${conn.channels.length} · ${conn.clients.length}',
            style: GraphiteType.monoIndex(),
          ),
        ],
      ),
    );
  }

  /// Joining a locked channel: prompt for the password the first time,
  /// reuse the session-cached one afterwards. A wrong password comes back
  /// as a move_rejected event (handled by the listener in build()).
  /// The incoming-poke popup: shows who poked and their message, with a
  /// poke-back shortcut. Clears [TsConnectionState.pokeInfo] when closed.
  Future<void> _showPokeReceivedDialog(PokeInfo poke) async {
    final al = AppLocalizations.of(context);
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(al.pokeDialogTitle),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: Text(
          poke.message.isEmpty
              ? poke.from
              : al.pokeNotificationBody(poke.from, poke.message),
        ),
        actions: [
          GraphitePillButton.compact(
            label: al.pokeBack,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop('back'),
          ),
          GraphitePillButton.compact(
            label: al.ok,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
    if (!mounted) return;
    final notifier = ref.read(tsConnectionProvider.notifier);
    if (action == 'back') {
      notifier.sendPoke(poke.fromClientId, '');
    }
    notifier.clearPokeInfo();
  }

  /// Joining a locked channel: prompt for the password the first time,
  /// reuse the session-cached one afterwards. A wrong password comes back
  /// as a move_rejected event (handled by the listener in build()).
  Future<void> _onChannelTap(TsChannel channel) async {
    final notifier = ref.read(tsConnectionProvider.notifier);
    final cached = notifier.channelPassword(channel.id);
    if (channel.hasPassword && cached == null) {
      final pw = await showChannelPasswordDialog(
        context,
        channelName: channel.name,
      );
      if (!mounted || pw == null || pw.isEmpty) return; // cancelled
      notifier.selectChannel(channel.id, password: pw);
    } else {
      // Unlocked, or the password is already known for this session.
      notifier.selectChannel(channel.id, password: cached);
    }
  }

  /// Opens the per-channel context menu and dispatches the chosen entry.
  /// The join action reuses [_onChannelTap] so password handling stays in
  /// one place regardless of which gesture summoned the menu.
  Future<void> _onChannelMenu(TsChannel channel) async {
    // Move availability: a neighbor must exist, and re-ordering needs
    // modify rights (no dedicated hint bit — use the modify convention).
    final canMove = channel.permissionHints == 0 || channel.canModify;
    final siblings = _channelSiblings(channel);
    final idx = siblings.indexWhere((c) => c.id == channel.id);
    final conn = ref.read(tsConnectionProvider);
    final activeProto = conn.activeProtocol.wireValue;
    final isVoxCore = conn.isVoxCore;
    final activeStream = isVoxCore
        ? RtmpService.instance.streamForChannel(channel.id)
        : null;
    final pluginActions = ref
        .read(pluginManagerProvider)
        .channelMenuActionsFor(activeProto);
    final result = await showChannelMenu(
      context,
      channel,
      canCreateChannel: _canCreateChannels,
      canMoveUp: canMove && idx > 0,
      canMoveDown: canMove && idx >= 0 && idx < siblings.length - 1,
      activeStream: activeStream,
      canStopStream: _canStopStream(activeStream),
      showRtmpActions: isVoxCore,
      pluginActions: pluginActions,
    );
    if (!mounted || result == null) return;
    if (result.startsWith('plugin:')) {
      final parts = result.split(':');
      if (parts.length >= 3) {
        final pluginId = parts[1];
        final actionId = parts.sublist(2).join(':');
        ref
            .read(pluginManagerProvider.notifier)
            .invokeUiAction(pluginId, actionId, {
              'channel_id': channel.id,
              'channel_name': channel.name,
              'protocol': activeProto,
            });
      }
      return;
    }
    switch (result) {
      case channelMenuJoin:
        await _onChannelTap(channel);
      case channelMenuFileManager:
        final notifier = ref.read(tsConnectionProvider.notifier);
        if (!mounted) return;
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => FileManagerScreen(
              channelId: channel.id,
              channelName: channel.name,
              channelPassword: notifier.channelPassword(channel.id) ?? '',
              connected: ref.read(tsConnectionProvider).connected,
            ),
          ),
        );
      case channelMenuWatchStream:
        if (activeStream != null) {
          await _watchChannelStream(channel, activeStream);
        }
      case channelMenuStartStream:
        await _startChannelStream(channel);
      case channelMenuStopStream:
        await _stopChannelStream(channel.id);
      case channelMenuCreateSub:
        await _createChannel(parentId: channel.id);
      case channelMenuEdit:
        await _editChannel(channel);
      case channelMenuMoveUp:
        await _moveChannel(channel, up: true);
      case channelMenuMoveDown:
        await _moveChannel(channel, up: false);
      case channelMenuDelete:
        await _confirmDeleteChannel(channel);
    }
  }

  /// The channel's siblings in server display order.
  List<TsChannel> _channelSiblings(TsChannel channel) {
    final conn = ref.read(tsConnectionProvider);
    return TsChannel.resolveOrder(
      conn.channels.where((c) => c.parentId == channel.parentId).toList()
        ..sort((a, b) => a.id.compareTo(b.id)),
      linkedList: conn.isTs3,
    );
  }

  /// Moves a channel one slot among its siblings (linked-list predecessor swap
  /// for TS3, numeric `(order, id)` reindexing for VoxCore).
  Future<void> _moveChannel(TsChannel channel, {required bool up}) async {
    final conn = ref.read(tsConnectionProvider);
    final siblings = _channelSiblings(channel);
    final idx = siblings.indexWhere((c) => c.id == channel.id);
    if (idx < 0 || (up ? idx == 0 : idx >= siblings.length - 1)) return;
    final notifier = ref.read(tsConnectionProvider.notifier);
    String? error;
    if (conn.isTs3) {
      if (up) {
        final prev = siblings[idx - 1];
        error =
            await notifier.editChannel(
              channel.id,
              order: idx >= 2 ? siblings[idx - 2].id : 0,
            ) ??
            await notifier.editChannel(prev.id, order: channel.id);
      } else {
        final next = siblings[idx + 1];
        error =
            await notifier.editChannel(channel.id, order: next.id) ??
            await notifier.editChannel(next.id, order: channel.order);
      }
    } else {
      final swapIdx = up ? idx - 1 : idx + 1;
      final reordered = List<TsChannel>.of(siblings);
      final moved = reordered.removeAt(idx);
      reordered.insert(swapIdx, moved);
      for (var i = 0; i < reordered.length; i++) {
        if (reordered[i].order != i) {
          error = await notifier.editChannel(reordered[i].id, order: i);
          if (error != null) break;
        }
      }
    }
    if (!mounted) return;
    _reportOp(error, AppLocalizations.of(context).channelMoved);
  }

  bool _canStopStream(RtmpStreamInfo? stream) {
    if (stream == null) return false;
    final ownClientId = ref.read(tsConnectionProvider).ownClientId;
    if (ownClientId > 0 && stream.publisherId == ownClientId) return true;
    return _ownPrivilegeTier == PrivilegeTier.admin;
  }

  Future<bool> _ensureJoinedForStream(TsChannel channel) async {
    if (ref.read(tsConnectionProvider).ownChannelId == channel.id) {
      return true;
    }
    final al = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(channel.name),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: Text(
          al.rtmpJoinChannelFirst(channel.name),
          style: GraphiteType.body(color: GraphiteColors.secondary),
        ),
        actions: [
          GraphitePillButton.compact(
            label: al.cancel,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          GraphitePillButton.compact(
            label: al.rtmpJoinAndContinue,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return false;
    await _onChannelTap(channel);
    for (var i = 0; i < 20; i++) {
      if (!mounted) return false;
      if (ref.read(tsConnectionProvider).ownChannelId == channel.id) {
        return true;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    return mounted && ref.read(tsConnectionProvider).ownChannelId == channel.id;
  }

  Future<String?> _promptStreamPassword() async {
    final al = AppLocalizations.of(context);
    final ctrl = TextEditingController();
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(al.rtmpPasswordPromptTitle),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: TextField(
          controller: ctrl,
          autofocus: true,
          obscureText: true,
          decoration: InputDecoration(hintText: al.rtmpPasswordPromptHint),
        ),
        actions: [
          GraphitePillButton.compact(
            label: al.cancel,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
          GraphitePillButton.compact(
            label: al.ok,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return res;
  }

  Future<void> _watchChannelStream(
    TsChannel channel,
    RtmpStreamInfo stream,
  ) async {
    if (!await _ensureJoinedForStream(channel) || !mounted) return;
    final al = AppLocalizations.of(context);
    var password = '';
    if (stream.hasPassword) {
      final entered = await _promptStreamPassword();
      if (entered == null || !mounted) return;
      password = entered;
    }

    while (mounted) {
      final res = await RtmpService.instance.requestPlayTicket(
        channelId: channel.id,
        password: password,
      );
      if (!mounted) return;
      if (res.ok && res.data != null) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => RtmpPlayerScreen(
              ticket: res.data!,
              streamInfo: stream,
              channelName: channel.name,
              canStop: _canStopStream(stream),
              password: password,
            ),
          ),
        );
        return;
      }
      if (res.errorCode == RtmpErrorCodes.invalidPassword) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(al.rtmpErrInvalidPassword)));
        final entered = await _promptStreamPassword();
        if (entered == null || !mounted) return;
        password = entered;
        continue;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(rtmpErrorMessage(al, res.errorCode, res.error))),
      );
      return;
    }
  }

  Future<void> _startChannelStream(TsChannel channel) async {
    if (!await _ensureJoinedForStream(channel) || !mounted) return;
    await showRtmpPublishDialog(
      context,
      channelId: channel.id,
      channelName: channel.name,
    );
  }

  Future<void> _stopChannelStream(int channelId) async {
    final res = await RtmpService.instance.stopStream(channelId: channelId);
    if (!mounted || res.ok) return;
    if (res.error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(res.error!)));
    }
  }

  String _formatDurationMs(int ms) {
    final totalSeconds = (ms ~/ 1000).clamp(0, 86400 * 10);
    final h = totalSeconds ~/ 3600;
    final m = (totalSeconds % 3600) ~/ 60;
    final s = totalSeconds % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  Widget _buildRtmpBanner(TsConnectionState conn) {
    return ListenableBuilder(
      listenable: RtmpService.instance,
      builder: (context, _) {
        final al = AppLocalizations.of(context);
        final push = RtmpService.instance.pushStatus;
        final ownCid = conn.ownChannelId;
        final activeInOwn = ownCid != null
            ? RtmpService.instance.streamForChannel(ownCid)
            : null;
        if (!push.active && activeInOwn == null) {
          return const SizedBox.shrink();
        }

        return Padding(
          padding: const EdgeInsets.fromLTRB(
            GraphiteSpacing.margin,
            0,
            GraphiteSpacing.margin,
            10,
          ),
          child: GraphiteModule(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: push.active
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const GraphiteAsterisk(size: 14),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  push.isExternal
                                      ? (push.isLive
                                            ? (push.title.isNotEmpty
                                                  ? push.title
                                                  : al.rtmpLiveBadge)
                                            : al.rtmpExternalPublishing)
                                      : (push.title.isNotEmpty
                                            ? push.title
                                            : al.rtmpStreamingFile(
                                                push.fileName,
                                              )),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: GraphiteType.moduleHead(fontSize: 14),
                                ),
                                if (!push.isExternal && push.elapsedMs > 0)
                                  Text(
                                    push.durationMs > 0
                                        ? '${_formatDurationMs(push.elapsedMs)} / ${_formatDurationMs(push.durationMs)} · ${push.backend}'
                                        : '${_formatDurationMs(push.elapsedMs)} · ${push.backend}',
                                    style: GraphiteType.meta(
                                      fontSize: 12,
                                      tabularDigits: true,
                                    ),
                                  )
                                else if (push.isExternal &&
                                    !push.isLive &&
                                    push.streamKey.isNotEmpty) ...[
                                  Text(
                                    push.streamKey,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: GraphiteType.monoIndex(
                                      color: GraphiteColors.secondary,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                  if (push.expiresAtMs > 0) ...[
                                    const SizedBox(height: 2),
                                    _RtmpExpiryCountdown(
                                      expiresAtMs: push.expiresAtMs,
                                      onRegenerate: () {
                                        final ch = conn.channels
                                            .where(
                                              (c) => c.id == push.channelId,
                                            )
                                            .firstOrNull;
                                        if (ch != null) {
                                          showRtmpPublishDialog(
                                            context,
                                            channelId: ch.id,
                                            channelName: ch.name,
                                          );
                                        }
                                      },
                                    ),
                                  ],
                                ],
                              ],
                            ),
                          ),
                          if (push.isExternal &&
                              !push.isLive &&
                              push.streamKey.isNotEmpty)
                            IconButton(
                              tooltip: al.rtmpStreamKey,
                              icon: const Icon(Icons.copy_rounded, size: 17),
                              color: GraphiteColors.ink,
                              onPressed: () {
                                Clipboard.setData(
                                  ClipboardData(text: push.streamKey),
                                );
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(al.rtmpCopied)),
                                );
                              },
                            ),
                          if (push.mode == 'url')
                            Builder(
                              builder: (ctx) {
                                final ownerId = ref.read(
                                  pluginPanelProvider.select(
                                    (s) => s.lastPanelPluginId,
                                  ),
                                );
                                final plugin = ownerId != null
                                    ? ref
                                          .read(pluginManagerProvider)
                                          .byId(ownerId)
                                    : null;
                                if (plugin == null ||
                                    !plugin.enabled ||
                                    !plugin.loaded ||
                                    plugin.manifest.panelAction == null) {
                                  return const SizedBox.shrink();
                                }
                                return IconButton(
                                  tooltip: plugin.manifest.name,
                                  icon: const Icon(Icons.open_in_new, size: 18),
                                  color: GraphiteColors.teal,
                                  onPressed: () {
                                    ref
                                        .read(pluginManagerProvider.notifier)
                                        .invokeUiAction(
                                          plugin.manifest.id,
                                          plugin.manifest.panelAction!,
                                          {
                                            'protocol':
                                                conn.activeProtocol.wireValue,
                                          },
                                        );
                                  },
                                );
                              },
                            ),
                          GraphitePillButton.compact(
                            label: al.rtmpStopStream,
                            variant: GraphitePillVariant.ghost,
                            onPressed: () => _stopChannelStream(push.channelId),
                          ),
                        ],
                      ),
                      if (!push.isExternal && push.progress != null) ...[
                        const SizedBox(height: 8),
                        GraphiteProgressLine(
                          value: push.progress,
                          accent: true,
                        ),
                      ],
                    ],
                  )
                : Row(
                    children: [
                      GraphiteChip.status(
                        label: al.rtmpLiveBadge,
                        dotTeal: true,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          activeInOwn!.title.isNotEmpty
                              ? activeInOwn.title
                              : al.rtmpChannelLiveBy(
                                  activeInOwn.publisherNickname,
                                ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: GraphiteType.rowLabel(
                            fontSize: 14,
                            color: GraphiteColors.ink,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      GraphitePillButton.compact(
                        label: al.rtmpWatchStream,
                        variant: GraphitePillVariant.primary,
                        onPressed: () {
                          final ch = conn.channels
                              .where((c) => c.id == activeInOwn.channelId)
                              .firstOrNull;
                          if (ch != null) {
                            _watchChannelStream(ch, activeInOwn);
                          }
                        },
                      ),
                      if (_canStopStream(activeInOwn)) ...[
                        const SizedBox(width: 6),
                        IconButton(
                          tooltip: al.rtmpStopStream,
                          icon: const Icon(
                            Icons.stop_circle_outlined,
                            size: 20,
                          ),
                          color: GraphiteColors.ink,
                          onPressed: () =>
                              _stopChannelStream(activeInOwn.channelId),
                        ),
                      ],
                    ],
                  ),
          ),
        );
      },
    );
  }

  /// Tap/long-press/right-click on the server root node: pops the server
  /// menu first — "edit server" opens the settings page (read-only without
  /// the admin heuristics), "create channel" reuses the shared channel form
  /// at top level (parentId 0).
  Future<void> _onServerMenu() async {
    final action = await showServerMenu(
      context,
      canCreateChannel: _canCreateChannels,
    );
    if (!mounted) return;
    switch (action) {
      case serverMenuEditServer:
        await _openServerSettings();
      case serverMenuCreateChannel:
        await _createChannel(parentId: 0);
    }
  }

  /// Opens the server settings page (see [pushServerEditPage]) and submits
  /// the edits as a `serveredit`. The create-channel entry pops a sentinel
  /// and is handled like the menu's own entry.
  Future<void> _openServerSettings() async {
    // Prefill snapshot from the native book cache; falls back to the
    // connection state when the native library is stale (missing symbol).
    TsServerInfo info;
    try {
      info = TsServerInfo.fromJson(TsNative.getServerInfo());
    } catch (_) {
      info = TsServerInfo(name: ref.read(tsConnectionProvider).serverName);
    }
    final result = await pushServerEditPage(
      context,
      info: info,
      // The same admin heuristic gates both the editable form and the
      // create-channel entry (a wrong guess surfaces as a server rejection
      // in the perm_op receipt).
      canEdit: _canCreateChannels,
      canCreateChannel: _canCreateChannels,
    );
    if (!mounted || result == null) return;
    switch (result.action) {
      case ServerEditAction.createChannel:
        await _createChannel(parentId: 0);
      case ServerEditAction.save:
        final error = await ref
            .read(tsConnectionProvider.notifier)
            .editServer(
              name: result.name,
              password: result.password,
              maxClients: result.maxClients,
            );
        if (!mounted) return;
        _reportOp(error, AppLocalizations.of(context).serverSaved);
    }
  }

  /// Opens the shared channel form to create a channel under [parentId]
  /// (0 = top level). On success the tree refreshes itself through the
  /// `channels_updated` event the server's answer triggers.
  Future<void> _createChannel({required int parentId}) async {
    final al = AppLocalizations.of(context);
    final form = await pushChannelEditPage(context);
    if (!mounted || form == null) return;
    final error = await ref
        .read(tsConnectionProvider.notifier)
        .createChannel(
          // Never null in create mode: the save button requires a name.
          parentId,
          form.name!,
          topic: form.topic.isEmpty ? null : form.topic,
          password: form.password.isEmpty ? null : form.password,
          maxClients: form.maxClients,
          isPermanent: form.isPermanent,
          isSemiPermanent: form.isSemiPermanent,
          description: form.description,
          maxFamilyClients: form.maxFamilyClients,
          isDefault: form.isDefault,
          deleteDelay: form.deleteDelay,
        );
    if (!mounted) return;
    _reportOp(error, al.channelCreated);
  }

  /// Opens the shared channel form prefilled with the channel's current
  /// settings and submits the changes as a `channeledit`.
  Future<void> _editChannel(TsChannel channel) async {
    final al = AppLocalizations.of(context);
    final form = await pushChannelEditPage(context, channel: channel);
    if (!mounted || form == null) return;
    // Password tri-state: an empty field clears the password of a locked
    // channel (the real password is never known client-side) and is a no-op
    // for an unlocked one.
    final password = form.password.isEmpty
        ? (channel.hasPassword ? '' : null)
        : form.password;
    final error = await ref
        .read(tsConnectionProvider.notifier)
        .editChannel(
          channel.id,
          name: form.name,
          topic: form.topic,
          password: password,
          maxClients: form.maxClients,
          isPermanent: form.isPermanent,
          isSemiPermanent: form.isSemiPermanent,
          description: form.description,
          maxFamilyClients: form.maxFamilyClients,
          isDefault: form.isDefault,
          deleteDelay: form.deleteDelay,
          neededTalkPower: form.neededTalkPower,
        );
    if (!mounted) return;
    _reportOp(error, al.channelSaved);
  }

  /// Delete confirmation. A channel that still has members is force-deleted
  /// (needs the force-delete permission); its occupants are moved to the
  /// default channel.
  Future<void> _confirmDeleteChannel(TsChannel channel) async {
    final al = AppLocalizations.of(context);
    final occupied = channel.clientCount > 0;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(al.deleteChannelTitle),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              al.deleteChannelBody(channel.name),
              style: GraphiteType.body(color: GraphiteColors.secondary),
            ),
            if (occupied) ...[
              const SizedBox(height: 8),
              Text(
                al.deleteChannelOccupied(channel.clientCount),
                style: GraphiteType.body(color: GraphiteColors.ink),
              ),
            ],
          ],
        ),
        actions: [
          GraphitePillButton.compact(
            label: al.cancel,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          GraphitePillButton.compact(
            label: al.delete,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final error = await ref
        .read(tsConnectionProvider.notifier)
        .deleteChannel(channel.id, force: occupied);
    if (!mounted) return;
    _reportOp(error, al.channelDeleted);
  }

  /// Drop handler for the tree's drag (long-press on touch, mouse
  /// press-drag on desktop): re-parent (or re-order) the dragged channel
  /// via a single `channelmove`.
  Future<void> _onChannelDrop(int draggedId, int parentId, int? afterId) async {
    // Double-check the target is not the channel itself or inside its own
    // subtree (the tree filters these too; this guards against stale data).
    final conn = ref.read(tsConnectionProvider);
    final invalid = <int>{draggedId};
    var grew = true;
    while (grew) {
      grew = false;
      for (final c in conn.channels) {
        if (invalid.contains(c.parentId) && invalid.add(c.id)) {
          grew = true;
        }
      }
    }
    if (invalid.contains(parentId)) return;
    final error = await ref
        .read(tsConnectionProvider.notifier)
        .moveChannel(draggedId, parentId: parentId, afterId: afterId);
    if (!mounted) return;
    _reportOp(error, AppLocalizations.of(context).channelMoved);
  }

  /// Drop handler for a long-press-dragged user. Dropping our own row is a
  /// JOIN: it reuses the tap-to-join flow (password prompt, optimistic
  /// selection, auto-expand) instead of a `clientmove`. Everyone else is
  /// moved via a single `clientmove` whose perm_op receipt reports the
  /// server's answer.
  Future<void> _onClientDrop(int clientId, int channelId) async {
    if (clientId == ref.read(tsConnectionProvider).ownClientId) {
      final channel = ref
          .read(tsConnectionProvider)
          .channels
          .where((c) => c.id == channelId)
          .firstOrNull;
      if (channel != null) {
        await _onChannelTap(channel);
        return;
      }
    }
    final error = await ref
        .read(tsConnectionProvider.notifier)
        .moveClient(clientId, channelId);
    if (!mounted) return;
    _reportOp(error, AppLocalizations.of(context).moveSucceeded);
  }

  /// Receipt SnackBar for the channel-management operations
  /// (mirrors the client sheet's perm-op reporting).
  void _reportOp(String? error, String okLabel) {
    final al = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(error == null ? okLabel : al.permOpFailed(error)),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Widget _buildLeftPanel(
    TsConnectionState conn,
    TsConnectionNotifier notifier,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: GraphiteModule(
        padding: EdgeInsets.zero,
        child: Column(
          children: [
            Container(
              key: _treeKey,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              width: double.infinity,
              child: Row(
                children: [
                  const GraphiteAsterisk(size: 14),
                  const SizedBox(width: 8),
                  Text(
                    AppLocalizations.of(context).channels,
                    style: GraphiteType.moduleHead(),
                  ),
                  const Spacer(),
                  Text(
                    '${conn.clients.length}',
                    style: GraphiteType.monoIndex(),
                  ),
                ],
              ),
            ),
            const GraphiteHairline(),
            Expanded(
              // Material between the module container and the tiles: ListTile
              // paints background and ink on the nearest Material — with only
              // a Container ancestor above, Flutter throws "ListTile
              // background color or ink splashes may be invisible" on every
              // rebuild.
              child: Material(
                key: _treeBodyKey,
                type: MaterialType.transparency,
                child: ListenableBuilder(
                  listenable: RtmpService.instance,
                  builder: (context, _) => ChannelTree(
                    channels: conn.channels,
                    // Every client on the server is nested under its channel, so
                    // members of other channels are directly tappable.
                    clients: conn.clients,
                    selectedChannelId: conn.selectedChannelId,
                    // Our own talk power decides whether a channel's
                    // needed-talk-power bars us from speaking there.
                    ownTalkPower:
                        conn.clients
                            .where((c) => c.id == conn.ownClientId)
                            .firstOrNull
                            ?.talkPower ??
                        0,
                    // Fixed gestures: short tap joins, long press / right-click
                    // opens the menu, drag moves the channel (see onChannelDrop).
                    onChannelTap: _onChannelTap,
                    onChannelMenu: _onChannelMenu,
                    // Open-lock hint for channels whose password is already
                    // cached for this session.
                    sessionPasswordKnown: (channelId) =>
                        ref
                            .read(tsConnectionProvider.notifier)
                            .channelPassword(channelId) !=
                        null,
                    // Server groups for the privileged-identity badges; empty
                    // while the group list is unavailable.
                    serverGroups: _serverGroups,
                    // TS3-style server root node; tapping / long-pressing /
                    // right-clicking it always pops the server menu (edit
                    // server / create channel), no permission gating.
                    serverName: conn.serverName,
                    onServerMenu: _onServerMenu,
                    // Long-press drag: re-parent / re-order the dragged channel.
                    onChannelDrop: _onChannelDrop,
                    // Long-press drag of a user row: move them into the target
                    // channel (dropping our own row joins it instead).
                    ownClientId: conn.ownClientId,
                    onClientDrop: _onClientDrop,
                    useLinkedListOrder: conn.isTs3,
                    rtmpStreams: conn.isVoxCore
                        ? RtmpService.instance.streamsByChannel
                        : const {},
                    onChannelStreamTap: conn.isVoxCore
                        ? _watchChannelStream
                        : null,
                    // Tapping yourself opens the same voice settings as
                    // long-pressing the mic; tapping others opens their
                    // per-client volume + poke sheet.
                    onClientTap: (clientId) {
                      if (clientId == conn.ownClientId) {
                        _showVoiceSettings(notifier);
                      } else {
                        _showClientVolume(clientId);
                      }
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// First-connect-only dialog guiding the user to whitelist the app in
  /// OEM battery/auto-start settings (MIUI/HyperOS/EMUI/ColorOS/OriginOS).
  /// The battery-optimization exemption is requested only AFTER the user
  /// acknowledges the dialog, so they know why the settings page opens.
  Future<void> _maybeShowOemGuide() async {
    // OEM battery/auto-start quirks (MIUI/EMUI/...) are Android-only.
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('oem_guide_shown') ?? false) return;
    await prefs.setBool('oem_guide_shown', true);
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(AppLocalizations.of(ctx).keepAliveTitle),
        content: Text(
          AppLocalizations.of(ctx).keepAliveBody,
          style: GraphiteType.body(color: GraphiteColors.secondary),
        ),
        actions: [
          GraphitePillButton.compact(
            label: AppLocalizations.of(ctx).gotIt,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      // User acknowledged the dialog — now open the battery optimization page.
      ForegroundService.requestBatteryOptimizationExemption();
    }
  }

  /// Our own privilege level: query admin beats the server-group name tier.
  /// Shared by the client sheet's permission gating and the channel
  /// management entries (channel creation has no per-channel hint bit).
  PrivilegeTier get _ownPrivilegeTier {
    final conn = ref.read(tsConnectionProvider);
    final ownClient = conn.clients
        .where((c) => c.id == conn.ownClientId)
        .firstOrNull;
    if (ownClient?.isQueryAdmin ?? false) return PrivilegeTier.admin;
    final ownGroupNames = _serverGroups
        .where((g) => ownClient?.serverGroupIds.contains(g.id) ?? false)
        .map((g) => g.name);
    return privilegeTierOf(ownGroupNames);
  }

  /// Whether the channel-management entries (create channel / sub-channel)
  /// are offered. Channel creation has no per-channel permission hint, so
  /// this reuses the "are we privileged" heuristics of the client sheet
  /// (_ownPrivilegeTier, or a management power in our own clientpermlist).
  /// A wrong guess surfaces as a server rejection in the perm_op receipt.
  bool get _canCreateChannels =>
      _ownPrivilegeTier != PrivilegeTier.none ||
      ref.read(tsConnectionProvider.notifier).canManagePermissions;

  void _showClientVolume(int clientId) {
    final conn = ref.read(tsConnectionProvider);
    final connNotifier = ref.read(tsConnectionProvider.notifier);
    final client = conn.clients.where((c) => c.id == clientId).firstOrNull;
    if (client == null) return;

    // Diagnostics: log what the sheet gates on, so a stale native library
    // (whose channel JSON lacks e.g. is_default) shows up in logcat instead
    // of producing buttons that look like they "should have been hidden".
    final targetChannel = conn.channels
        .where((ch) => ch.id == client.channelId)
        .firstOrNull;
    debugPrint(
      'TS: client sheet for ${client.id} (${client.nickname}): '
      'channel=${client.channelId} isDefault=${targetChannel?.isDefault} '
      'hints=${client.permissionHints}',
    );

    // Our own privilege tier (query admin / server-group name tier) is the
    // last-resort gate for the permission-management entries when neither
    // the target's permission hints nor our clientpermlist are available yet.
    final ownClient = conn.clients
        .where((c) => c.id == conn.ownClientId)
        .firstOrNull;
    final ownPrivilegeTier = _ownPrivilegeTier;

    final activeProto = conn.activeProtocol.wireValue;
    final clientPluginActions = ref
        .read(pluginManagerProvider)
        .clientMenuActionsFor(activeProto);

    final sheet = _ClientVolumeSheet(
      client: client,
      notifier: connNotifier,
      ownClientId: conn.ownClientId,
      // We are a server-query admin: the permission-management entries are
      // offered even before the hint bits arrive.
      ownIsQueryAdmin: ownClient?.isQueryAdmin ?? false,
      // Our own directly-assigned permissions include a management power
      // (active permission detection — clientpermlist).
      ownCanManagePermissions: ref
          .read(tsConnectionProvider.notifier)
          .canManagePermissions,
      ownPrivilegeTier: ownPrivilegeTier,
      channels: conn.channels,
      isTs3: conn.isTs3,
      onOpenChat: () => _openPrivateChat(client.id),
      pluginActions: clientPluginActions,
      onPluginAction: (item) {
        ref
            .read(pluginManagerProvider.notifier)
            .invokeUiAction(item.pluginId, item.action.id, {
              'client_id': client.id,
              'nickname': client.nickname,
              'channel_id': client.channelId,
              'protocol': activeProto,
            });
      },
    );

    // Wide (desktop) windows get a centered dialog instead of a bottom
    // sheet stretched across the whole window; the sheet widget itself is
    // container-agnostic (it scrolls internally).
    if (MediaQuery.sizeOf(context).width >= kAdaptiveDialogMinWidth) {
      showDialog(
        context: context,
        builder: (_) => Dialog(
          backgroundColor: GraphiteColors.module,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(GraphiteRadii.module),
            side: const BorderSide(color: GraphiteColors.hairline),
          ),
          constraints: const BoxConstraints(maxWidth: 480, maxHeight: 640),
          child: sheet,
        ),
      );
      return;
    }

    showModalBottomSheet(
      context: context,
      // The sheet holds up to 8 action buttons — without this the content is
      // capped at ~9/16 of the screen and the bottom buttons overflow (and
      // become unresponsive, since hit testing stops at the clipped bounds).
      isScrollControlled: true,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      // SafeArea keeps the last buttons clear of the gesture-nav inset.
      builder: (ctx) => SafeArea(child: sheet),
    );
  }

  void _openChat() async {
    // Offer the server-chat tab whenever our (low-threshold) permission hint
    // doesn't rule it out — an actual rejection still surfaces as a
    // snackbar from the chat panel.
    final notifier = ref.read(tsConnectionProvider.notifier);
    if (notifier.canServerChat) notifier.openServerChat();
    // Chat-message toasts are suppressed while the panel is up.
    notifier.setChatOpen(true);

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: GraphiteColors.canvas,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(context).size.height * 0.75,
        child: const ChatPanel(),
      ),
    );
    // Every open conversation counts as seen once the sheet closes. The
    // captured notifier is used (not ref) so the chatOpen flag also clears
    // when this screen was popped while the sheet was up.
    notifier.setChatOpen(false);
    if (mounted) {
      notifier.markAllConversationsSeen();
      setState(() {}); // refresh the chat bar badge
    }
  }

  /// Entry point from the client sheet: open the PM tab for [clientId] and
  /// bring the chat panel up on it.
  void _openPrivateChat(int clientId) {
    ref.read(tsConnectionProvider.notifier).openPrivateChat(clientId);
    _openChat();
  }

  /// Prefix for the chat bar preview when the newest message is not a
  /// channel message (null = plain channel chat, shown without a prefix).
  void _onToolbarPlugins(
    List<ResolvedPluginAction> actions,
    String activeProto,
  ) {
    final al = AppLocalizations.of(context);
    showModalBottomSheet<void>(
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
                      const Icon(
                        Icons.extension_outlined,
                        size: 18,
                        color: GraphiteColors.ink,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          al.pluginActionsTitle,
                          style: GraphiteType.moduleHead(),
                        ),
                      ),
                    ],
                  ),
                ),
                const GraphiteHairline(),
                for (final a in actions)
                  ListTile(
                    leading: Icon(
                      resolvePluginIcon(a.action.icon),
                      size: 20,
                      color: GraphiteColors.ink,
                    ),
                    title: Text(
                      a.action.label,
                      style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                    ),
                    subtitle: Text(
                      a.pluginName,
                      style: GraphiteType.meta(fontSize: 12),
                    ),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      ref.read(pluginManagerProvider.notifier).invokeUiAction(
                        a.pluginId,
                        a.action.id,
                        {'protocol': activeProto},
                      );
                    },
                  ),
                ListTile(
                  leading: const Icon(
                    Icons.settings_outlined,
                    size: 20,
                    color: GraphiteColors.secondary,
                  ),
                  title: Text(
                    al.pluginsManage,
                    style: GraphiteType.rowLabel(
                      color: GraphiteColors.secondary,
                    ),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const PluginManagerScreen(),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String? _conversationPrefix(TsConnectionState conn, String conversation) {
    if (conversation == 'server') {
      return AppLocalizations.of(context).chatServer;
    }
    if (conversation.startsWith('pm:')) {
      final id = int.parse(conversation.substring(3));
      return conn.conversationTitles[conversation] ??
          conn.clients.where((c) => c.id == id).firstOrNull?.nickname;
    }
    return null;
  }

  Widget _buildChatBar(TsConnectionState conn) {
    final lastMsg = conn.messages.isNotEmpty ? conn.messages.last : null;
    final unread = ref.read(tsConnectionProvider.notifier).unreadCount();
    final prefix = lastMsg == null
        ? null
        : _conversationPrefix(conn, lastMsg.conversationId);
    final preview = lastMsg == null
        ? null
        : prefix == null
        ? '${lastMsg.fromClient}: ${lastMsg.message}'
        : '$prefix · ${lastMsg.fromClient}: ${lastMsg.message}';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: GraphiteModule(
        onTap: _openChat,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          key: _chatKey,
          children: [
            const Icon(
              Icons.chat_bubble_outline_rounded,
              color: GraphiteColors.secondary,
              size: 16,
            ),
            const SizedBox(width: 8),
            Text(
              AppLocalizations.of(context).chat,
              style: GraphiteType.rowLabel(color: GraphiteColors.ink),
            ),
            // The preview must sit flush against the right edge: an Expanded
            // right-aligned Text does that in both the short (text hugs the
            // right) and the long (ellipsis at the right) case.
            if (preview != null)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: Text(
                    preview,
                    textAlign: TextAlign.right,
                    style: GraphiteType.meta(
                      color: GraphiteColors.secondary,
                      fontSize: 12.5,
                    ),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
                ),
              )
            else
              const Spacer(),
            if (unread > 0) ...[
              const SizedBox(width: 8),
              GraphiteChip.status(label: '$unread', dotTeal: true),
            ],
            const SizedBox(width: 6),
            const Icon(
              Icons.keyboard_arrow_up_rounded,
              color: GraphiteColors.secondary,
              size: 18,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControls(TsConnectionState conn, TsConnectionNotifier notifier) {
    final isSpeaking = conn.pttMode ? conn.pttPressed : conn.voiceActive;
    final al = AppLocalizations.of(context);

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          GraphiteSpacing.margin,
          10,
          GraphiteSpacing.margin,
          12,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final narrowPtt = conn.pttMode && constraints.maxWidth < 360;
            final keySize = narrowPtt ? 40.0 : 44.0;
            final pttWidth = narrowPtt ? 64.0 : 78.0;
            final gap = narrowPtt ? 10.0 : (conn.pttMode ? 14.0 : 20.0);

            final Color micColor;
            if (conn.inputMuted) {
              micColor = GraphiteColors.tertiary;
            } else if (isSpeaking) {
              micColor = GraphiteColors.teal;
            } else {
              micColor = GraphiteColors.ink;
            }

            return GraphiteFloatingDock(
              padding: EdgeInsets.symmetric(
                horizontal: narrowPtt ? 12 : 18,
                vertical: 7,
              ),
              children: [
                // --- Mic icon (tap mute, long-press settings) ---
                GraphiteDockButton(
                  key: _micKey,
                  icon: conn.inputMuted
                      ? Icons.mic_off_rounded
                      : Icons.mic_rounded,
                  color: micColor,
                  showDot: !conn.inputMuted && isSpeaking,
                  dotColor: GraphiteColors.teal,
                  size: keySize,
                  iconSize: 20,
                  onTap: () => notifier.toggleInputMute(),
                  onLongPress: () => _showVoiceSettings(notifier),
                  onSecondaryTapUp: (_) => _showVoiceSettings(notifier),
                ),
                SizedBox(width: gap),
                // --- Recording menu (continuous record + backtrack save) ---
                ListenableBuilder(
                  listenable: RecordingService.instance,
                  builder: (ctx, _) {
                    final active = RecordingService.instance.recording;
                    return GraphiteDockButton(
                      key: _recordKey,
                      icon: Icons.fiber_manual_record_rounded,
                      color: active
                          ? GraphiteColors.ink
                          : GraphiteColors.secondary,
                      showDot: active,
                      dotColor: GraphiteColors.ink,
                      size: keySize,
                      iconSize: 19,
                      tooltip: AppLocalizations.of(ctx).recordingTitle,
                      onTap: _showRecordingSheet,
                    );
                  },
                ),
                SizedBox(width: gap),
                // --- Away toggle ---
                GraphiteDockButton(
                  icon: Icons.access_time_rounded,
                  color: conn.away
                      ? GraphiteColors.ink
                      : GraphiteColors.secondary,
                  showDot: conn.away,
                  dotColor: GraphiteColors.ink,
                  size: keySize,
                  iconSize: 20,
                  tooltip: conn.away ? al.awayDisable : al.awayEnable,
                  onTap: () => notifier.toggleAway(),
                ),
                // --- PTT button (only in PTT mode) ---
                if (conn.pttMode) ...[
                  SizedBox(width: gap),
                  IgnorePointer(
                    ignoring: conn.inputMuted,
                    child: Listener(
                      onPointerDown: (_) => notifier.setPttPressed(true),
                      onPointerUp: (_) => notifier.setPttPressed(false),
                      onPointerCancel: (_) => notifier.setPttPressed(false),
                      child: Container(
                        width: pttWidth,
                        height: 36,
                        decoration: BoxDecoration(
                          color: conn.inputMuted
                              ? Colors.transparent
                              : (conn.pttPressed
                                    ? GraphiteColors.teal
                                    : Colors.transparent),
                          borderRadius: BorderRadius.circular(
                            GraphiteRadii.pill,
                          ),
                          border: Border.all(
                            color: conn.inputMuted
                                ? GraphiteColors.hairline
                                : (conn.pttPressed
                                      ? GraphiteColors.teal
                                      : GraphiteColors.outline),
                            width: 1,
                          ),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          'PTT',
                          style: !conn.inputMuted && conn.pttPressed
                              ? GraphiteType.primaryPill(fontSize: 14)
                              : GraphiteType.ghostPill(
                                  fontSize: 14,
                                  color: conn.inputMuted
                                      ? GraphiteColors.tertiary
                                      : GraphiteColors.ink,
                                ),
                        ),
                      ),
                    ),
                  ),
                ],
                SizedBox(width: gap),
                // --- Speaker icon (toggle output mute) ---
                GraphiteDockButton(
                  key: _speakerKey,
                  icon: conn.outputMuted
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded,
                  color: conn.outputMuted
                      ? GraphiteColors.tertiary
                      : GraphiteColors.ink,
                  showDot: !conn.outputMuted,
                  dotColor: GraphiteColors.ink,
                  size: keySize,
                  iconSize: 20,
                  onTap: () => notifier.toggleOutputMute(),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  void _showVoiceSettings(TsConnectionNotifier notifier) {
    showModalBottomSheet(
      context: context,
      // The panel is taller than the default ~9/16 sheet cap on small
      // screens — with this the content scrolls instead of overflowing.
      isScrollControlled: true,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) {
        // The modal route lives outside this screen's rebuild tree, so the
        // captured conn snapshot would freeze the level bar; watch the
        // provider here to keep the panel live.
        return SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
              child: Consumer(
                builder: (ctx, ref, _) {
                  final live = ref.watch(tsConnectionProvider);
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const GraphiteSheetHandle(),
                      if (live.isTs3) ...[
                        _AvatarSection(conn: live, notifier: notifier),
                        const SizedBox(height: 16),
                        const GraphiteHairline(),
                        const SizedBox(height: 16),
                      ],
                      VoiceSettingsPanel(conn: live, notifier: notifier),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  // ─── Recording ─────────────────────────────────────────────────────

  /// Recording menu: start/stop the continuous multi-track recording, save
  /// a replay of the last backtrack window, or save/discard a just-stopped
  /// recording whose buffer is still pinned on the Rust side.
  void _showRecordingSheet() {
    final al = AppLocalizations.of(context);
    final minutes = ref.read(recordingSettingsProvider).backtrackMinutes;
    final status = RecordingService.instance.status();
    showModalBottomSheet(
      context: context,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const GraphiteSheetHandle(),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                child: Row(
                  children: [
                    Text(al.recordingTitle, style: GraphiteType.moduleHead()),
                    const Spacer(),
                    if (status.recording)
                      GraphiteChip.status(
                        label:
                            '${al.recordingLive} ${_fmtClock(status.recordingSecs)}',
                        dotTeal: true,
                      )
                    else if (status.hold)
                      GraphiteChip.status(
                        label:
                            '${al.recordingStopped} ${_fmtClock(status.recordingSecs)}',
                      ),
                  ],
                ),
              ),
              const GraphiteHairline(),
              if (status.recording)
                ListTile(
                  leading: const Icon(
                    Icons.stop_rounded,
                    color: GraphiteColors.ink,
                  ),
                  title: Text(
                    al.recordingStop,
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    TsNative.stopRecording();
                    _showRecordingSaveDialog(whole: true);
                  },
                )
              else ...[
                // Two start entries: with the backtrack prefix (the file
                // opens with the last N minutes), or from the current moment.
                ListTile(
                  leading: const Icon(
                    Icons.fiber_manual_record_rounded,
                    color: GraphiteColors.ink,
                  ),
                  title: Text(
                    al.recordingStartWithBacktrack(minutes),
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                  enabled: status.availableSecs > 0,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    TsNative.startRecording(includeBacktrack: true);
                  },
                ),
                ListTile(
                  leading: const Icon(
                    Icons.fiber_manual_record_rounded,
                    color: GraphiteColors.ink,
                  ),
                  title: Text(
                    al.recordingStart,
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    TsNative.startRecording(includeBacktrack: false);
                  },
                ),
              ],
              ListTile(
                leading: const Icon(
                  Icons.history_rounded,
                  color: GraphiteColors.secondary,
                ),
                title: Text(
                  al.recordingSaveReplay(minutes),
                  style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                ),
                enabled: status.availableSecs > 0,
                onTap: () {
                  Navigator.of(ctx).pop();
                  _showRecordingSaveDialog(whole: false);
                },
              ),
              if (status.hold) ...[
                ListTile(
                  leading: const Icon(
                    Icons.save_outlined,
                    color: GraphiteColors.ink,
                  ),
                  title: Text(
                    al.recordingSave,
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _showRecordingSaveDialog(whole: true);
                  },
                ),
                ListTile(
                  leading: const Icon(
                    Icons.delete_outline,
                    color: GraphiteColors.secondary,
                  ),
                  title: Text(
                    al.recordingDiscard,
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    TsNative.discardRecording();
                  },
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  /// Mix-vs-separate chooser followed by the actual save + export to
  /// Downloads. Cancelling keeps the pinned buffer (it can still be saved
  /// from the menu or is auto-saved on disconnect).
  Future<void> _showRecordingSaveDialog({required bool whole}) async {
    if (!mounted) return;
    final al = AppLocalizations.of(context);
    final status = RecordingService.instance.status();
    if (whole && status.recordingSecs <= 0) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(al.recordingNothing)));
      return;
    }
    var selection = 0; // 0 = mixed, 1 = separate per-user files
    final names = status.tracks.map((t) => t.name).toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(al.recordingSaveTitle),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: StatefulBuilder(
          builder: (ctx, setDialogState) => RadioGroup<int>(
            groupValue: selection,
            onChanged: (v) => setDialogState(() => selection = v ?? 0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RadioListTile<int>(
                  value: 0,
                  activeColor: GraphiteColors.ink,
                  title: Text(
                    al.recordingSaveMixed,
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                ),
                RadioListTile<int>(
                  value: 1,
                  activeColor: GraphiteColors.ink,
                  title: Text(
                    al.recordingSaveSeparate(names.length),
                    style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                  ),
                  subtitle: names.isEmpty
                      ? null
                      : Text(
                          names.join(', '),
                          style: GraphiteType.meta(
                            color: GraphiteColors.secondary,
                            fontSize: 12,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          GraphitePillButton.compact(
            label: al.cancel,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          GraphitePillButton.compact(
            label: al.save,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final minutes = ref.read(recordingSettingsProvider).backtrackMinutes;
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(al.recordingSaving),
        duration: const Duration(seconds: 60),
      ),
    );
    try {
      final saved = await RecordingService.instance.saveAndExport(
        windowMs: whole ? 0 : minutes * 60 * 1000,
        mixed: selection == 0,
        mixedDisplayName: _recordingBaseName(),
      );
      if (!mounted) return;
      messenger.clearSnackBars();
      messenger.showSnackBar(
        SnackBar(content: Text(al.recordingSavedCount(saved.length))),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.clearSnackBars();
      messenger.showSnackBar(
        SnackBar(content: Text('${al.recordingSaveFailed}: $e')),
      );
    }
  }

  /// Timestamped base name for the mixed export file.
  String _recordingBaseName() {
    final n = DateTime.now();
    String p2(int v) => v.toString().padLeft(2, '0');
    return 'Univox_${n.year}${p2(n.month)}${p2(n.day)}_${p2(n.hour)}${p2(n.minute)}${p2(n.second)}';
  }

  /// mm:ss (or h:mm:ss) for the recording status lines.
  String _fmtClock(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    String p2(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '$h:${p2(m)}:${p2(s)}' : '${p2(m)}:${p2(s)}';
  }
}

// ─── Avatar upload / clear section (TS3) ────────────────────────────

class _AvatarSection extends ConsumerStatefulWidget {
  final TsConnectionState conn;
  final TsConnectionNotifier notifier;

  const _AvatarSection({required this.conn, required this.notifier});

  @override
  ConsumerState<_AvatarSection> createState() => _AvatarSectionState();
}

class _AvatarSectionState extends ConsumerState<_AvatarSection> {
  bool _uploading = false;
  bool _deleting = false;

  Future<void> _pickAndUpload() async {
    final conn = ref.read(tsConnectionProvider);
    final uid = conn.clients
        .where((c) => c.id == conn.ownClientId)
        .firstOrNull
        ?.uid;
    if (uid == null || uid.isEmpty) return;
    PlatformFile? picked;
    try {
      picked = await FilePicker.pickFile(type: FileType.image);
    } catch (_) {
      picked = null;
    }
    if (!mounted || picked == null) return;
    Uint8List? bytes;
    try {
      bytes = await picked.readAsBytes();
    } catch (_) {
      bytes = null;
    }
    if (!mounted || bytes == null || bytes.isEmpty) return;
    final al = AppLocalizations.of(context);
    setState(() => _uploading = true);
    try {
      await AvatarUploadService.upload(bytes, uid);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(al.avatarUploaded)));
    } on AvatarUploadException catch (e) {
      if (!mounted) return;
      final text = switch (e.cause) {
        AvatarUploadFailure.invalidImage => al.avatarInvalidImage,
        AvatarUploadFailure.couldNotStart => al.avatarUploadFailed(
          al.permNotConnected,
        ),
        AvatarUploadFailure.transferFailed => al.avatarUploadFailed(
          e.reason ?? al.permFailedUnknown,
        ),
      };
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(al.avatarUploadFailed(e.toString()))),
      );
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _deleteAvatar() async {
    final conn = ref.read(tsConnectionProvider);
    final uid = conn.clients
        .where((c) => c.id == conn.ownClientId)
        .firstOrNull
        ?.uid;
    if (uid == null || uid.isEmpty) return;
    final al = AppLocalizations.of(context);
    setState(() => _deleting = true);
    try {
      final error = await widget.notifier.deleteAvatar(uid);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            error != null ? al.avatarDeleteFailed(error) : al.avatarDeleted,
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final self = widget.conn.clients
        .where((c) => c.id == widget.conn.ownClientId)
        .firstOrNull;
    return Row(
      children: [
        Consumer(
          builder: (context, ref, _) {
            final avatarPath = ref.watch(avatarCacheProvider)[self?.avatarHash];
            if (avatarPath == null) {
              return const Icon(
                Icons.person,
                color: GraphiteColors.secondary,
                size: 36,
              );
            }
            return ClipOval(
              child: Image.file(
                File(avatarPath),
                width: 36,
                height: 36,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
              ),
            );
          },
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            self?.nickname ?? '',
            style: GraphiteType.rowLabel(color: GraphiteColors.ink),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (_uploading || _deleting)
          const Padding(
            padding: EdgeInsets.only(right: 12),
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: GraphiteColors.ink,
              ),
            ),
          ),
        if (self?.avatarHash != null)
          IconButton(
            tooltip: al.avatarDelete,
            onPressed: (_uploading || _deleting) ? null : _deleteAvatar,
            icon: const Icon(
              Icons.delete_outline,
              size: 20,
              color: GraphiteColors.secondary,
            ),
          ),
        GraphitePillButton.compact(
          onPressed: (_uploading || _deleting) ? null : _pickAndUpload,
          icon: Icons.upload,
          label: al.avatarUpload,
          variant: GraphitePillVariant.ghost,
        ),
      ],
    );
  }
}

// ─── Per-client volume sheet ────────────────────────────────────────

class _ClientVolumeSheet extends StatefulWidget {
  final TsClient client;
  final TsConnectionNotifier notifier;

  /// The own client's id on the server — moderation actions are never
  /// offered for ourselves.
  final int ownClientId;

  /// Whether we are a server-query admin — permission-management entries are
  /// offered even before the client-permission hint bits arrive.
  final bool ownIsQueryAdmin;

  /// Whether our own directly-assigned permissions include a management
  /// power (active permission detection via clientpermlist).
  final bool ownCanManagePermissions;

  /// Our own privilege tier from server-group names — last-resort gate for
  /// the permission-management entries when permission hints and
  /// clientpermlist are both unavailable.
  final PrivilegeTier ownPrivilegeTier;

  /// Snapshot of the channel roster for the move-to-channel picker.
  final List<TsChannel> channels;

  /// True when connected to a TeamSpeak 3 server (gates TS3-only channel-group
  /// and direct-permission dialogs).
  final bool isTs3;

  /// Opens the chat panel on this client's private conversation (the screen
  /// closes this sheet first).
  final VoidCallback onOpenChat;
  final List<ResolvedPluginAction> pluginActions;
  final void Function(ResolvedPluginAction action)? onPluginAction;

  const _ClientVolumeSheet({
    required this.client,
    required this.notifier,
    required this.ownClientId,
    required this.ownIsQueryAdmin,
    required this.ownCanManagePermissions,
    required this.ownPrivilegeTier,
    required this.channels,
    this.isTs3 = false,
    required this.onOpenChat,
    this.pluginActions = const [],
    this.onPluginAction,
  });

  @override
  State<_ClientVolumeSheet> createState() => _ClientVolumeSheetState();
}

class _ClientVolumeSheetState extends State<_ClientVolumeSheet> {
  late double _volume;

  @override
  void initState() {
    super.initState();
    _volume = widget.client.volume;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final al = AppLocalizations.of(context);
    final isSelf = c.id == widget.ownClientId;
    // Scrollable so every action stays reachable even when all moderation +
    // permission-management buttons are shown at once.
    return SingleChildScrollView(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GraphiteSheetHandle(),
            Row(
              children: [
                // The client's avatar when one is set (talking = teal ring);
                // the fallback mic/person icon otherwise.
                Consumer(
                  builder: (context, ref, _) {
                    final avatarPath = ref.watch(
                      avatarCacheProvider,
                    )[c.avatarHash];
                    if (avatarPath == null) {
                      return Icon(
                        c.isTalking ? Icons.mic_rounded : Icons.person_outline,
                        color: c.isTalking
                            ? GraphiteColors.teal
                            : GraphiteColors.secondary,
                        size: 20,
                      );
                    }
                    return Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: c.isTalking
                              ? GraphiteColors.teal
                              : Colors.transparent,
                          width: 2,
                        ),
                      ),
                      child: ClipOval(
                        child: Image.file(
                          File(avatarPath),
                          fit: BoxFit.cover,
                          filterQuality: FilterQuality.low,
                          gaplessPlayback: true,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    c.nickname,
                    style: GraphiteType.moduleHead(),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (c.isTalking)
                  GraphiteChip.status(
                    label: AppLocalizations.of(context).talking,
                    dotTeal: true,
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Text(
                  AppLocalizations.of(context).volume,
                  style: GraphiteType.meta(color: GraphiteColors.secondary),
                ),
                Expanded(
                  child: Slider(
                    value: _volume,
                    min: -20.0,
                    max: 20.0,
                    divisions: 80,
                    onChanged: (v) {
                      setState(() => _volume = v);
                      widget.notifier.setClientVolume(c.id, v);
                    },
                  ),
                ),
                SizedBox(
                  width: 58,
                  child: Text(
                    '${_volume.toStringAsFixed(1)} dB',
                    textAlign: TextAlign.end,
                    style: GraphiteType.monoIndex(
                      color: GraphiteColors.secondary,
                    ),
                  ),
                ),
              ],
            ),
            // ── Position (never for ourselves — we are the origin) ──
            if (!isSelf) ...[
              const SizedBox(height: 8),
              _actionButton(
                context,
                icon: Icons.spatial_audio,
                label: al.positionTitle,
                onPressed: () => openPositionEditor(context, c),
              ),
            ],
            // ── Private chat (a communication entry, not a moderation
            // action; ServerQuery clients cannot take part) ──
            if (!isSelf && _canShowPrivateMessage(c)) ...[
              const SizedBox(height: 8),
              _actionButton(
                context,
                icon: Icons.chat_bubble_outline,
                label: al.sendMessageAction,
                onPressed: () {
                  // Close this sheet first — the chat panel opens as the
                  // next sheet on the same route stack.
                  Navigator.of(context).pop();
                  widget.onOpenChat();
                },
              ),
            ],
            const SizedBox(height: 20),
            // ── Permission-gated actions (never for ourselves) ──
            if (!isSelf && _hasAnyAction(c)) ...[
              const GraphiteHairline(),
              const SizedBox(height: 12),
              if (_canShowPoke(c))
                _actionButton(
                  context,
                  icon: Icons.notification_important,
                  label: al.poke,
                  onPressed: () => _showPokeDialog(context),
                ),
              if (_canShowAction(c, c.canMoveClient))
                _actionButton(
                  context,
                  icon: Icons.drive_file_move_outline,
                  label: al.menuMoveToChannel,
                  onPressed: () => _showMoveToChannelSheet(context),
                ),
              if (_canShowChannelKick(c))
                _actionButton(
                  context,
                  icon: Icons.logout,
                  label: al.menuKickFromChannel,
                  onPressed: () => _showKickDialog(context, fromServer: false),
                ),
              if (_canShowAction(c, c.canKickServer))
                _actionButton(
                  context,
                  icon: Icons.remove_circle_outline,
                  label: al.menuKickFromServer,
                  onPressed: () => _showKickDialog(context, fromServer: true),
                ),
              if (_canShowAction(c, c.canBan))
                _actionButton(
                  context,
                  icon: Icons.gavel,
                  label: al.menuBan,
                  onPressed: () => _showBanDialog(context),
                ),
            ],
            // ── Permission management (never for ourselves) ──
            if (!isSelf && _hasPermActions(c)) ...[
              const GraphiteHairline(),
              const SizedBox(height: 12),
              _actionButton(
                context,
                icon: Icons.groups,
                label: al.menuServerGroups,
                onPressed: () =>
                    _requireDbid(() => _showServerGroupsDialog(context)),
              ),
              if (widget.isTs3) ...[
                _actionButton(
                  context,
                  icon: Icons.badge_outlined,
                  label: al.menuChannelGroups,
                  onPressed: () =>
                      _requireDbid(() => _showChannelGroupsDialog(context)),
                ),
                _actionButton(
                  context,
                  icon: Icons.admin_panel_settings_outlined,
                  label: al.menuGrantRevokePerms,
                  onPressed: () =>
                      _requireDbid(() => _showGrantPermDialog(context)),
                ),
              ],
            ],
            if (widget.pluginActions.isNotEmpty &&
                widget.onPluginAction != null) ...[
              const GraphiteHairline(),
              const SizedBox(height: 12),
              for (final item in widget.pluginActions)
                _actionButton(
                  context,
                  icon: resolvePluginIcon(item.action.icon),
                  label: item.action.label,
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onPluginAction!(item);
                  },
                ),
            ],
          ],
        ),
      ),
    );
  }

  /// Poke is low-risk: when the permission hints have not arrived yet
  /// (`permissionHints == 0`) it is shown by default; once hints are known,
  /// the POKE bit gates it.
  bool _canShowPoke(TsClient c) => c.permissionHints == 0 || c.canPoke;

  /// Private messaging follows the same "unknown → optimistic" policy as
  /// poke, and ServerQuery clients (clientType != 0) never get the entry —
  /// they cannot take part in client chat.
  bool _canShowPrivateMessage(TsClient c) =>
      c.clientType == 0 && (c.permissionHints == 0 || c.canPrivateMessage);

  /// Moderation actions are "unknown → optimistic": while the server has not
  /// pushed the client's permission-hint bits (`permissionHints == 0`) the
  /// action is shown and the server's real answer (which now arrives as a
  /// `perm_op` receipt) decides. Once the hints are known, the bit gates it.
  bool _canShowAction(TsClient c, bool granted) =>
      c.permissionHints == 0 || granted;

  /// A channel kick moves its target to the server's default channel — for a
  /// client already sitting there the server always rejects it, so the action
  /// is hidden entirely instead of failing at runtime.
  bool _canShowChannelKick(TsClient c) =>
      _canShowAction(c, c.canKickChannel) && !_targetInDefaultChannel;

  /// Whether this client's current channel is the default channel (unknown
  /// channel → show the action optimistically; the server's receipt decides).
  bool get _targetInDefaultChannel =>
      (widget.channels
          .where((ch) => ch.id == widget.client.channelId)
          .firstOrNull
          ?.isDefault) ??
      false;

  bool _hasAnyAction(TsClient c) =>
      _canShowPoke(c) ||
      _canShowAction(c, c.canMoveClient) ||
      _canShowChannelKick(c) ||
      _canShowAction(c, c.canKickServer) ||
      _canShowAction(c, c.canBan);

  /// Permission-management entries are offered when the server hints arrived,
  /// we are a query admin, our own directly-assigned permissions include a
  /// management power (active permission detection), or our own server-group
  /// name tier suggests moderation rights (last resort when both the hints
  /// and the clientpermlist answers are unavailable).
  bool _hasPermActions(TsClient c) =>
      c.permissionHints != 0 ||
      widget.ownIsQueryAdmin ||
      widget.ownCanManagePermissions ||
      widget.ownPrivilegeTier != PrivilegeTier.none;

  /// Group/perm commands need the target's database id; block with a hint
  /// while it is unknown.
  void _requireDbid(VoidCallback action) {
    if (widget.client.databaseId == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).dbIdUnavailable),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    action();
  }

  /// Shows the result of a permission operation: orange on success, magenta
  /// with the server's reason on failure.
  void _reportPermOp(
    BuildContext context,
    String? error, {
    required String okLabel,
  }) {
    final al = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(error == null ? okLabel : al.permOpFailed(error)),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Widget _actionButton(
    BuildContext context, {
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: SizedBox(
        width: double.infinity,
        child: GraphitePillButton.compact(
          icon: icon,
          label: label,
          variant: GraphitePillVariant.ghost,
          onPressed: onPressed,
        ),
      ),
    );
  }

  /// Ask for a poke message and send it to this client.
  Future<void> _showPokeDialog(BuildContext context) async {
    final al = AppLocalizations.of(context);
    final msg = await showDialog<String>(
      context: context,
      builder: (ctx) => const _PokeDialog(),
    );
    final text = msg?.trim() ?? '';
    // An empty poke is allowed (TeamSpeak pokes without a message). Only
    // skip when the widget is gone.
    if (!mounted) return;
    widget.notifier.sendPoke(widget.client.id, text);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(al.pokeSent),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// Channel picker for "move to channel": excludes the client's current
  /// channel. Uses the roster snapshot passed into the sheet.
  Future<void> _showMoveToChannelSheet(BuildContext context) async {
    final al = AppLocalizations.of(context);
    final candidates = widget.channels
        .where((ch) => ch.id != widget.client.channelId)
        .toList();
    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(al.noChannels),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    final targetId = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GraphiteSheetHandle(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
              child: Row(
                children: [
                  const Icon(
                    Icons.drive_file_move_outline,
                    size: 18,
                    color: GraphiteColors.ink,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${al.menuMoveToChannel} · ${widget.client.nickname}',
                      style: GraphiteType.moduleHead(),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const GraphiteHairline(),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: candidates.length,
                separatorBuilder: (_, __) => const GraphiteHairline(
                  margin: EdgeInsets.symmetric(horizontal: 20),
                ),
                itemBuilder: (ctx, i) {
                  final ch = candidates[i];
                  return ListTile(
                    dense: true,
                    leading: const Icon(
                      Icons.tag,
                      size: 16,
                      color: GraphiteColors.secondary,
                    ),
                    title: Text(
                      ch.name,
                      style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => Navigator.of(ctx).pop(ch.id),
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || targetId == null) return;
    // The server's real answer arrives through the perm_op receipt — show it
    // (green on accept, red with the server's reason on rejection).
    final error = await widget.notifier.moveClient(widget.client.id, targetId);
    if (!mounted) return;
    _reportPermOp(context, error, okLabel: al.moveSucceeded);
  }

  /// Confirm dialog for kicking a client from the channel or the server.
  /// The reason is optional — an empty reason kicks without a reason
  /// message (the server accepts that); only dismissing cancels.
  Future<void> _showKickDialog(
    BuildContext context, {
    required bool fromServer,
  }) async {
    final al = AppLocalizations.of(context);
    // The dialog pops the trimmed reason itself: null = dismissed,
    // empty = "start" pressed without a reason (a valid no-reason kick).
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) =>
          _KickDialog(nickname: widget.client.nickname, fromServer: fromServer),
    );
    // The dialog outcomes are otherwise invisible in logs (a dismissal
    // returns without any receipt), which makes "kick did nothing"
    // undiagnosable from logcat alone.
    debugPrint(
      'TS: kick dialog for client ${widget.client.id} returned: '
      '${reason == null
          ? 'dismissed'
          : reason.isEmpty
          ? 'confirmed (no reason)'
          : 'confirmed'}',
    );
    if (!mounted || reason == null) return;
    final error = await widget.notifier.kickClient(
      widget.client.id,
      fromServer: fromServer,
      reason: reason,
    );
    if (!mounted) return;
    // Green on the server's accept, red with its reason on rejection.
    _reportPermOp(context, error, okLabel: al.kickSent);
  }

  /// Ban dialog: duration presets + optional reason. `timeSeconds == 0`
  /// means a permanent ban; an empty reason cancels the ban.
  Future<void> _showBanDialog(BuildContext context) async {
    final al = AppLocalizations.of(context);
    // The dialog pops a (seconds, reason) record: null = dismissed.

    final result = await showDialog<(int, String)>(
      context: context,
      builder: (ctx) => _BanDialog(nickname: widget.client.nickname),
    );
    if (!mounted || result == null) return;
    final (seconds, reason) = result;
    // Empty reason cancels the ban (permanent bans especially need a reason).
    if (reason.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(al.banCanceled),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    final error = await widget.notifier.banClient(
      widget.client.id,
      timeSeconds: seconds,
      reason: reason,
    );
    if (!mounted) return;
    // Green on the server's accept, red with its reason on rejection.
    _reportPermOp(context, error, okLabel: al.banSent);
  }

  // ─── Permission management dialogs ────────────────────────────────

  /// Loads the server groups from Rust (asking the server again on the
  /// retry path via its onRetry hook).
  Future<List<TsServerGroup>> _loadServerGroups() async {
    final raw = TsNative.getServerGroups();
    return raw.map(TsServerGroup.fromJson).toList();
  }

  Future<List<TsChannelGroup>> _loadChannelGroups() async {
    final raw = TsNative.getChannelGroups();
    return raw.map(TsChannelGroup.fromJson).toList();
  }

  /// "Grant permissions (server groups)": checkbox list — checked = the
  /// client is a member. Toggling sends add/remove immediately and awaits
  /// the server's answer before re-reading the roster hint.
  Future<void> _showServerGroupsDialog(BuildContext context) async {
    final al = AppLocalizations.of(context);
    final dbid = widget.client.databaseId;

    List<TsServerGroup> groups;
    try {
      groups = await _loadServerGroups();
    } catch (_) {
      groups = const [];
    }
    if (!mounted) return;

    // Membership snapshot — starts from the roster, updated after each op.
    final memberIds = Set<int>.of(widget.client.serverGroupIds);
    // Group ids with an in-flight operation — hoisted so rebuilds keep the
    // double-tap guard alive.
    final busy = <int>{};

    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const GraphiteSheetHandle(),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.groups,
                        size: 18,
                        color: GraphiteColors.ink,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${al.menuServerGroups} · ${widget.client.nickname}',
                          style: GraphiteType.moduleHead(),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
                const GraphiteHairline(),
                if (groups.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      children: [
                        Text(
                          al.groupsNotLoaded,
                          style: GraphiteType.body(
                            color: GraphiteColors.secondary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        GraphitePillButton.compact(
                          label: al.retry,
                          icon: Icons.refresh,
                          variant: GraphitePillVariant.primary,
                          onPressed: () {
                            TsNative.refreshGroups();
                            Navigator.of(ctx).pop();
                            // Re-open after a short delay so the answer has a
                            // chance to arrive.
                            Future.delayed(
                              const Duration(milliseconds: 800),
                              () => _showServerGroupsDialog(context),
                            );
                          },
                        ),
                      ],
                    ),
                  )
                else
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: groups.length,
                      itemBuilder: (lctx, i) {
                        final g = groups[i];
                        final isMember = memberIds.contains(g.id);
                        final isBusy = busy.contains(g.id);
                        return CheckboxListTile(
                          dense: true,
                          value: isMember,
                          onChanged: isBusy
                              ? null
                              : (checked) async {
                                  busy.add(g.id);
                                  setSheetState(() {});
                                  final error = (checked ?? false)
                                      ? await widget.notifier.addToServerGroup(
                                          dbid,
                                          g.id,
                                        )
                                      : await widget.notifier
                                            .removeFromServerGroup(dbid, g.id);
                                  busy.remove(g.id);
                                  if (!mounted) return;
                                  if (error == null) {
                                    if (checked ?? false) {
                                      memberIds.add(g.id);
                                    } else {
                                      memberIds.remove(g.id);
                                    }
                                    setSheetState(() {});
                                    _reportPermOp(
                                      context,
                                      null,
                                      okLabel: al.permOpSucceeded,
                                    );
                                  } else {
                                    setSheetState(() {});
                                    _reportPermOp(
                                      context,
                                      error,
                                      okLabel: al.permOpSucceeded,
                                    );
                                  }
                                },
                          title: Text(
                            g.name,
                            style: GraphiteType.rowLabel(
                              color: GraphiteColors.ink,
                            ),
                          ),
                          secondary: isBusy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: GraphiteColors.ink,
                                  ),
                                )
                              : null,
                        );
                      },
                    ),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _showChannelGroupsDialog(BuildContext context) async {
    final al = AppLocalizations.of(context);
    final dbid = widget.client.databaseId;
    final cid = widget.client.channelId;

    List<TsChannelGroup> groups;
    try {
      groups = await _loadChannelGroups();
    } catch (_) {
      groups = const [];
    }
    if (!mounted) return;

    var current = widget.client.channelGroupId;

    await showModalBottomSheet<Object?>(
      context: context,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          Future<void> apply(int? cgid) async {
            final error = cgid == null
                ? await widget.notifier.clearChannelGroup(dbid, cid)
                : await widget.notifier.setChannelGroup(dbid, cgid, cid);
            if (!mounted) return;
            if (error == null) {
              current = cgid ?? 0;
              setSheetState(() {});
            }
            _reportPermOp(context, error, okLabel: al.permOpSucceeded);
          }

          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const GraphiteSheetHandle(),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.badge_outlined,
                        size: 18,
                        color: GraphiteColors.ink,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${al.menuChannelGroups} · ${widget.client.nickname}',
                          style: GraphiteType.moduleHead(),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
                const GraphiteHairline(),
                if (groups.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      children: [
                        Text(
                          al.groupsNotLoaded,
                          style: GraphiteType.body(
                            color: GraphiteColors.secondary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        GraphitePillButton.compact(
                          label: al.retry,
                          icon: Icons.refresh,
                          variant: GraphitePillVariant.primary,
                          onPressed: () {
                            TsNative.refreshGroups();
                            Navigator.of(ctx).pop();
                            Future.delayed(
                              const Duration(milliseconds: 800),
                              () => _showChannelGroupsDialog(context),
                            );
                          },
                        ),
                      ],
                    ),
                  )
                else
                  Flexible(
                    child: RadioGroup<int>(
                      groupValue: current,
                      onChanged: (v) => apply(v),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: groups.length + 1,
                        itemBuilder: (lctx, i) {
                          if (i == 0) {
                            return RadioListTile<int>(
                              dense: true,
                              value: 0,
                              title: Text(
                                al.channelGroupNone,
                                style: GraphiteType.body(
                                  color: GraphiteColors.secondary,
                                ),
                              ),
                            );
                          }
                          final g = groups[i - 1];
                          return RadioListTile<int>(
                            dense: true,
                            value: g.id,
                            title: Text(
                              g.name,
                              style: GraphiteType.rowLabel(
                                color: GraphiteColors.ink,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _showGrantPermDialog(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) =>
          _GrantPermDialog(client: widget.client, notifier: widget.notifier),
    );
  }
}

/// One permission preset row in the grant/revoke dialog.
class _PermPreset {
  final String label;
  final String permsid;
  int grantValue;
  final List<int> valueChoices;
  final String currentHint;

  _PermPreset({
    required this.label,
    required this.permsid,
    required this.grantValue,
    required this.valueChoices,
    required this.currentHint,
  });
}

class _GrantPermDialog extends StatefulWidget {
  final TsClient client;
  final TsConnectionNotifier notifier;

  const _GrantPermDialog({required this.client, required this.notifier});

  @override
  State<_GrantPermDialog> createState() => _GrantPermDialogState();
}

class _GrantPermDialogState extends State<_GrantPermDialog> {
  late final TextEditingController _channelPermsid;
  late final TextEditingController _channelValue;
  late final TextEditingController _serverPermsid;
  late final TextEditingController _serverValue;
  final Map<String, int> _grantValues = {};

  @override
  void initState() {
    super.initState();
    _channelPermsid = TextEditingController();
    _channelValue = TextEditingController(text: '1');
    _serverPermsid = TextEditingController();
    _serverValue = TextEditingController(text: '1');
  }

  @override
  void dispose() {
    _channelPermsid.dispose();
    _channelValue.dispose();
    _serverPermsid.dispose();
    _serverValue.dispose();
    super.dispose();
  }

  void _report(String? error) {
    final al = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          error == null ? al.permOpSucceeded : al.permOpFailed(error),
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Widget _presetRow(
    _PermPreset p,
    Future<void> Function(int value) onGrant,
    Future<void> Function() onRevoke,
  ) {
    final al = AppLocalizations.of(context);
    return ListTile(
      dense: true,
      title: Text(
        p.label,
        style: GraphiteType.rowLabel(color: GraphiteColors.ink, fontSize: 14),
      ),
      subtitle: Text(
        '${p.permsid} · ${al.permCurrent(p.currentHint)}',
        style: GraphiteType.monoIndex(
          color: GraphiteColors.secondary,
          fontSize: 11.5,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButton<int>(
            dropdownColor: GraphiteColors.module,
            value: _grantValues[p.permsid] ?? p.grantValue,
            items: p.valueChoices
                .map(
                  (v) => DropdownMenuItem(
                    value: v,
                    child: Text(
                      '$v',
                      style: GraphiteType.monoIndex(color: GraphiteColors.ink),
                    ),
                  ),
                )
                .toList(),
            onChanged: (v) {
              if (v != null) {
                setState(() => _grantValues[p.permsid] = v);
              }
            },
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: al.grantPermission,
            icon: const Icon(Icons.add_circle_outline, size: 20),
            color: GraphiteColors.teal,
            onPressed: () => onGrant(_grantValues[p.permsid] ?? p.grantValue),
          ),
          IconButton(
            tooltip: al.revokePermission,
            icon: const Icon(Icons.remove_circle_outline, size: 20),
            color: GraphiteColors.secondary,
            onPressed: onRevoke,
          ),
        ],
      ),
    );
  }

  Widget _customRow({
    required TextEditingController permsidController,
    required TextEditingController valueController,
    required Future<void> Function(String permsid, int value) onGrant,
    required Future<void> Function(String permsid) onRevoke,
  }) {
    final al = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            al.permCustomSection,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: permsidController,
                  style: GraphiteType.body(color: GraphiteColors.ink),
                  decoration: InputDecoration(
                    hintText: al.permCustomPermsid,
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 64,
                child: TextField(
                  controller: valueController,
                  keyboardType: TextInputType.number,
                  style: GraphiteType.monoIndex(color: GraphiteColors.ink),
                  decoration: InputDecoration(
                    hintText: al.permCustomValue,
                    isDense: true,
                  ),
                ),
              ),
              IconButton(
                tooltip: al.grantPermission,
                icon: const Icon(Icons.add_circle_outline, size: 20),
                color: GraphiteColors.teal,
                onPressed: () {
                  final permsid = permsidController.text.trim();
                  final value = int.tryParse(valueController.text.trim()) ?? 0;
                  if (permsid.isNotEmpty) onGrant(permsid, value);
                },
              ),
              IconButton(
                tooltip: al.revokePermission,
                icon: const Icon(Icons.remove_circle_outline, size: 20),
                color: GraphiteColors.secondary,
                onPressed: () {
                  final permsid = permsidController.text.trim();
                  if (permsid.isNotEmpty) onRevoke(permsid);
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final c = widget.client;
    final dbid = c.databaseId;
    final cid = c.channelId;
    final presets = <_PermPreset>[
      _PermPreset(
        label: al.permPresetTalkPower,
        permsid: 'i_client_talk_power',
        grantValue: c.talkPower > 0 ? c.talkPower : 50,
        valueChoices: const [0, 25, 50, 75, 100],
        currentHint: '${c.talkPower}',
      ),
      _PermPreset(
        label: al.permPresetPrioritySpeaker,
        permsid: 'i_client_priority_speaker',
        grantValue: c.isPrioritySpeaker ? 1 : 0,
        valueChoices: const [0, 1],
        currentHint: c.isPrioritySpeaker ? '1' : '0',
      ),
      _PermPreset(
        label: al.permPresetChannelCommander,
        permsid: 'i_client_is_channel_commander',
        grantValue: c.isChannelCommander ? 1 : 0,
        valueChoices: const [0, 1],
        currentHint: c.isChannelCommander ? '1' : '0',
      ),
    ];

    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.only(
          bottom: 12 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const GraphiteSheetHandle(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
              child: Text(
                '${al.menuGrantRevokePerms} · ${widget.client.nickname}',
                style: GraphiteType.moduleHead(),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const GraphiteHairline(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(
                al.permChannelSection,
                style: GraphiteType.meta(color: GraphiteColors.teal),
              ),
            ),
            for (final p in presets)
              _presetRow(
                p,
                (value) async {
                  final e = await widget.notifier.grantChannelPerm(
                    dbid,
                    cid,
                    p.permsid,
                    value,
                  );
                  _report(e);
                },
                () async {
                  final e = await widget.notifier.revokeChannelPerm(
                    dbid,
                    cid,
                    p.permsid,
                  );
                  _report(e);
                },
              ),
            _customRow(
              permsidController: _channelPermsid,
              valueController: _channelValue,
              onGrant: (permsid, value) async {
                final e = await widget.notifier.grantChannelPerm(
                  dbid,
                  cid,
                  permsid,
                  value,
                );
                _report(e);
              },
              onRevoke: (permsid) async {
                final e = await widget.notifier.revokeChannelPerm(
                  dbid,
                  cid,
                  permsid,
                );
                _report(e);
              },
            ),
            const GraphiteHairline(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(
                al.permServerSection,
                style: GraphiteType.meta(color: GraphiteColors.teal),
              ),
            ),
            for (final p in presets)
              _presetRow(
                p,
                (value) async {
                  final e = await widget.notifier.grantServerPerm(
                    dbid,
                    p.permsid,
                    value,
                  );
                  _report(e);
                },
                () async {
                  final e = await widget.notifier.revokeServerPerm(
                    dbid,
                    p.permsid,
                  );
                  _report(e);
                },
              ),
            _customRow(
              permsidController: _serverPermsid,
              valueController: _serverValue,
              onGrant: (permsid, value) async {
                final e = await widget.notifier.grantServerPerm(
                  dbid,
                  permsid,
                  value,
                );
                _report(e);
              },
              onRevoke: (permsid) async {
                final e = await widget.notifier.revokeServerPerm(dbid, permsid);
                _report(e);
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Poke-message prompt. Owns its [TextEditingController] so it outlives the
/// dialog's exit transition ([State.dispose] runs only after the route's widget
/// tree has stopped rebuilding), preventing "used after being disposed"
/// crashes during the animated close frames.
class _PokeDialog extends StatefulWidget {
  const _PokeDialog();

  @override
  State<_PokeDialog> createState() => _PokeDialogState();
}

class _PokeDialogState extends State<_PokeDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(al.poke),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: TextField(
        controller: _controller,
        autofocus: true,
        style: GraphiteType.body(color: GraphiteColors.ink),
        decoration: InputDecoration(hintText: al.pokeHint),
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.cancel,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.send,
          variant: GraphitePillVariant.primary,
          onPressed: () => Navigator.of(context).pop(_controller.text),
        ),
      ],
    );
  }
}

/// Kick-reason prompt. Pops the trimmed reason (or null when dismissed).
class _KickDialog extends StatefulWidget {
  /// The client's nickname for the dialog title.
  final String nickname;
  final bool fromServer;

  const _KickDialog({required this.nickname, required this.fromServer});

  @override
  State<_KickDialog> createState() => _KickDialogState();
}

class _KickDialogState extends State<_KickDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final title = widget.fromServer
        ? al.menuKickFromServer
        : al.menuKickFromChannel;

    return AlertDialog(
      title: Text('$title · ${widget.nickname}'),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: TextField(
        controller: _controller,
        autofocus: true,
        style: GraphiteType.body(color: GraphiteColors.ink),
        decoration: InputDecoration(hintText: al.kickReasonHint),
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.cancel,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.startKick,
          variant: GraphitePillVariant.primary,
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        ),
      ],
    );
  }
}

/// Ban dialog: duration presets + optional reason. Pops a (seconds,
/// reason) record, or null when dismissed.
class _BanDialog extends StatefulWidget {
  final String nickname;

  const _BanDialog({required this.nickname});

  @override
  State<_BanDialog> createState() => _BanDialogState();
}

class _BanDialogState extends State<_BanDialog> {
  late final TextEditingController _controller;
  int _seconds = 0; // default: permanent

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    return AlertDialog(
      title: Text('${al.menuBan} · ${widget.nickname}'),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<int>(
            initialValue: _seconds,
            dropdownColor: GraphiteColors.module,
            style: GraphiteType.body(color: GraphiteColors.ink),
            decoration: InputDecoration(labelText: al.banDurationLabel),
            items: [
              DropdownMenuItem(value: 0, child: Text(al.banDurationPermanent)),
              DropdownMenuItem(value: 3600, child: Text(al.banDuration1h)),
              DropdownMenuItem(value: 86400, child: Text(al.banDuration1d)),
              DropdownMenuItem(value: 604800, child: Text(al.banDuration1w)),
            ],
            onChanged: (v) => setState(() => _seconds = v ?? 0),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            style: GraphiteType.body(color: GraphiteColors.ink),
            decoration: InputDecoration(hintText: al.banReasonHint),
          ),
        ],
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.cancel,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.startBan,
          variant: GraphitePillVariant.primary,
          onPressed: () =>
              Navigator.of(context).pop((_seconds, _controller.text.trim())),
        ),
      ],
    );
  }
}

class _RtmpExpiryCountdown extends StatefulWidget {
  final int expiresAtMs;
  final VoidCallback onRegenerate;

  const _RtmpExpiryCountdown({
    required this.expiresAtMs,
    required this.onRegenerate,
  });

  @override
  State<_RtmpExpiryCountdown> createState() => _RtmpExpiryCountdownState();
}

class _RtmpExpiryCountdownState extends State<_RtmpExpiryCountdown> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(_RtmpExpiryCountdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.expiresAtMs != widget.expiresAtMs) {
      _syncTimer();
    }
  }

  void _syncTimer() {
    _timer?.cancel();
    if (widget.expiresAtMs <= 0) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_remaining == Duration.zero) {
        t.cancel();
      }
      setState(() {});
    });
  }

  Duration get _remaining {
    final diff = DateTime.fromMillisecondsSinceEpoch(
      widget.expiresAtMs,
    ).difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final rem = _remaining;
    final expired = rem == Duration.zero;
    return Row(
      children: [
        Flexible(
          child: Text(
            expired
                ? al.rtmpKeyExpired
                : al.rtmpExpiresIn(formatRtmpElapsed(rem)),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: GraphiteType.monoIndex(
              fontSize: 11.5,
              color: expired ? GraphiteColors.ink : GraphiteColors.secondary,
            ),
          ),
        ),
        if (expired) ...[
          const SizedBox(width: 6),
          InkWell(
            onTap: widget.onRegenerate,
            child: Text(
              al.rtmpRegenerateKey,
              style: GraphiteType.meta(
                fontSize: 11.5,
                color: GraphiteColors.ink,
              ).copyWith(decoration: TextDecoration.underline),
            ),
          ),
        ],
      ],
    );
  }
}
