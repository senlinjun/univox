import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/channel.dart';
import '../models/client.dart';
import '../models/group.dart';
import '../models/rtmp_stream.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';
import 'client_row.dart';

/// Where a drag hover currently points: "into" the row (become its child,
/// appended last) or "before/after" it (re-order among its siblings).
enum _DropZone { into, before, after }

/// What is being dragged: a channel (re-parent / re-order via
/// `channelmove`) or a client (move into a channel via `clientmove`).
/// Touch drags with long-press + move; desktop mouse with press + move.
enum _DragKind { channel, client }

class ChannelTree extends StatefulWidget {
  final List<TsChannel> channels;

  /// Every client on the server; those whose [TsClient.channelId] matches a
  /// channel are rendered nested under that channel's row (TS3 style).
  final List<TsClient> clients;
  final int? selectedChannelId;
  // Receives the whole channel (not just the id) so the caller can decide
  // e.g. to prompt for a password before joining.
  final ValueChanged<TsChannel> onChannelTap;

  /// Invoked on a long press — the caller decides what that means (usually:
  /// open the per-channel menu). Swap semantics with [onChannelTap] come
  /// from the settings' gesture option, not from this widget.
  final ValueChanged<TsChannel>? onChannelMenu;

  /// Whether a password was already entered for this channel during the
  /// session (rendered as an open lock). Null = never ask/known state,
  /// e.g. while disconnected.
  final bool Function(int channelId)? sessionPasswordKnown;

  /// Our own talk power, used to decide whether a channel's
  /// needed-talk-power bars us from speaking there.
  final int ownTalkPower;

  /// Invoked when a client row is tapped — the caller dispatches self
  /// (voice settings) vs. others (per-client action sheet).
  final ValueChanged<int>? onClientTap;

  /// Server groups for the privileged-identity badges on client rows.
  final List<TsServerGroup> serverGroups;

  /// The connected server's name — rendered as the TS3-style root node above
  /// the channel list (kept visible even while the roster is still empty).
  final String serverName;

  /// Invoked on tap / long-press / right-click of the server root node —
  /// opens the server menu (edit server / create channel; there is nothing
  /// to "join" on the server itself). Null disables all gestures on the node.
  final VoidCallback? onServerMenu;

  /// Invoked when a dragged channel is released on a valid drop target:
  /// [parentId] 0 = server root; [afterId] = the sibling the channel
  /// is placed after (0 = first, null = appended at the end). Null disables
  /// dragging entirely.
  final void Function(int draggedId, int parentId, int? afterId)? onChannelDrop;

  /// Our own client id. Our own row is always draggable — dropping it means
  /// joining the target channel, which the caller routes through the
  /// tap-to-join flow (no move permission involved). Null = self unknown.
  final int? ownClientId;

  /// Invoked when a dragged client is released on a channel row: moves
  /// that user into the channel (`clientmove`). Null disables client
  /// dragging entirely.
  final void Function(int clientId, int channelId)? onClientDrop;

  /// Active RTMP live streams keyed by channel ID.
  final Map<int, RtmpStreamInfo> rtmpStreams;

  /// Invoked when the user taps a channel's LIVE pill.
  final void Function(TsChannel channel, RtmpStreamInfo stream)?
  onChannelStreamTap;

  /// True for TeamSpeak 3 (predecessor-id linked list `order`), false for
  /// VoxCore (numeric `(order, id)` sorting).
  final bool useLinkedListOrder;

  const ChannelTree({
    super.key,
    required this.channels,
    this.clients = const [],
    this.selectedChannelId,
    required this.onChannelTap,
    this.onChannelMenu,
    this.sessionPasswordKnown,
    this.ownTalkPower = 0,
    this.onClientTap,
    this.serverGroups = const [],
    this.serverName = '',
    this.onServerMenu,
    this.onChannelDrop,
    this.ownClientId,
    this.onClientDrop,
    this.rtmpStreams = const {},
    this.onChannelStreamTap,
    this.useLinkedListOrder = true,
  });

