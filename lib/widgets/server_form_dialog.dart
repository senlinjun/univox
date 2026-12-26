import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';

import 'package:uuid/uuid.dart';

import '../models/server.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

class ServerFormDialog extends StatefulWidget {
  final Server? existing;
  final String defaultNickname;

  const ServerFormDialog({super.key, this.existing, this.defaultNickname = ''});

  @override
  State<ServerFormDialog> createState() => _ServerFormDialogState();
}

class _ServerFormDialogState extends State<ServerFormDialog> {
  late TextEditingController _nameCtrl;
  late TextEditingController _addressCtrl;
  late TextEditingController _nicknameCtrl;
  late TextEditingController _channelCtrl;
  late TextEditingController _passwordCtrl;
  late TextEditingController _tokenCtrl;

  late TextEditingController _voicePortCtrl;
  late TextEditingController _serverQueryPortCtrl;
  late TextEditingController _fileTransferPortCtrl;
  late TextEditingController _serverQuerySshPortCtrl;
  late TextEditingController _portsHeaderCtrl;

  bool _portsExpanded = false;
  String? _portError;
  late ServerProtocol _protocol;

  @override
  void initState() {
    super.initState();
    final s = widget.existing;
    _protocol = s?.protocol ?? ServerProtocol.auto;
    _nameCtrl = TextEditingController(text: s?.name ?? '');
    _addressCtrl = TextEditingController(text: s?.address ?? '');
    _nicknameCtrl = TextEditingController(text: s?.nickname ?? '');
    _channelCtrl = TextEditingController(text: s?.channel ?? '');
    _passwordCtrl = TextEditingController(text: s?.password ?? '');
    _tokenCtrl = TextEditingController(text: s?.token ?? '');
    _voicePortCtrl = TextEditingController(
      text: s?.voicePort?.toString() ?? '',
    );
    _serverQueryPortCtrl = TextEditingController(
      text: s?.serverQueryPort?.toString() ?? '',
    );
    _fileTransferPortCtrl = TextEditingController(
      text: s?.fileTransferPort?.toString() ?? '',
    );
    _serverQuerySshPortCtrl = TextEditingController(
      text: s?.serverQuerySshPort?.toString() ?? '',
    );
    _portsHeaderCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _addressCtrl.dispose();
    _nicknameCtrl.dispose();
    _channelCtrl.dispose();
    _passwordCtrl.dispose();
    _tokenCtrl.dispose();
    _voicePortCtrl.dispose();
    _serverQueryPortCtrl.dispose();
    _fileTransferPortCtrl.dispose();
    _serverQuerySshPortCtrl.dispose();
    _portsHeaderCtrl.dispose();
    super.dispose();
  }

  int? _parsePort(TextEditingController ctrl) {
    final text = ctrl.text.trim();
    if (text.isEmpty) return null;
    final value = int.tryParse(text);
    if (value == null || value < 1 || value > 65535) {
      throw const FormatException('invalid port');
    }
    return value;
  }

