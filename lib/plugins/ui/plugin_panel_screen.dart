import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/generated/app_localizations.dart';
import '../../models/rtmp_stream.dart';
import '../../services/rtmp_service.dart';
import '../plugin_manager.dart';
import 'plugin_icon_resolver.dart';
import 'plugin_panel_controller.dart';

/// Presents [PluginPanelScreen] adaptively as a centered dialog on wide desktop
/// screens or as a full-screen route on mobile.
Future<void> showPluginPanel(BuildContext context, {bool asDialog = false}) {
  if (asDialog) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: const Color(0xFF12122A),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 760),
        clipBehavior: Clip.antiAlias,
        child: const PluginPanelScreen(embeddedDialog: true),
      ),
    );
  }
  return Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const PluginPanelScreen()));
}

/// Generic declarative JSON UI renderer for third-party plugins.
class PluginPanelScreen extends ConsumerStatefulWidget {
  final bool embeddedDialog;
  final RtmpService? rtmpService;

  const PluginPanelScreen({
    super.key,
    this.embeddedDialog = false,
    this.rtmpService,
  });

  @override
  ConsumerState<PluginPanelScreen> createState() => _PluginPanelScreenState();
}

class _PluginPanelScreenState extends ConsumerState<PluginPanelScreen> {
  Timer? _uiPollTimer;
  final Map<String, TextEditingController> _textCtrls =
      <String, TextEditingController>{};
  final Map<String, String> _lastInitialValues = <String, String>{};
  String _activePluginId = '';
  PluginManagerNotifier? _pluginMgr;
  PluginPanelController? _panelCtrl;
  bool _poppingSelf = false;

  RtmpService get _rtmp => widget.rtmpService ?? RtmpService.instance;

