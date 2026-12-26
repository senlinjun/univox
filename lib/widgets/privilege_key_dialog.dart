import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// Privilege-key prompt shown when the server announced
/// `ask_for_privilegekey`. Returns the entered key, or null when cancelled.
Future<String?> showPrivilegeKeyDialog(BuildContext context) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => const _PrivilegeKeyDialog(),
  );
}

class _PrivilegeKeyDialog extends StatefulWidget {
  const _PrivilegeKeyDialog();

  @override
  State<_PrivilegeKeyDialog> createState() => _PrivilegeKeyDialogState();
}

class _PrivilegeKeyDialogState extends State<_PrivilegeKeyDialog> {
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
      title: Text(al.privilegeKeyTitle),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            al.privilegeKeyBody,
            style: GraphiteType.body(color: GraphiteColors.secondary),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            autofocus: true,
            obscureText: false,
            style: GraphiteType.body(color: GraphiteColors.ink),
            decoration: InputDecoration(hintText: al.privilegeKeyHint),
            onSubmitted: (text) => Navigator.of(context).pop(text),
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
          label: al.ok,
          variant: GraphitePillVariant.primary,
          onPressed: () => Navigator.of(context).pop(_controller.text),
        ),
      ],
    );
  }
}
