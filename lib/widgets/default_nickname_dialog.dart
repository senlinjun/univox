import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// First-launch prompt asking for a global default username. Returns the
/// trimmed username when saved, or `null` when skipped.
Future<String?> showDefaultNicknameDialog(
  BuildContext context, {
  String initial = '',
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _DefaultNicknameDialog(initial: initial),
  );
}

class _DefaultNicknameDialog extends StatefulWidget {
  final String initial;

  const _DefaultNicknameDialog({this.initial = ''});

  @override
  State<_DefaultNicknameDialog> createState() => _DefaultNicknameDialogState();
}

class _DefaultNicknameDialogState extends State<_DefaultNicknameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) return;
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final canSave = _controller.text.trim().isNotEmpty;
    return AlertDialog(
      title: Text(al.defaultNicknamePromptTitle),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            al.defaultNicknamePromptBody,
            style: GraphiteType.body(color: GraphiteColors.secondary),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _controller,
            autofocus: true,
            textInputAction: TextInputAction.done,
            style: GraphiteType.body(color: GraphiteColors.ink),
            decoration: InputDecoration(
              hintText: al.defaultNicknameHint,
              prefixIcon: const Icon(
                Icons.person_outline,
                color: GraphiteColors.secondary,
                size: 18,
              ),
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.skip,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.save,
          variant: GraphitePillVariant.primary,
          onPressed: canSave ? _submit : null,
        ),
      ],
    );
  }
}