  @override
  State<ChannelTree> createState() => _ChannelTreeState();
}

class _ChannelTreeState extends State<ChannelTree> {
  /// Manual expansion of channels WITHOUT clients (they default to
  /// collapsed).
  final Set<int> _expanded = {};

  /// Manual collapse of channels WITH clients (they default to expanded, so
  /// members of other channels are reachable without extra taps).
  final Set<int> _collapsed = {};

  // ─── Drag (channelmove / clientmove) ────────────────────────────────

  /// Sentinel row id for the server root tile (a drop target for top level).
  static const _serverRowId = -1;

  /// Logical pixels a long press must travel before it becomes a drag —
  /// below that, releasing the long press opens the channel menu.
  static const _dragStartThreshold = 16.0;

  /// What is dragged and the dragged row's id (a channel id or a client id —
  /// only ever looked up against the list matching [_dragKind]).
  int? _draggingId;
  _DragKind? _dragKind;
  int? _hoverRowId;
  _DropZone? _hoverZone;

  /// Tree-local y of the insertion line while hovering a before/after zone.
  double? _hoverBoundaryY;

  /// Pointer position in tree-local coordinates for the floating name pill.
  final ValueNotifier<Offset> _dragPos = ValueNotifier(Offset.zero);
  Offset _dragGlobalStart = Offset.zero;

  /// Row hit-test keys, one per channel id plus the server root tile.
  final Map<int, GlobalKey> _rowKeys = {};
  final GlobalKey _serverRowKey = GlobalKey();

  List<TsChannel> get _roots => TsChannel.resolveOrder(
    widget.channels.where((c) => c.parentId == 0).toList()
      ..sort((a, b) => a.id.compareTo(b.id)),
    linkedList: widget.useLinkedListOrder,
  );

  /// Clients grouped by their channel id, in roster order.
  Map<int, List<TsClient>> get _clientsByChannel {
    final map = <int, List<TsClient>>{};
    for (final c in widget.clients) {
      map.putIfAbsent(c.channelId, () => []).add(c);
    }
    return map;
  }

  int? _ownChannelId(
    List<TsClient> clients,
    int? ownClientId,
    int? selectedChannelId,
  ) {
    if (ownClientId != null && ownClientId != 0) {
      final own = clients.where((c) => c.id == ownClientId).firstOrNull;
      if (own != null && own.channelId != 0) return own.channelId;
    }
    if (selectedChannelId != null && selectedChannelId != 0) {
      return selectedChannelId;
    }
    return null;
  }

  Set<int> _ancestorIds(int channelId) {
    final byId = {for (final c in widget.channels) c.id: c};
    final result = <int>{};
    var current = byId[channelId]?.parentId ?? 0;
    while (current != 0 && result.add(current)) {
      current = byId[current]?.parentId ?? 0;
    }
    return result;
  }

  Set<int> _channelsWithActivity(Map<int, List<TsClient>> byChannel) {
    final active = <int>{};
    for (final entry in byChannel.entries) {
      if (entry.value.isNotEmpty && entry.key != 0) {
        active.add(entry.key);
      }
    }
    final selected = widget.selectedChannelId;
    if (selected != null && selected != 0) {
      active.add(selected);
    }
    final result = <int>{...active};
    for (final cid in active) {
      result.addAll(_ancestorIds(cid));
    }
    return result;
  }

  @override
  void didUpdateWidget(covariant ChannelTree oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldOwnChannel = _ownChannelId(
      oldWidget.clients,
      oldWidget.ownClientId,
      oldWidget.selectedChannelId,
    );
    final newOwnChannel = _ownChannelId(
      widget.clients,
      widget.ownClientId,
      widget.selectedChannelId,
    );
    final selectedChanged =
        widget.selectedChannelId != oldWidget.selectedChannelId &&
        widget.selectedChannelId != null &&
        widget.selectedChannelId != 0;
    final targets = <int>{
      if (newOwnChannel != null && newOwnChannel != oldOwnChannel)
        newOwnChannel,
      if (selectedChanged) widget.selectedChannelId!,
    };
    for (final cid in targets) {
      final ancestors = _ancestorIds(cid);
      _collapsed.remove(cid);
      _collapsed.removeAll(ancestors);
      _expanded.addAll(ancestors);
    }
  }

