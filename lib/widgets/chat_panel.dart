import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/chat_message.dart';
import '../models/ts_state.dart';
import '../plugins/plugin_manager.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';
import 'ts_rich_text.dart';

/// The chat bottom-sheet body: a conversation tab row (channel / server /
/// per-peer private chats), research-thread message list of the selected
/// conversation and the outlined input row routing to the matching send target.
class ChatPanel extends ConsumerStatefulWidget {
  const ChatPanel({super.key});

  @override
  ConsumerState<ChatPanel> createState() => _ChatPanelState();
}

class _ChatPanelState extends ConsumerState<ChatPanel> {
  final _controller = TextEditingController();
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    // The conversation the panel opens on is on screen — its messages count
    // as seen right away.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _notifier.markConversationSeen(
        ref.read(tsConnectionProvider.select((s) => s.selectedConversation)),
      );
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  TsConnectionNotifier get _notifier => ref.read(tsConnectionProvider.notifier);

  void _sendMessage() {
    final text = _controller.text.trim();
    if (text.isEmpty) return;

    final conn = ref.read(tsConnectionProvider);
    final conversation = conn.selectedConversation;
    if (text.startsWith('/')) {
      final handled = ref
          .read(pluginManagerProvider.notifier)
          .tryHandleSlashCommand(
            rawText: text,
            conversation: conversation,
            activeProtocol: conn.activeProtocol.wireValue,
            onSystemMessage: _notifier.appendSystemMessage,
          );
      if (handled) {
        _controller.clear();
        _scrollToBottom();
        return;
      }
    }

    if (conversation.startsWith('pm:')) {
      _notifier.sendPrivateMessage(int.parse(conversation.substring(3)), text);
    } else if (conversation == 'server') {
      _notifier.sendServerMessage(text);
    } else {
      _notifier.sendChannelMessage(text);
    }
    _controller.clear();
    _scrollToBottom();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  String _conversationLabel(
    TsConnectionState conn,
    String conversation,
    AppLocalizations al,
  ) {
    if (conversation == 'channel') return al.chatChannel;
    if (conversation == 'server') return al.chatServer;
    if (conversation.startsWith('pm:')) {
      final id = int.parse(conversation.substring(3));
      return conn.conversationTitles[conversation] ??
          conn.clients.where((c) => c.id == id).firstOrNull?.nickname ??
          conversation;
    }
    return conversation;
  }

  IconData _conversationIcon(String conversation) {
    if (conversation == 'channel') return Icons.tag;
    if (conversation == 'server') return Icons.public;
    return Icons.person_outline_rounded;
  }

  int _unreadCount(TsConnectionState conn, String conversation) {
    return conn.unreadIds[conversation]?.length ?? 0;
  }

  String _formatTime(DateTime ts) {
    final h = ts.hour.toString().padLeft(2, '0');
    final m = ts.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(tsConnectionProvider);
    final al = AppLocalizations.of(context);
    final conversation = conn.selectedConversation;
    final messages = conn.messages
        .where((m) => m.conversationId == conversation)
        .toList();

    // Auto-scroll when a message arrives in the visible conversation
    ref.listen(
      tsConnectionProvider.select(
        (s) => s.messages
            .where((m) => m.conversationId == s.selectedConversation)
            .length,
      ),
      (_, __) {
        _scrollToBottom();
        _notifier.markConversationSeen(
          ref.read(tsConnectionProvider.select((s) => s.selectedConversation)),
        );
      },
    );

    // The server refused one of our messages (e.g. missing server-chat
    // permission) — tell the user instead of letting it vanish silently.
    ref.listen(tsConnectionProvider.select((s) => s.sendFailedError), (
      previous,
      next,
    ) {
      if (next == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(al.messageSendFailed(next)),
          duration: const Duration(seconds: 3),
        ),
      );
      _notifier.clearSendFailure();
    });

    return Column(
      children: [
        const GraphiteSheetHandle(),
        _buildConversationTabs(conn, al),
        _buildSlashHintBar(conn),
        const GraphiteHairline(),
        Expanded(
          child: messages.isEmpty
              ? GraphiteEmptyState(title: al.noMessagesYet)
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  itemCount: messages.length,
                  itemBuilder: (context, index) =>
                      _buildMessageTile(context, messages[index], conn),
                ),
        ),
        _buildSlashHintBar(conn),
        const GraphiteHairline(),
        Container(
          color: GraphiteColors.canvas,
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _controller,
                    style: GraphiteType.body(
                      color: GraphiteColors.ink,
                      fontSize: 15,
                    ),
                    decoration: InputDecoration(
                      hintText: al.sendMessageHint,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                    ),
                    onSubmitted: (_) => _sendMessage(),
                  ),
                ),
                const SizedBox(width: 10),
                GraphitePillButton.compact(
                  label: al.send,
                  icon: Icons.arrow_upward_rounded,
                  variant: GraphitePillVariant.primary,
                  onPressed: _sendMessage,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSlashHintBar(TsConnectionState conn) {
    final commands = ref
        .watch(pluginManagerProvider)
        .commandsFor(conn.activeProtocol.wireValue);
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _controller,
      builder: (context, value, _) {
        final txt = value.text;
        if (!txt.startsWith('/') || txt.contains(' ')) {
          return const SizedBox.shrink();
        }
        final prefix = txt.substring(1).toLowerCase();
        final matches = <String>[
          if ('help'.startsWith(prefix)) 'help',
          for (final c in commands)
            if (c.command.name.toLowerCase().startsWith(prefix)) c.command.name,
        ];
        if (matches.isEmpty) return const SizedBox.shrink();
        return Container(
          height: 38,
          color: GraphiteColors.canvas,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: matches.length,
            separatorBuilder: (_, __) =>
                const SizedBox(width: GraphiteSpacing.chipGap),
            itemBuilder: (_, idx) {
              final cmd = matches[idx];
              return GraphiteChip(
                label: '/$cmd',
                style: GraphiteChipStyle.outlined,
                onTap: () {
                  final next = '/$cmd ';
                  _controller.value = TextEditingValue(
                    text: next,
                    selection: TextSelection.collapsed(offset: next.length),
                  );
                },
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildConversationTabs(TsConnectionState conn, AppLocalizations al) {
    final notifier = _notifier;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: Row(
        children: [
          for (final (i, conversation) in conn.openConversations.indexed) ...[
            if (i > 0) const SizedBox(width: GraphiteSpacing.chipGap),
            GraphiteChip(
              label: _conversationLabel(conn, conversation, al),
              count: _unreadCount(conn, conversation) > 0
                  ? '${_unreadCount(conn, conversation)}'
                  : null,
              icon: _conversationIcon(conversation),
              style: conversation == conn.selectedConversation
                  ? GraphiteChipStyle.selected
                  : GraphiteChipStyle.filled,
              onTap: conversation == conn.selectedConversation
                  ? null
                  : () {
                      notifier.selectConversation(conversation);
                      _scrollToBottom();
                    },
              onClose: conversation == 'channel'
                  ? null
                  : () => notifier.closeConversation(conversation),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMessageTile(
    BuildContext context,
    ChatMessage msg,
    TsConnectionState conn,
  ) {
    if (msg.isSystem) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: TsRichText(
          text: msg.message,
          textAlign: TextAlign.center,
          baseStyle: GraphiteType.meta(
            color: GraphiteColors.secondary,
            fontSize: 12.5,
          ),
          linkColor: GraphiteColors.ink,
        ),
      );
    }

    final isOwn = msg.fromClientId == conn.ownClientId;
    final card = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: isOwn ? GraphiteColors.chip : GraphiteColors.module,
        borderRadius: BorderRadius.circular(GraphiteRadii.module),
        border: isOwn
            ? Border.all(color: GraphiteColors.outline, width: 1)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            msg.fromClient,
            style: GraphiteType.moduleHead(
              color: GraphiteColors.ink,
              fontSize: 13.5,
            ),
          ),
          const SizedBox(height: 5),
          TsRichText(
            text: msg.message,
            baseStyle: GraphiteType.body(
              color: GraphiteColors.text,
              fontSize: 14.5,
            ),
            linkColor: GraphiteColors.ink,
          ),
        ],
      ),
    );

    return Padding(
      padding: EdgeInsets.only(
        top: 4,
        bottom: 8,
        left: isOwn ? 46 : 0,
        right: isOwn ? 0 : 46,
      ),
      child: Align(
        alignment: isOwn ? Alignment.centerRight : Alignment.centerLeft,
        child: Column(
          crossAxisAlignment: isOwn
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            card,
            const SizedBox(height: 4),
            Text(_formatTime(msg.timestamp), style: GraphiteType.monoIndex()),
          ],
        ),
      ),
    );
  }
}
