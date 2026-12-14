import 'package:flutter_riverpod/flutter_riverpod.dart';

/// State for the host's generic declarative plugin panel overlay/screen.
class PluginPanelState {
  final bool open;
  final int openGeneration;
  final String pluginId;
  final String pluginName;
  final Map<String, dynamic> spec;
  final String? pendingCopyText;
  final String? pendingOpenUrl;
  final String? lastPanelPluginId;

  const PluginPanelState({
    this.open = false,
    this.openGeneration = 0,
    this.pluginId = '',
    this.pluginName = '',
    this.spec = const <String, dynamic>{},
    this.pendingCopyText,
    this.pendingOpenUrl,
    this.lastPanelPluginId,
  });

  PluginPanelState copyWith({
    bool? open,
    int? openGeneration,
    String? pluginId,
    String? pluginName,
    Map<String, dynamic>? spec,
    Object? pendingCopyText = _sentinel,
    Object? pendingOpenUrl = _sentinel,
    Object? lastPanelPluginId = _sentinel,
  }) => PluginPanelState(
    open: open ?? this.open,
    openGeneration: openGeneration ?? this.openGeneration,
    pluginId: pluginId ?? this.pluginId,
    pluginName: pluginName ?? this.pluginName,
    spec: spec ?? this.spec,
    pendingCopyText: pendingCopyText == _sentinel
        ? this.pendingCopyText
        : pendingCopyText as String?,
    pendingOpenUrl: pendingOpenUrl == _sentinel
        ? this.pendingOpenUrl
        : pendingOpenUrl as String?,
    lastPanelPluginId: lastPanelPluginId == _sentinel
        ? this.lastPanelPluginId
        : lastPanelPluginId as String?,
  );
}

const _sentinel = Object();

final pluginPanelProvider =
    NotifierProvider<PluginPanelController, PluginPanelState>(
      PluginPanelController.new,
    );

class PluginPanelController extends Notifier<PluginPanelState> {
  @override
  PluginPanelState build() => const PluginPanelState();

  void handleUiEvent(Map<String, dynamic> event, {required String pluginName}) {
    final type = event['type'] as String? ?? '';
    final pluginId = event['plugin_id'] as String? ?? '';
    switch (type) {
      case 'ui_open_panel':
        final rawSpec = event['spec'];
        final spec = rawSpec is Map<String, dynamic>
            ? rawSpec
            : const <String, dynamic>{};
        state = state.copyWith(
          open: true,
          openGeneration: state.openGeneration + 1,
          pluginId: pluginId,
          pluginName: pluginName,
          spec: spec,
          lastPanelPluginId: pluginId,
        );
      case 'ui_update_panel':
        if (pluginId != state.pluginId) return;
        final rawSpec = event['spec'];
        if (rawSpec is Map<String, dynamic>) {
          state = state.copyWith(spec: rawSpec);
        }
      case 'ui_close_panel':
        if (pluginId == state.pluginId && state.open) {
          state = state.copyWith(open: false);
        }
      case 'ui_copy_text':
        final text = event['text'] as String?;
        if (text != null && text.isNotEmpty) {
          state = state.copyWith(pendingCopyText: text);
        }
      case 'ui_open_url':
        final url = event['url'] as String?;
        if (url != null && url.isNotEmpty) {
          state = state.copyWith(pendingOpenUrl: url);
        }
    }
  }

  void markClosed() {
    if (state.open) {
      state = state.copyWith(open: false);
    }
  }

  void clearPendingCopy() {
    if (state.pendingCopyText != null) {
      state = state.copyWith(pendingCopyText: null);
    }
  }

  void clearPendingOpenUrl() {
    if (state.pendingOpenUrl != null) {
      state = state.copyWith(pendingOpenUrl: null);
    }
  }
}