  // ─── Drag gesture handling ──────────────────────────────────────────

  bool get _dragActive => _dragKind != null;

  Offset _toLocal(Offset global) {
    final box = context.findRenderObject();
    return box is RenderBox ? box.globalToLocal(global) : global;
  }

  /// The global Rect of a registered row (channel id or [_serverRowId]).
  Rect? _rowRect(int rowId) {
    final key = rowId == _serverRowId ? _serverRowKey : _rowKeys[rowId];
    final ctx = key?.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject();
    if (box is RenderBox && box.attached && box.hasSize) {
      return box.localToGlobal(Offset.zero) & box.size;
    }
    return null;
  }

  /// The row under the global pointer, classified by vertical position:
  /// top band = insert before, middle = move into, bottom band = insert
  /// after. Null when the pointer is over no row.
  (int, _DropZone)? _hitTestRow(Offset global) {
    for (final rowId in [..._rowKeys.keys, _serverRowId]) {
      final rect = _rowRect(rowId);
      if (rect == null || !rect.contains(global)) continue;
      final t = (global.dy - rect.top) / rect.height;
      final zone = t < 0.28
          ? _DropZone.before
          : t > 0.72
          ? _DropZone.after
          : _DropZone.into;
      return (rowId, zone);
    }
    return null;
  }

  /// Channel ids inside [id]'s subtree, including [id] itself — the set of
  /// INVALID drop targets for a drag of [id] (a channel cannot move into
  /// itself).
  Set<int> _subtreeIds(int id) {
    final result = <int>{id};
    var grew = true;
    while (grew) {
      grew = false;
      for (final c in widget.channels) {
        if (result.contains(c.parentId) && result.add(c.id)) {
          grew = true;
        }
      }
    }
    return result;
  }

  void _onRowLongPressStart(LongPressStartDetails details) {
    _dragGlobalStart = details.globalPosition;
  }

  void _onRowLongPressMove(TsChannel channel, LongPressMoveUpdateDetails d) {
    if (!_dragActive) {
      if ((d.globalPosition - _dragGlobalStart).distance <
          _dragStartThreshold) {
        return;
      }
      setState(() {
        _dragKind = _DragKind.channel;
        _draggingId = channel.id;
      });
    }
    _dragPos.value = _toLocal(d.globalPosition);
    _updateHover(d.globalPosition);
  }

  void _onRowLongPressEnd(TsChannel channel) {
    if (!_dragActive) {
      // Plain long press (no drag): open the channel menu — the fixed
      // gesture, independent of the drag feature.
      widget.onChannelMenu?.call(channel);
      return;
    }
    _resolveDrop();
  }

  void _onDragCancel() {
    if (_dragActive) setState(_clearDrag);
  }

  /// Starts a drag straight from a mouse press-move (desktop): the same
  /// state the touch path reaches through its long-press handlers.
  void _beginDrag(_DragKind kind, int id, Offset global) {
    setState(() {
      _dragKind = kind;
      _draggingId = id;
    });
    _dragPos.value = _toLocal(global);
    _updateHover(global);
  }

  void _onDragPanUpdate(DragUpdateDetails d) {
    if (!_dragActive) return;
    _dragPos.value = _toLocal(d.globalPosition);
    _updateHover(d.globalPosition);
  }

  void _onDragPanEnd(DragEndDetails d) {
    if (_dragActive) _resolveDrop();
  }

