import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/server_info.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

enum ServerEditAction { save, createChannel }

/// The outcome of the server settings page. [ServerEditAction.save] carries
/// the edited values (null = leave untouched; [password] '' clears the
/// server password, a value sets it — it can never be read back, so there
/// is no prefill). [ServerEditAction.createChannel] asks the caller to open
/// the channel form at top level.
class ServerEditResult {
  final ServerEditAction action;

  final String? name;
  final String? password;
  final int? maxClients;

  const ServerEditResult.save({this.name, this.password, this.maxClients})
    : action = ServerEditAction.save;

  const ServerEditResult.createChannel()
    : action = ServerEditAction.createChannel,
      name = null,
      password = null,
      maxClients = null;
}

/// Pushes the full-screen server settings page (opened from the server root
/// node in the channel tree). [canEdit] — the same admin heuristics as the
/// channel management entries — enables the form; without it the page is
/// read-only info. [canCreateChannel] shows the create-channel entry (it
/// moved here from the old server menu). Returns the chosen action, or null
/// when the user backed out.
Future<ServerEditResult?> pushServerEditPage(
  BuildContext context, {
  required TsServerInfo info,
  required bool canEdit,
  required bool canCreateChannel,
}) {
  return Navigator.of(context).push<ServerEditResult>(
    MaterialPageRoute(
      builder: (_) => ServerEditScreen(
        info: info,
        canEdit: canEdit,
        canCreateChannel: canCreateChannel,
      ),
    ),
  );
}

class ServerEditScreen extends StatefulWidget {
  const ServerEditScreen({
    super.key,
    required this.info,
    required this.canEdit,
    required this.canCreateChannel,
  });

  /// Prefill snapshot (name / max clients; the password is never readable).
  final TsServerInfo info;

  /// False renders the form read-only (no password section, no save).
  final bool canEdit;

  /// Shows the "create channel" entry.
  final bool canCreateChannel;

  @override
  State<ServerEditScreen> createState() => _ServerEditScreenState();
}

class _ServerEditScreenState extends State<ServerEditScreen> {
  late final TextEditingController _name;
  late final TextEditingController _maxClients;
  late final TextEditingController _password;

  // The prefilled values — unchanged fields are NOT re-sent (an edit that
  // only rewrites current values would just make the server re-broadcast a
  // notifyserveredited to everyone).
  late final String _initialName;
  late final int? _initialMaxClients;

  /// The "remove password" switch — submitting it clears the server
  /// password (an empty `serveredit` password). TS3 never sends the current
  /// password to clients, so there is nothing to prefill.
  bool _removePassword = false;

  @override
  void initState() {
    super.initState();
    final info = widget.info;
    _name = TextEditingController(text: info.name);
    _initialName = info.name;
    _maxClients = TextEditingController(
      text: info.maxClients?.toString() ?? '',
    );
    _initialMaxClients = info.maxClients;
    _password = TextEditingController();
  }

  @override
  void dispose() {
    _name.dispose();
    _maxClients.dispose();
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    final max = int.tryParse(_maxClients.text.trim());
    Navigator.of(context).pop(
      ServerEditResult.save(
        name: name.isNotEmpty && name != _initialName ? name : null,
        // Empty = don't touch (a server has no "unlimited" — a cleared field
        // must not zero out the limit). Clamped to u16: the FFI boundary
        // parses the JSON into a Rust u16 and a bad value would silently
        // drop the whole request.
        maxClients: max != null && max != _initialMaxClients
            ? max.clamp(1, 0xFFFF)
            : null,
        password: _removePassword
            ? ''
            : (_password.text.isEmpty ? null : _password.text),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final canEdit = widget.canEdit;
    final hasName = _name.text.trim().isNotEmpty;
    return Scaffold(
      body: Column(
        children: [
          GraphiteNavBar(title: al.serverSettingsTitle),
          Expanded(
            child: SafeArea(
              top: false,
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: GraphiteSpacing.margin,
                  vertical: 14,
                ),
                children: [
                  if (!canEdit) ...[
                    Row(
                      children: [
                        const Icon(
                          Icons.lock_outline,
                          size: 14,
                          color: GraphiteColors.secondary,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            al.serverReadOnlyHint,
                            style: GraphiteType.meta(fontSize: 12.5),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                  GraphiteModule(
                    child: Column(
                      children: [
                        TextField(
                          controller: _name,
                          readOnly: !canEdit,
                          style: GraphiteType.body(color: GraphiteColors.ink),
                          decoration: InputDecoration(labelText: al.serverName),
                          onChanged: (_) => setState(() {}),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _maxClients,
                          readOnly: !canEdit,
                          keyboardType: TextInputType.number,
                          style: GraphiteType.body(
                            color: GraphiteColors.ink,
                            tabularDigits: true,
                          ),
                          decoration: InputDecoration(
                            labelText: al.serverMaxClientsLabel,
                          ),
                        ),
                        if (canEdit) ...[
                          const SizedBox(height: 12),
                          TextField(
                            controller: _password,
                            obscureText: true,
                            enabled: !_removePassword,
                            style: GraphiteType.body(color: GraphiteColors.ink),
                            decoration: InputDecoration(
                              labelText: al.serverPasswordLabel,
                              helperText: al.serverPasswordHelper,
                            ),
                          ),
                          const SizedBox(height: 8),
                          const GraphiteHairline(),
                          const SizedBox(height: 4),
                          SwitchListTile(
                            value: _removePassword,
                            onChanged: (v) =>
                                setState(() => _removePassword = v),
                            title: Text(
                              al.serverPasswordRemove,
                              style: GraphiteType.rowLabel(
                                color: GraphiteColors.ink,
                              ),
                            ),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (widget.canCreateChannel && !canEdit) ...[
                    const SizedBox(height: GraphiteSpacing.sectionGap),
                    GraphitePillButton(
                      icon: Icons.add_circle_outline,
                      label: al.menuCreateChannel,
                      variant: GraphitePillVariant.ghost,
                      onPressed: () => Navigator.of(
                        context,
                      ).pop(const ServerEditResult.createChannel()),
                    ),
                  ] else if (widget.canCreateChannel && canEdit) ...[
                    const SizedBox(height: GraphiteSpacing.sectionGap),
                    GraphitePillPair(
                      ghostLabel: al.menuCreateChannel,
                      ghostIcon: Icons.add_circle_outline,
                      onGhost: () => Navigator.of(
                        context,
                      ).pop(const ServerEditResult.createChannel()),
                      primaryLabel: al.save,
                      onPrimary: hasName ? _submit : null,
                    ),
                  ] else if (canEdit) ...[
                    const SizedBox(height: GraphiteSpacing.sectionGap),
                    GraphitePillPair(
                      ghostLabel: al.cancel,
                      onGhost: () => Navigator.of(context).pop(),
                      primaryLabel: al.save,
                      onPrimary: hasName ? _submit : null,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
