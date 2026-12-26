import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// Password prompt shown before joining a locked channel. Returns the entered
/// password, or null when the user cancelled.
Future<String?> showChannelPasswordDialog(
  BuildContext context, {
  required String channelName,
  String? errorMessage,
}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => _ChannelPasswordDialog(
      channelName: channelName,
      errorMessage: errorMessage,
    ),
  );
}

class _ChannelPasswordDialog extends StatefulWidget {
  const _ChannelPasswordDialog({required this.channelName, this.errorMessage});

  final String channelName;
  final String? errorMessage;

  @override
  State<_ChannelPasswordDialog> createState() => _ChannelPasswordDialogState();
}

class _ChannelPasswordDialogState extends State<_ChannelPasswordDialog> {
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
      title: Text(al.channelPasswordTitle),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.channelName,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            autofocus: true,
            obscureText: true,
            style: GraphiteType.body(color: GraphiteColors.ink),
            decoration: InputDecoration(hintText: al.channelPasswordHint),
            onSubmitted: (text) => Navigator.of(context).pop(text),
          ),
          if (widget.errorMessage != null &&
              widget.errorMessage!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              widget.errorMessage!,
              style: GraphiteType.meta(
                color: GraphiteColors.ink,
                fontSize: 12.5,
              ),
            ),
          ],
        ],
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.cancel,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.ok,
          variant: GraphitePillVariant.primary,
          onPressed: () => Navigator.of(context).pop(_controller.text),
        ),
      ],
    );
  }
}