  /// Mouse-only immediate-drag recognizer for a row: press + move drags at
  /// once, no long-press hold (that stays the touch gesture). Restricting
  /// to the mouse keeps trackpad scrolling owned by the scrollable and
  /// touch devices untouched.
  Map<Type, GestureRecognizerFactory> _mouseDragGestures(
    void Function(DragStartDetails) onStart,
  ) {
    return {
      PanGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<PanGestureRecognizer>(
            () => PanGestureRecognizer(),
            (instance) {
              instance
                ..supportedDevices = const {PointerDeviceKind.mouse}
                ..onStart = onStart
                ..onUpdate = _onDragPanUpdate
                ..onEnd = _onDragPanEnd
                ..onCancel = _onDragCancel;
            },
          ),
    };
  }

  /// Whether this client row may start a drag. Our own row always can —
  /// dropping it is a JOIN, not a `clientmove` of another user, so no move
  /// permission is needed. Everyone else uses the client sheet's move gate —
  /// "unknown → optimistic": while the server has not pushed the permission
  /// hints (`permissionHints == 0`) the drag is allowed and the server's
  /// perm_op receipt decides.
  bool _canDragClient(TsClient client) =>
      widget.onClientDrop != null &&
      (client.id == widget.ownClientId ||
          client.permissionHints == 0 ||
          client.canMoveClient);

  void _onClientLongPressMove(TsClient client, LongPressMoveUpdateDetails d) {
    if (!_dragActive) {
      if (!_canDragClient(client) ||
          (d.globalPosition - _dragGlobalStart).distance <
              _dragStartThreshold) {
        return;
      }
      setState(() {
        _dragKind = _DragKind.client;
        _draggingId = client.id;
      });
    }
    _dragPos.value = _toLocal(d.globalPosition);
    _updateHover(d.globalPosition);
  }

  void _onClientLongPressEnd(TsClient client) {
    if (!_dragActive) {
      // Plain long press (no drag): same as tapping the row — opens the
      // per-client sheet (voice settings for ourselves).
      widget.onClientTap?.call(client.id);
      return;
    }
    _resolveDrop();
  }

  void _clearDrag() {
    _draggingId = null;
    _dragKind = null;
    _hoverRowId = null;
    _hoverZone = null;
    _hoverBoundaryY = null;
  }

  void _updateHover(Offset global) {
    int? newHover;
    _DropZone? newZone;
    double? newBoundary;
    final hit = _hitTestRow(global);
    if (hit != null) {
      final (rowId, zone) = hit;
      if (_dragKind == _DragKind.client) {
        // A client always moves INTO a channel — every part of the row is
        // the same target (whole-row highlight, no insertion line). The
        // server node and the client's current channel are not targets.
        final client = widget.clients
            .where((c) => c.id == _draggingId)
            .firstOrNull;
        // Joining (our own row) also obeys the target's join permission —
        // the same gate as tapping the channel (unknown hints → optimistic),
        // so a channel we cannot join never highlights as a target.
        final target = widget.channels.where((c) => c.id == rowId).firstOrNull;
        final mayJoin =
            target == null || target.permissionHints == 0 || target.canJoin;
        if (rowId != _serverRowId &&
            client != null &&
            rowId != client.channelId &&
            (client.id != widget.ownClientId || mayJoin)) {
          newHover = rowId;
          newZone = _DropZone.into;
        }
      } else if (!_subtreeIds(_draggingId!).contains(rowId)) {
        newHover = rowId;
        newZone = zone;
        if (zone != _DropZone.into) {
          final rect = _rowRect(rowId);
          if (rect != null) {
            newBoundary = _toLocal(
              Offset(0, zone == _DropZone.before ? rect.top : rect.bottom),
            ).dy;
          }
        }
      }
    }
    if (newHover != _hoverRowId || newZone != _hoverZone) {
      setState(() {
        _hoverRowId = newHover;
        _hoverZone = newZone;
        _hoverBoundaryY = newBoundary;
      });
    }
  }