  void _submit() {
    final address = _addressCtrl.text.trim();
    if (address.isEmpty) return;

    int? voicePort;
    int? serverQueryPort;
    int? fileTransferPort;
    int? serverQuerySshPort;
    try {
      voicePort = _parsePort(_voicePortCtrl);
      serverQueryPort = _parsePort(_serverQueryPortCtrl);
      fileTransferPort = _parsePort(_fileTransferPortCtrl);
      serverQuerySshPort = _parsePort(_serverQuerySshPortCtrl);
    } on FormatException {
      setState(() {
        _portsExpanded = true;
        _portError = AppLocalizations.of(context).invalidPort;
      });
      return;
    }
    setState(() => _portError = null);

    final server = Server(
      id: widget.existing?.id ?? const Uuid().v4(),
      name: _nameCtrl.text.trim().isEmpty ? address : _nameCtrl.text.trim(),
      address: address,
      nickname: _nicknameCtrl.text.trim(),
      channel: _channelCtrl.text.trim().isEmpty
          ? null
          : _channelCtrl.text.trim(),
      password: _passwordCtrl.text.trim().isEmpty
          ? null
          : _passwordCtrl.text.trim(),
      token: _tokenCtrl.text.trim().isEmpty ? null : _tokenCtrl.text.trim(),
      voicePort: voicePort,
      serverQueryPort: serverQueryPort,
      fileTransferPort: fileTransferPort,
      serverQuerySshPort: serverQuerySshPort,
      protocol: _protocol,
    );

    Navigator.of(context).pop(server);
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final trimmedDefault = widget.defaultNickname.trim();
    final nicknameHint = trimmedDefault.isNotEmpty
        ? al.nicknameOptionalWithDefault(trimmedDefault)
        : al.nicknameOptional;
    return AlertDialog(
      title: Text(
        widget.existing != null ? al.editServerTitle : al.addServerTitle,
      ),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _field(_nameCtrl, al.serverName, Icons.label_outline),
            const SizedBox(height: 12),
            _field(_addressCtrl, al.addressHint, Icons.dns_outlined),
            const SizedBox(height: 12),
            _buildProtocolSelector(al),
            const SizedBox(height: 12),
            _buildPortsSection(al),
            const SizedBox(height: 12),
            _field(_nicknameCtrl, nicknameHint, Icons.person_outline),
            const SizedBox(height: 12),
            _field(_channelCtrl, al.channelOptional, Icons.tag),
            const SizedBox(height: 12),
            _field(
              _passwordCtrl,
              al.passwordOptional,
              Icons.lock_outline,
              obscure: true,
            ),
            const SizedBox(height: 12),
            _field(_tokenCtrl, al.tokenOptional, Icons.vpn_key_outlined),
          ],
        ),
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.cancel,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.save,
          variant: GraphitePillVariant.primary,
          onPressed: _submit,
        ),
      ],
    );
  }

  Widget _buildPortsSection(AppLocalizations al) {
    return Column(
      children: [
        _field(
          _portsHeaderCtrl,
          al.ports,
          Icons.lan_outlined,
          readOnly: true,
          suffixIcon: Icon(
            _portsExpanded ? Icons.expand_less : Icons.expand_more,
            color: GraphiteColors.secondary,
          ),
          onTap: () => setState(() {
            _portsExpanded = !_portsExpanded;
            _portError = null;
          }),
        ),
        if (_portsExpanded) ...[
          const SizedBox(height: 12),
          _field(
            _voicePortCtrl,
            '${al.voicePort} (${ServerPorts.voice})',
            Icons.mic_none,
            number: true,
          ),
          const SizedBox(height: 12),
          _field(
            _serverQueryPortCtrl,
            '${al.serverQueryPort} (${ServerPorts.serverQuery})',
            Icons.tune,
            number: true,
          ),
          const SizedBox(height: 12),
          _field(
            _fileTransferPortCtrl,
            '${al.fileTransferPort} (${ServerPorts.fileTransfer})',
            Icons.folder_open_outlined,
            number: true,
          ),
          const SizedBox(height: 12),
          _field(
            _serverQuerySshPortCtrl,
            '${al.serverQuerySshPort} (${ServerPorts.serverQuerySsh})',
            Icons.terminal,
            number: true,
          ),
          if (_portError != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _portError!,
                style: GraphiteType.meta(
                  color: GraphiteColors.ink,
                  fontSize: 12.5,
                ),
              ),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildProtocolSelector(AppLocalizations al) {
    final options = <(ServerProtocol, String)>[
      (ServerProtocol.ts3, al.protocolTs3),
      (ServerProtocol.voxcore, al.protocolVoxCore),
      (ServerProtocol.auto, al.protocolAuto),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          al.serverProtocol,
          style: GraphiteType.meta(
            color: GraphiteColors.secondary,
            fontSize: 12,
          ),
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: GraphiteColors.canvas,
            borderRadius: BorderRadius.circular(GraphiteRadii.chip),
            border: Border.all(color: GraphiteColors.outline),
          ),
          child: Row(
            children: [
              for (final (proto, label) in options)
                Expanded(
                  child: GestureDetector(
                    onTap: () => setState(() => _protocol = proto),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 140),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: _protocol == proto
                            ? GraphiteColors.chip
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(
                          GraphiteRadii.chip - 2,
                        ),
                        border: _protocol == proto
                            ? Border.all(color: GraphiteColors.outline)
                            : null,
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: GraphiteType.meta(
                          color: _protocol == proto
                              ? GraphiteColors.ink
                              : GraphiteColors.secondary,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _field(
    TextEditingController ctrl,
    String hint,
    IconData icon, {
    bool obscure = false,
    bool number = false,
    bool readOnly = false,
    Widget? suffixIcon,
    VoidCallback? onTap,
  }) {
    return TextField(
      controller: ctrl,
      obscureText: obscure,
      readOnly: readOnly,
      onTap: onTap,
      keyboardType: number ? TextInputType.number : null,
      style: GraphiteType.body(color: GraphiteColors.ink, fontSize: 14.5),
      decoration: InputDecoration(
        hintText: hint,
        hintMaxLines: 1,
        hintStyle: GraphiteType.meta(
          color: GraphiteColors.secondary,
          fontSize: 13.5,
        ),
        prefixIcon: Icon(icon, color: GraphiteColors.secondary, size: 18),
        suffixIcon: suffixIcon,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
      ),
    );
  }
}