  @override
  void initState() {
    super.initState();
    _activePluginId = ref.read(pluginPanelProvider).pluginId;
    _pluginMgr = ref.read(pluginManagerProvider.notifier);
    _panelCtrl = ref.read(pluginPanelProvider.notifier);
    _uiPollTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted) return;
      _pluginMgr?.pollPluginUiEvents();
    });
  }

  @override
  void dispose() {
    _uiPollTimer?.cancel();
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    _textCtrls.clear();
    _lastInitialValues.clear();
    final id = _activePluginId;
    final mgr = _pluginMgr;
    final panelCtrl = _panelCtrl;
    if (id.isNotEmpty && mgr != null && panelCtrl != null) {
      Future.microtask(() {
        try {
          panelCtrl.markClosed();
          mgr.invokeUiEvent(id, const {'event_type': 'panel_closed'});
        } catch (_) {}
      });
    }
    super.dispose();
  }

  TextEditingController _controllerFor(String id, String? initialValue) {
    final nextVal = initialValue ?? '';
    final existing = _textCtrls[id];
    if (existing != null) {
      if (_lastInitialValues[id] != nextVal) {
        _lastInitialValues[id] = nextVal;
        if (existing.text != nextVal) {
          existing.text = nextVal;
        }
      }
      return existing;
    }
    _lastInitialValues[id] = nextVal;
    final ctrl = TextEditingController(text: nextVal);
    _textCtrls[id] = ctrl;
    return ctrl;
  }

  void _emitEvent(Map<String, dynamic> event) {
    final pid = ref.read(pluginPanelProvider).pluginId;
    if (pid.isEmpty) return;
    ref.read(pluginManagerProvider.notifier).invokeUiEvent(pid, event);
  }

  Future<void> _handleCopy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final al = AppLocalizations.of(context);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(al.pluginCopiedText)));
  }

  Future<void> _handleOpenUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return;
    }
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && mounted) {
      await _handleCopy(rawUrl);
    }
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final panel = ref.watch(pluginPanelProvider);
    if (panel.pluginId.isNotEmpty) {
      _activePluginId = panel.pluginId;
    }

    ref.listen(pluginPanelProvider.select((s) => s.open), (prev, next) {
      if (prev == true && !next && mounted && !_poppingSelf) {
        _poppingSelf = true;
        Navigator.of(context).maybePop();
      }
    });

    ref.listen(pluginPanelProvider.select((s) => s.pendingCopyText), (_, next) {
      if (next == null || next.isEmpty) return;
      ref.read(pluginPanelProvider.notifier).clearPendingCopy();
      unawaited(_handleCopy(next));
    });

    ref.listen(pluginPanelProvider.select((s) => s.pendingOpenUrl), (_, next) {
      if (next == null || next.isEmpty) return;
      ref.read(pluginPanelProvider.notifier).clearPendingOpenUrl();
      unawaited(_handleOpenUrl(next));
    });

    final spec = panel.spec;
    final title =
        (spec['title'] as String?) ??
        (panel.pluginName.isNotEmpty ? panel.pluginName : al.pluginsTitle);
    final header = _asMap(spec['header']);
    final banner = _asMap(spec['banner']);
    final tabs = _asMap(spec['tabs']);
    final controls = _asMapList(spec['controls']);
    final items = _asMapList(spec['items']);
    final emptyText = spec['empty_text'] as String?;
    final loadMore = _asMap(spec['load_more']);
    final loading = spec['loading'] == true;
    final modal = _asMap(spec['modal']);
    final nowPlaying = _asMap(spec['now_playing']);

    final body = Column(
      children: [
        if (loading) const LinearProgressIndicator(minHeight: 2),
        if (header != null) _buildHeader(header),
        if (banner != null) _buildBanner(banner),
        if (tabs != null) _buildTabs(tabs),
        if (controls.isNotEmpty) _buildControls(controls),
        Expanded(
          child: items.isEmpty
              ? (emptyText != null && emptyText.isNotEmpty && !loading
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            emptyText,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                      )
                    : const SizedBox.shrink())
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                  itemCount: items.length + (loadMore != null ? 1 : 0),
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, idx) {
                    if (loadMore != null && idx == items.length) {
                      return _buildLoadMore(loadMore);
                    }
                    return _buildItemCard(items[idx]);
                  },
                ),
        ),
        if (nowPlaying != null) _buildNowPlaying(nowPlaying),
      ],
    );

    final content = Stack(
      children: [
        Scaffold(
          backgroundColor: const Color(0xFF12122A),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1A1A2E),
            automaticallyImplyLeading: !widget.embeddedDialog,
            title: Text(
              title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            actions: [
              if (widget.embeddedDialog)
                IconButton(
                  tooltip: al.pluginPanelClose,
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
            ],
          ),
          body: SafeArea(child: body),
        ),
        if (modal != null) _buildModalOverlay(modal),
      ],
    );

    return content;
  }

  Widget _buildHeader(Map<String, dynamic> header) {
    final avatarUrl = header['avatar_url'] as String?;
    final avatarHeaders = _asStringMap(header['avatar_headers']);
    final title = header['title'] as String? ?? '';
    final subtitle = header['subtitle'] as String? ?? '';
    final badge = header['badge'] as String?;
    final actions = _asMapList(header['actions']);

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1A2E),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF2A2A4A)),
      ),
      child: Row(
        children: [
          if (avatarUrl != null && avatarUrl.isNotEmpty) ...[
            ClipOval(
              child: Image.network(
                avatarUrl,
                headers: avatarHeaders,
                width: 36,
                height: 36,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const CircleAvatar(
                  radius: 18,
                  backgroundColor: Color(0xFF2A2A4A),
                  child: Icon(Icons.person, size: 18, color: Colors.white70),
                ),
              ),
            ),
            const SizedBox(width: 10),
          ] else ...[
            const CircleAvatar(
              radius: 18,
              backgroundColor: Color(0xFF2A2A4A),
              child: Icon(
                Icons.person_outline,
                size: 18,
                color: Colors.white70,
              ),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (badge != null && badge.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.pinkAccent.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: Colors.pinkAccent.withValues(alpha: 0.5),
                          ),
                        ),
                        child: Text(
                          badge,
                          style: const TextStyle(
                            color: Colors.pinkAccent,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white60, fontSize: 12),
                  ),
              ],
            ),
          ),
          for (final act in actions) _buildActionButton(act),
        ],
      ),
    );
  }

  Widget _buildBanner(Map<String, dynamic> banner) {
    final level = banner['level'] as String? ?? 'info';
    final text = banner['text'] as String? ?? '';
    final action = _asMap(banner['action']);
    final color = switch (level) {
      'error' => Colors.redAccent,
      'warn' => Colors.orangeAccent,
      'success' => Colors.greenAccent,
      _ => Colors.blueAccent,
    };

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(text, style: TextStyle(color: color, fontSize: 12.5)),
          ),
          if (action != null)
            TextButton(
              onPressed: () => _emitEvent({
                'event_type': 'click',
                'id': action['id'] as String? ?? '',
              }),
              child: Text(action['label'] as String? ?? ''),
            ),
        ],
      ),
    );
  }

  Widget _buildTabs(Map<String, dynamic> tabs) {
    final active = tabs['active'] as String? ?? '';
    final items = _asMapList(tabs['items']);
    if (items.isEmpty) return const SizedBox.shrink();

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Row(
        children: [
          for (final tab in items) ...[
            ChoiceChip(
              label: Text(tab['label'] as String? ?? ''),
              selected: (tab['id'] as String? ?? '') == active,
              selectedColor: Colors.blueAccent.withValues(alpha: 0.3),
              backgroundColor: const Color(0xFF1A1A2E),
              labelStyle: TextStyle(
                color: (tab['id'] as String? ?? '') == active
                    ? Colors.white
                    : Colors.white70,
                fontSize: 13,
              ),
              onSelected: (_) => _emitEvent({
                'event_type': 'tab_change',
                'id': tab['id'] as String? ?? '',
              }),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildControls(List<Map<String, dynamic>> controls) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final ctrl in controls) ...[
            _buildSingleControl(ctrl),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildSingleControl(Map<String, dynamic> ctrl) {
    final type = ctrl['type'] as String? ?? '';
    final id = ctrl['id'] as String? ?? '';

    switch (type) {
      case 'search_bar':
        final placeholder = ctrl['placeholder'] as String? ?? '';
        final submitLabel = ctrl['submit_label'] as String? ?? '';
        final textCtrl = _controllerFor(id, ctrl['value'] as String?);
        return Row(
          children: [
            Expanded(
              child: TextField(
                controller: textCtrl,
                style: const TextStyle(color: Colors.white, fontSize: 13.5),
                decoration: InputDecoration(
                  hintText: placeholder,
                  hintStyle: const TextStyle(color: Colors.white38),
                  prefixIcon: const Icon(
                    Icons.search,
                    size: 18,
                    color: Colors.white54,
                  ),
                  filled: true,
                  fillColor: const Color(0xFF1A1A2E),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: Color(0xFF2A2A4A)),
                  ),
                ),
                onSubmitted: (val) => _emitEvent({
                  'event_type': 'submit',
                  'id': id,
                  'value': val,
                }),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () => _emitEvent({
                'event_type': 'submit',
                'id': id,
                'value': textCtrl.text,
              }),
              child: Text(submitLabel.isNotEmpty ? submitLabel : 'Go'),
            ),
          ],
        );

      case 'text_input':
        final label = ctrl['label'] as String? ?? '';
        final placeholder = ctrl['placeholder'] as String? ?? '';
        final submitLabel = ctrl['submit_label'] as String?;
        final multiline = ctrl['multiline'] == true;
        final obscure = ctrl['obscure'] == true;
        final textCtrl = _controllerFor(id, ctrl['value'] as String?);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: textCtrl,
              maxLines: multiline ? 4 : 1,
              obscureText: obscure && !multiline,
              style: const TextStyle(color: Colors.white, fontSize: 13.5),
              decoration: InputDecoration(
                labelText: label.isNotEmpty ? label : null,
                hintText: placeholder,
                hintStyle: const TextStyle(color: Colors.white38),
                filled: true,
                fillColor: const Color(0xFF16213E),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFF2A2A4A)),
                ),
              ),
              onChanged: submitLabel == null
                  ? (val) => _emitEvent({
                      'event_type': 'change',
                      'id': id,
                      'value': val,
                    })
                  : null,
              onSubmitted: submitLabel != null
                  ? (val) => _emitEvent({
                      'event_type': 'submit',
                      'id': id,
                      'value': val,
                    })
                  : null,
            ),
            if (submitLabel != null && submitLabel.isNotEmpty) ...[
              const SizedBox(height: 8),
              FilledButton(
                onPressed: () => _emitEvent({
                  'event_type': 'submit',
                  'id': id,
                  'value': textCtrl.text,
                }),
                child: Text(submitLabel),
              ),
            ],
          ],
        );

      case 'select':
        final label = ctrl['label'] as String? ?? '';
        final current = ctrl['value'] as String? ?? '';
        final options = _asMapList(ctrl['options']);
        if (options.isEmpty) return const SizedBox.shrink();
        final validValue = options.any((o) => o['value'] == current)
            ? current
            : (options.first['value'] as String? ?? '');
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF1A1A2E),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0xFF2A2A4A)),
          ),
          child: Row(
            children: [
              if (label.isNotEmpty) ...[
                Text(
                  label,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: validValue,
                    dropdownColor: const Color(0xFF1A1A2E),
                    style: const TextStyle(color: Colors.white, fontSize: 13.5),
                    items: [
                      for (final opt in options)
                        DropdownMenuItem<String>(
                          value: opt['value'] as String? ?? '',
                          child: Text(
                            opt['label'] as String? ?? '',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        _emitEvent({
                          'event_type': 'change',
                          'id': id,
                          'value': v,
                        });
                      }
                    },
                  ),
                ),
              ),
            ],
          ),
        );

      case 'chips':
        final label = ctrl['label'] as String? ?? '';
        final current = ctrl['value'] as String? ?? '';
        final options = _asMapList(ctrl['options']);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (label.isNotEmpty) ...[
              Text(
                label,
                style: const TextStyle(color: Colors.white70, fontSize: 12.5),
              ),
              const SizedBox(height: 6),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final opt in options)
                  ChoiceChip(
                    label: Text(opt['label'] as String? ?? ''),
                    selected: (opt['value'] as String? ?? '') == current,
                    selectedColor: Colors.blueAccent.withValues(alpha: 0.3),
                    backgroundColor: const Color(0xFF16213E),
                    labelStyle: TextStyle(
                      color: (opt['value'] as String? ?? '') == current
                          ? Colors.white
                          : Colors.white70,
                      fontSize: 12.5,
                    ),
                    onSelected: (_) => _emitEvent({
                      'event_type': 'change',
                      'id': id,
                      'value': opt['value'] as String? ?? '',
                    }),
                  ),
              ],
            ),
          ],
        );

      case 'switch':
        final label = ctrl['label'] as String? ?? '';
        final subtitle = ctrl['subtitle'] as String?;
        final value = ctrl['value'] == true;
        return SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: value,
          title: Text(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 13.5),
          ),
          subtitle: subtitle != null && subtitle.isNotEmpty
              ? Text(
                  subtitle,
                  style: const TextStyle(color: Colors.white54, fontSize: 12),
                )
              : null,
          onChanged: (v) =>
              _emitEvent({'event_type': 'change', 'id': id, 'value': v}),
        );

      case 'qr_code':
        final data = ctrl['data'] as String? ?? '';
        final status = ctrl['status'] as String? ?? '';
        final caption = ctrl['caption'] as String? ?? '';
        final actions = _asMapList(ctrl['actions']);
        return Column(
          children: [
            if (data.isNotEmpty)
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: QrImageView(
                  data: data,
                  version: QrVersions.auto,
                  size: 196,
                ),
              )
            else
              const SizedBox(
                height: 196,
                child: Center(child: CircularProgressIndicator()),
              ),
            if (status.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                status,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.blueAccent,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
            if (caption.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                caption,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ],
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [for (final a in actions) _buildActionButton(a)],
              ),
            ],
          ],
        );

      case 'button_row':
        final buttons = _asMapList(ctrl['buttons']);
        return Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [for (final b in buttons) _buildActionButton(b)],
        );

      case 'text':
        final text = ctrl['text'] as String? ?? '';
        final muted = ctrl['muted'] == true;
        return Text(
          text,
          style: TextStyle(
            color: muted ? Colors.white60 : Colors.white,
            fontSize: muted ? 12.5 : 13.5,
          ),
        );

      default:
        return const SizedBox.shrink();
    }
  }

  Widget _buildActionButton(Map<String, dynamic> act) {
    final id = act['id'] as String? ?? '';
    final label = act['label'] as String? ?? '';
    final iconName = act['icon'] as String?;
    final style = act['style'] as String? ?? 'outlined';
    final isActive = act['active'] == true;

    void onTap() => _emitEvent({'event_type': 'click', 'id': id});

    if (label.isEmpty && iconName != null) {
      return IconButton(
        tooltip: act['tooltip'] as String? ?? id,
        icon: Icon(resolvePluginIcon(iconName), size: 20),
        color: style == 'danger'
            ? Colors.redAccent
            : (isActive ? Colors.blueAccent : Colors.white70),
        onPressed: onTap,
      );
    }
    if (style == 'filled') {
      return FilledButton.icon(
        onPressed: onTap,
        icon: iconName != null
            ? Icon(resolvePluginIcon(iconName), size: 16)
            : const SizedBox.shrink(),
        label: Text(label),
      );
    }
    if (style == 'danger') {
      return TextButton.icon(
        onPressed: onTap,
        icon: iconName != null
            ? Icon(
                resolvePluginIcon(iconName),
                size: 16,
                color: Colors.redAccent,
              )
            : const SizedBox.shrink(),
        label: Text(label, style: const TextStyle(color: Colors.redAccent)),
      );
    }
    if (iconName != null) {
      return OutlinedButton.icon(
        onPressed: onTap,
        icon: Icon(resolvePluginIcon(iconName), size: 16),
        label: Text(label),
      );
    }
    return OutlinedButton(onPressed: onTap, child: Text(label));
  }

  Widget _buildItemCard(Map<String, dynamic> item) {
    final id = item['id'] as String? ?? '';
    final title = item['title'] as String? ?? '';
    final subtitle = item['subtitle'] as String? ?? '';
    final meta = item['meta'] as String? ?? '';
    final thumbUrl = item['thumbnail_url'] as String?;
    final thumbHeaders = _asStringMap(item['thumbnail_headers']);
    final badge = item['badge'] as String?;
    final active = item['active'] == true;
    final trailing = _asMap(item['trailing_action']);

    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _emitEvent({'event_type': 'item_tap', 'id': id}),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: active
              ? Colors.blueAccent.withValues(alpha: 0.16)
              : const Color(0xFF1A1A2E),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active ? Colors.blueAccent : const Color(0xFF2A2A4A),
          ),
        ),
        child: Row(
          children: [
            if (thumbUrl != null && thumbUrl.isNotEmpty) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Image.network(
                  thumbUrl,
                  headers: thumbHeaders,
                  width: 96,
                  height: 54,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => Container(
                    width: 96,
                    height: 54,
                    color: const Color(0xFF16213E),
                    child: const Icon(
                      Icons.ondemand_video,
                      color: Colors.white38,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (subtitle.isNotEmpty || meta.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        if (subtitle.isNotEmpty)
                          Flexible(
                            child: Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white60,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        if (subtitle.isNotEmpty && meta.isNotEmpty)
                          const Text(
                            ' · ',
                            style: TextStyle(
                              color: Colors.white38,
                              fontSize: 12,
                            ),
                          ),
                        if (meta.isNotEmpty)
                          Text(
                            meta,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11.5,
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            if (badge != null && badge.isNotEmpty) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFF16213E),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFF2A2A4A)),
                ),
                child: Text(
                  badge,
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ),
            ],
            if (trailing != null)
              IconButton(
                tooltip: trailing['label'] as String? ?? '',
                icon: Icon(
                  resolvePluginIcon(
                    trailing['icon'] as String? ?? 'play_arrow',
                  ),
                  size: 20,
                  color: Colors.blueAccent,
                ),
                onPressed: () => _emitEvent({
                  'event_type': 'item_action',
                  'id': id,
                  'action_id': trailing['id'] as String? ?? '',
                }),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadMore(Map<String, dynamic> loadMore) {
    final id = loadMore['id'] as String? ?? 'load_more';
    final label = loadMore['label'] as String? ?? 'Load more';
    final loading = loadMore['loading'] == true;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Center(
        child: OutlinedButton(
          onPressed: loading
              ? null
              : () => _emitEvent({'event_type': 'click', 'id': id}),
          child: loading
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(label),
        ),
      ),
    );
  }

  Widget _buildNowPlaying(Map<String, dynamic> nowPlaying) {
    final title = nowPlaying['title'] as String? ?? '';
    final subtitle = nowPlaying['subtitle'] as String? ?? '';
    final badge = nowPlaying['badge'] as String?;
    final syncRtmp = nowPlaying['sync_rtmp_progress'] == true;
    final actions = _asMapList(nowPlaying['actions']);

    return ListenableBuilder(
      listenable: _rtmp,
      builder: (context, _) {
        final push = _rtmp.pushStatus;
        final elapsedMs = syncRtmp && push.active
            ? push.elapsedMs
            : (nowPlaying['elapsed_ms'] as num?)?.toInt() ?? 0;
        final durationMs = syncRtmp && push.active && push.durationMs > 0
            ? push.durationMs
            : (nowPlaying['duration_ms'] as num?)?.toInt() ?? 0;
        final progress = durationMs > 0
            ? (elapsedMs / durationMs).clamp(0.0, 1.0)
            : null;

        return Container(
          decoration: const BoxDecoration(
            color: Color(0xFF1A1A2E),
            border: Border(top: BorderSide(color: Color(0xFF2A2A4A))),
          ),
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.sensors_rounded,
                    size: 16,
                    color: Colors.redAccent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (badge != null && badge.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Text(
                                badge,
                                style: const TextStyle(
                                  color: Colors.blueAccent,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          durationMs > 0
                              ? '${formatRtmpElapsed(Duration(milliseconds: elapsedMs))} / ${formatRtmpElapsed(Duration(milliseconds: durationMs))}${subtitle.isNotEmpty ? ' · $subtitle' : ''}'
                              : subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (final act in actions) _buildActionButton(act),
                ],
              ),
              if (progress != null) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: progress,
                  minHeight: 3,
                  backgroundColor: const Color(0xFF2A2A4A),
                  color: Colors.blueAccent,
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildModalOverlay(Map<String, dynamic> modal) {
    final title = modal['title'] as String? ?? '';
    final closeId = modal['close_id'] as String? ?? 'close_modal';
    final banner = _asMap(modal['banner']);
    final loading = modal['loading'] == true;
    final controls = _asMapList(modal['controls']);
    final items = _asMapList(modal['items']);

    return Positioned.fill(
      child: Material(
        color: Colors.black.withValues(alpha: 0.65),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460, maxHeight: 620),
            child: Container(
              margin: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A2E),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFF2A2A4A)),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 8, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, color: Colors.white70),
                          onPressed: () => _emitEvent({
                            'event_type': 'click',
                            'id': closeId,
                          }),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Color(0xFF2A2A4A)),
                  if (loading) const LinearProgressIndicator(minHeight: 2),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (banner != null) ...[
                            _buildBanner(banner),
                            const SizedBox(height: 10),
                          ],
                          if (controls.isNotEmpty) _buildControls(controls),
                          for (final item in items) ...[
                            _buildItemCard(item),
                            const SizedBox(height: 8),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Map<String, dynamic>? _asMap(Object? raw) =>
    raw is Map<String, dynamic> ? raw : null;

List<Map<String, dynamic>> _asMapList(Object? raw) => raw is List
    ? raw.whereType<Map<String, dynamic>>().toList()
    : const <Map<String, dynamic>>[];

Map<String, String>? _asStringMap(Object? raw) {
  if (raw is! Map) return null;
  final out = <String, String>{};
  for (final e in raw.entries) {
    if (e.key is String && e.value is String) {
      out[e.key as String] = e.value as String;
    }
  }
  return out.isEmpty ? null : out;
}