  /// Turns the current hover into a `channelmove` / `clientmove` call once
  /// the finger lifts. For channels, insertion points carry the id of the
  /// sibling the dropped channel must follow (0 = first) and "into" targets
  /// append at the end of that channel's children; for clients, any point of
  /// a channel row means "move the user into it".
  void _resolveDrop() {
    final dragged = _draggingId;
    final kind = _dragKind;
    final hover = _hoverRowId;
    final zone = _hoverZone;
    setState(_clearDrag);
    if (dragged == null || kind == null || hover == null || zone == null) {
      return;
    }
    if (kind == _DragKind.client) {
      if (widget.onClientDrop == null) return;
      // The user may have left the server while being dragged, and the
      // server node / their current channel were never valid targets.
      final client = widget.clients.where((c) => c.id == dragged).firstOrNull;
      if (client == null ||
          hover == _serverRowId ||
          hover == client.channelId) {
        return;
      }
      widget.onClientDrop!(dragged, hover);
      return;
    }
    if (widget.onChannelDrop == null) return;
    final draggedChannel = widget.channels
        .where((c) => c.id == dragged)
        .firstOrNull;
    if (draggedChannel == null) return;

    final int parentId;
    final int? afterId;
    if (hover == _serverRowId || zone == _DropZone.into) {
      parentId = hover == _serverRowId ? 0 : hover;
      afterId = _lastChildId(parentId);
    } else {
      final target = widget.channels.where((c) => c.id == hover).firstOrNull;
      if (target == null) return;
      parentId = target.parentId;
      afterId = zone == _DropZone.after
          ? target.id
          : _previousSiblingId(target);
    }
    // Same place as before — nothing to send.
    if (parentId == draggedChannel.parentId &&
        afterId == draggedChannel.order) {
      return;
    }
    widget.onChannelDrop!(dragged, parentId, afterId);
  }

  /// The resolved-order children of [parentId] (0 = top level).
  List<TsChannel> _orderedChildren(int parentId) => TsChannel.resolveOrder(
    widget.channels.where((c) => c.parentId == parentId).toList()
      ..sort((a, b) => a.id.compareTo(b.id)),
    linkedList: widget.useLinkedListOrder,
  );

  int _lastChildId(int parentId) {
    final kids = _orderedChildren(parentId);
    return kids.isEmpty ? 0 : kids.last.id;
  }

  int _previousSiblingId(TsChannel channel) {
    final siblings = _orderedChildren(channel.parentId);
    final idx = siblings.indexWhere((c) => c.id == channel.id);
    return idx <= 0 ? 0 : siblings[idx - 1].id;
  }

  /// Wraps the tree contents with the drag overlays: the insertion line and
  /// the floating name pill that follows the finger.
  Widget _withOverlays(Widget child) {
    return Stack(
      children: [
        child,
        if (_hoverZone != null &&
            _hoverZone != _DropZone.into &&
            _hoverBoundaryY != null)
          Positioned(
            left: 0,
            right: 0,
            top: _hoverBoundaryY! - 1.5,
            child: IgnorePointer(
              child: Container(height: 1.5, color: GraphiteColors.teal),
            ),
          ),
        if (_dragActive)
          ValueListenableBuilder(
            valueListenable: _dragPos,
            builder: (context, pos, _) {
              final Widget pill;
              if (_dragKind == _DragKind.client) {
                final client = widget.clients
                    .where((c) => c.id == _draggingId)
                    .firstOrNull;
                if (client == null) return const SizedBox.shrink();
                pill = _dragPill(Icons.person, client.nickname);
              } else {
                final dragged = widget.channels
                    .where((c) => c.id == _draggingId)
                    .firstOrNull;
                if (dragged == null) return const SizedBox.shrink();
                pill = _dragPill(
                  dragged
                          .children(
                            widget.channels,
                            linkedList: widget.useLinkedListOrder,
                          )
                          .isNotEmpty
                      ? Icons.folder
                      : Icons.tag,
                  dragged.name,
                );
              }
              return Positioned(
                left: pos.dx + 12,
                top: pos.dy - 14,
                child: IgnorePointer(child: pill),
              );
            },
          ),
      ],
    );
  }

  /// The floating pill that follows the finger during a drag: an icon plus
  /// the dragged channel's / client's name.
  Widget _dragPill(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: GraphiteColors.chip,
        borderRadius: BorderRadius.circular(GraphiteRadii.chip),
        border: Border.all(color: GraphiteColors.ink, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: GraphiteColors.ink),
          const SizedBox(width: 6),
          Text(
            label,
            style: GraphiteType.meta(color: GraphiteColors.ink, fontSize: 13),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final roots = _roots;
    // The server root node stays visible even before the roster arrives —
    // an empty channel list shows it above the "no channels" hint instead
    // of swallowing the whole tree.
    if (roots.isEmpty) {
      return _withOverlays(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildServerTile(),
            Expanded(
              child: GraphiteEmptyState(
                title: AppLocalizations.of(context).noChannels,
              ),
            ),
          ],
        ),
      );
    }
    final activityIds = _channelsWithActivity(_clientsByChannel);
    return _withOverlays(
      ListView.builder(
        padding: EdgeInsets.zero,
        itemCount: roots.length + 1,
        // Index 0 is the server root node; the channels nest one level below.
        itemBuilder: (context, index) => index == 0
            ? _buildServerTile()
            : _buildTile(roots[index - 1], 1, activityIds),
      ),
    );
  }

  /// The TS3-style server root node above the channel list. All gestures
  /// open the server menu (there is nothing to "join" on the server itself).
  Widget _buildServerTile() {
    final canOpenMenu = widget.onServerMenu != null;
    final hovered = _hoverZone == _DropZone.into && _hoverRowId == _serverRowId;
    return Material(
      key: _serverRowKey,
      color: hovered ? GraphiteColors.chip : GraphiteColors.module,
      child: InkWell(
        onTap: canOpenMenu ? widget.onServerMenu : null,
        onLongPress: canOpenMenu ? widget.onServerMenu : null,
        onSecondaryTapUp: canOpenMenu ? (_) => widget.onServerMenu!() : null,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(
                left: 8,
                top: 12,
                bottom: 12,
                right: 12,
              ),
              child: Row(
                children: [
                  const SizedBox(width: 22),
                  const Icon(
                    Icons.dns_outlined,
                    size: 16,
                    color: GraphiteColors.secondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.serverName,
                      style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const GraphiteHairline(
              margin: EdgeInsets.symmetric(horizontal: 14),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTile(TsChannel channel, int depth, Set<int> activityIds) {
    final al = AppLocalizations.of(context);
    final children = channel.children(
      widget.channels,
      linkedList: widget.useLinkedListOrder,
    );
    final clientsInChannel = _clientsByChannel[channel.id] ?? const [];
    final isSelected = channel.id == widget.selectedChannelId;
    final hasChildren = children.isNotEmpty;
    final hasClients = clientsInChannel.isNotEmpty;
    final hasActivity = hasClients || activityIds.contains(channel.id);
    // A channel can be folded when it has sub-channels or members.
    final canCollapse = hasChildren || hasClients;
    final isExpanded = hasActivity
        ? !_collapsed.contains(channel.id)
        : _expanded.contains(channel.id);
    // Permission hints arrive shortly after connect (the server pushes them
    // on subscribe). Until then `permissionHints == 0` means "unknown", not
    // "denied" — only gate once the server explicitly denies joining.
    final hintsKnown = channel.permissionHints != 0;
    final mayJoin = !hintsKnown || channel.canJoin || isSelected;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Channel row — the outer GestureDetector owns the touch gestures:
        // hold still (then release) = menu, hold + move = drag the channel.
        // The RawGestureDetector adds the desktop mouse drag: press + move.
        RawGestureDetector(
          gestures: _mouseDragGestures(
            (d) => _beginDrag(_DragKind.channel, channel.id, d.globalPosition),
          ),
          child: GestureDetector(
            onLongPressStart: _onRowLongPressStart,
            onLongPressMoveUpdate: (d) => _onRowLongPressMove(channel, d),
            onLongPressEnd: (_) => _onRowLongPressEnd(channel),
            onLongPressCancel: _onDragCancel,
            // Desktop right-click: the menu directly, never the drag state.
            onSecondaryTapUp: (_) => widget.onChannelMenu?.call(channel),
            child: Material(
              key: _rowKeys.putIfAbsent(channel.id, () => GlobalKey()),
              color: _hoverZone == _DropZone.into && _hoverRowId == channel.id
                  ? GraphiteColors.chip
                  : isSelected
                  ? GraphiteColors.chip
                  : Colors.transparent,
              child: InkWell(
                onTap: () {
                  // Permission gate: a channel we cannot join shows a hint
                  // instead of attempting the move (skip when we are already in
                  // it — the hints may lag behind the optimistic selection).
                  if (!mayJoin) {
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(
                        SnackBar(
                          content: Text(al.channelsNoJoinPermission),
                          duration: const Duration(seconds: 2),
                        ),
                      );
                    return;
                  }
                  widget.onChannelTap(channel);
                  // Auto-expand the channel when joining it (also clears a
                  // manual collapse so the member we "joined to meet" or
                  // ourselves shows).
                  if (_collapsed.contains(channel.id) ||
                      (canCollapse && !isExpanded)) {
                    setState(() {
                      _expanded.add(channel.id);
                      _collapsed.remove(channel.id);
                    });
                  }
                },
                child: Stack(
                  children: [
                    if (isSelected)
                      Positioned(
                        left: 0,
                        top: 8,
                        bottom: 8,
                        width: 2,
                        child: Container(color: GraphiteColors.ink),
                      ),
                    Padding(
                      padding: EdgeInsets.only(
                        left: 8.0 + depth * 20.0,
                        top: 10,
                        bottom: 10,
                        right: 10,
                      ),
                      child: Row(
                        children: [
                          // Expand/collapse arrow for foldable channels
                          if (canCollapse)
                            GestureDetector(
                              onTap: () {
                                setState(() {
                                  if (isExpanded) {
                                    // Remember the collapse against whichever
                                    // default currently applies to the channel.
                                    if (hasActivity) {
                                      _collapsed.add(channel.id);
                                    } else {
                                      _expanded.remove(channel.id);
                                    }
                                  } else {
                                    if (hasActivity) {
                                      _collapsed.remove(channel.id);
                                    } else {
                                      _expanded.add(channel.id);
                                    }
                                  }
                                });
                              },
                              child: Icon(
                                isExpanded
                                    ? Icons.keyboard_arrow_down
                                    : Icons.keyboard_arrow_right,
                                size: 18,
                                color: GraphiteColors.secondary,
                              ),
                            )
                          else
                            const SizedBox(width: 18),
                          const SizedBox(width: 4),
                          // Channel icon
                          Icon(
                            hasChildren ? Icons.folder_outlined : Icons.tag,
                            size: 16,
                            color: isSelected
                                ? GraphiteColors.ink
                                : GraphiteColors.secondary,
                          ),
                          const SizedBox(width: 6),
                          // Channel name with a trailing lock badge: closed = needs
                          // a password, open = already entered in this session.
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    channel.name,
                                    style: GraphiteType.rowLabel(
                                      color: isSelected
                                          ? GraphiteColors.ink
                                          : GraphiteColors.text,
                                      fontWeight: isSelected
                                          ? FontWeight.w500
                                          : FontWeight.w400,
                                      fontSize: 15,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (channel.hasPassword) ...[
                                  const SizedBox(width: 5),
                                  Icon(
                                    (widget.sessionPasswordKnown?.call(
                                              channel.id,
                                            ) ??
                                            false)
                                        ? Icons.lock_open_outlined
                                        : Icons.lock_outline,
                                    size: 12,
                                    color:
                                        (widget.sessionPasswordKnown?.call(
                                              channel.id,
                                            ) ??
                                            false)
                                        ? GraphiteColors.ink
                                        : GraphiteColors.secondary,
                                  ),
                                ],
                              ],
                            ),
                          ),
                          // Permission indicators
                          if (hintsKnown &&
                              !channel.canJoin &&
                              !isSelected) ...[
                            const SizedBox(width: 6),
                            Tooltip(
                              message: al.channelsNoJoinPermission,
                              child: const Icon(
                                Icons.block,
                                size: 13,
                                color: GraphiteColors.secondary,
                              ),
                            ),
                          ],
                          if (channel.neededTalkPower > widget.ownTalkPower &&
                              !isSelected) ...[
                            const SizedBox(width: 6),
                            Tooltip(
                              message: al.channelTalkPowerNeeded(
                                channel.neededTalkPower,
                              ),
                              child: const Icon(
                                Icons.mic_off_outlined,
                                size: 12,
                                color: GraphiteColors.secondary,
                              ),
                            ),
                          ],
                          // Active RTMP stream LIVE pill — tappable to watch.
                          if (widget.rtmpStreams[channel.id]
                              case final rtmpStream?) ...[
                            const SizedBox(width: 6),
                            GestureDetector(
                              onTap: () => widget.onChannelStreamTap?.call(
                                channel,
                                rtmpStream,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  GraphiteChip.status(
                                    label: al.rtmpLiveBadge,
                                    dotTeal: true,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                  ),
                                  if (rtmpStream.hasPassword) ...[
                                    const SizedBox(width: 4),
                                    const Icon(
                                      Icons.lock_outline,
                                      size: 11,
                                      color: GraphiteColors.secondary,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                          // Client count badge — redundant while the members are
                          // visible, so only shown on a folded channel.
                          if (channel.clientCount > 0 &&
                              !(isExpanded && hasClients)) ...[
                            const SizedBox(width: 6),
                            Text(
                              '${channel.clientCount}',
                              style: GraphiteType.monoIndex(
                                color: isSelected
                                    ? GraphiteColors.ink
                                    : GraphiteColors.tertiary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        // Members nested under their channel (TS3 order: clients above
        // sub-channels), then the sub-channels — only while expanded.
        if (isExpanded) ...[
          for (final client in clientsInChannel)
            // The outer GestureDetector owns the touch gestures, mirroring
            // the channel rows: hold + move = drag the client onto a
            // channel, hold still (then release) = open the per-client
            // sheet. The RawGestureDetector adds the desktop mouse drag;
            // without move permission there is nothing to drag, so the
            // recognizer stays off.
            RawGestureDetector(
              gestures: _canDragClient(client)
                  ? _mouseDragGestures(
                      (d) => _beginDrag(
                        _DragKind.client,
                        client.id,
                        d.globalPosition,
                      ),
                    )
                  : const {},
              child: GestureDetector(
                onLongPressStart: _onRowLongPressStart,
                onLongPressMoveUpdate: (d) => _onClientLongPressMove(client, d),
                onLongPressEnd: (_) => _onClientLongPressEnd(client),
                onLongPressCancel: _onDragCancel,
                // Desktop right-click: same sheet as a hold-still long press.
                onSecondaryTapUp: (_) => widget.onClientTap?.call(client.id),
                child: ClientRow(
                  client: client,
                  // Talk power is per channel: use THIS channel's restriction.
                  channelNeededTalkPower: channel.neededTalkPower,
                  serverGroups: widget.serverGroups,
                  // Align roughly with the channel icon of this depth.
                  indent: 30.0 + depth * 20.0,
                  onTap: widget.onClientTap == null
                      ? null
                      : () => widget.onClientTap!(client.id),
                ),
              ),
            ),
          ...children.map((ch) => _buildTile(ch, depth + 1, activityIds)),
        ],
      ],
    );
  }
}
