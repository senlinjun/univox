import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/server.dart';
import '../models/ts_state.dart';
import '../models/user_settings.dart';
import '../services/ota_service.dart';
import '../services/recording_service.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';
import '../widgets/default_nickname_dialog.dart';
import '../widgets/server_form_dialog.dart';
import '../widgets/spotlight_tour.dart';
import 'server_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  final GlobalKey _addServerKey = GlobalKey();
  bool _guideChecked = false;
  bool _otaChecked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _maybeRunFirstLaunchFlow(),
    );
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _maybeAutoCheckUpdate(),
    );
    // Toast the outcome of a disconnect auto-save (the recording menu is
    // gone by then; this screen is where the user lands afterwards).
    RecordingService.instance.addListener(_onRecordingServiceChanged);
  }

  @override
  void dispose() {
    RecordingService.instance.removeListener(_onRecordingServiceChanged);
    super.dispose();
  }

  void _onRecordingServiceChanged() {
    final svc = RecordingService.instance;
    if (!mounted) return;
    if (svc.pendingAutoExportCount != null) {
      final count = svc.pendingAutoExportCount!;
      svc.pendingAutoExportCount = null;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).recordingAutoSaved(count)),
        ),
      );
    } else if (svc.pendingAutoExportError != null) {
      svc.pendingAutoExportError = null;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).recordingSaveFailed),
        ),
      );
    }
  }

  /// Sequential first-launch flow: ask for the default username first, then
  /// show the one-step "Add server" spotlight guide so the overlays never collide.
  Future<void> _maybeRunFirstLaunchFlow() async {
    if (_guideChecked) return;
    _guideChecked = true;
    await ref.read(userSettingsProvider.notifier).ensureLoaded();
    if (!mounted) return;
    final userSettings = ref.read(userSettingsProvider);
    if (!userSettings.hasPrompted && userSettings.defaultNickname.isEmpty) {
      final chosen = await showDefaultNicknameDialog(context);
      if (chosen != null && chosen.isNotEmpty) {
        await ref
            .read(userSettingsProvider.notifier)
            .setDefaultNickname(chosen);
      } else {
        await ref.read(userSettingsProvider.notifier).markPrompted();
      }
      if (!mounted) return;
    }
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('tour_home_shown') ?? false) return;
    await prefs.setBool('tour_home_shown', true);
    if (!mounted) return;
    await showSpotlightTour(context, [_homeStep()]);
  }

  /// Silent OTA check on launch (once per session, only if enabled).
  Future<void> _maybeAutoCheckUpdate() async {
    if (_otaChecked) return;
    _otaChecked = true;
    if (!OtaService.isSupported) return;
    final settings = OtaSettings();
    await settings.load();
    if (!settings.enabled || !mounted) return;
    final info = await OtaService.checkForUpdate(settings.source);
    if (info == null || !mounted) return;
    await showUpdateDialog(context, info);
  }

  Future<void> _showGuide() async {
    await showSpotlightTour(context, [_homeStep()]);
  }

  void _openSettings() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const SettingsScreen()));
  }

  TourStep _homeStep() {
    final al = AppLocalizations.of(context);
    return TourStep(
      title: al.guideAddTitle,
      description: al.guideAddDesc,
      targetKey: _addServerKey,
    );
  }

  @override
  Widget build(BuildContext context) {
    final serverState = ref.watch(serverListProvider);
    final userSettings = ref.watch(userSettingsProvider);
    final al = AppLocalizations.of(context);
    final servers = serverState.servers;

    return Scaffold(
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildNavBar(al),
          Expanded(
            child: serverState.loading
                ? const Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: GraphiteColors.ink,
                    ),
                  )
                : servers.isEmpty
                ? _buildCoverEmptyState(context, ref, al)
                : _buildServerThreadList(
                    context,
                    ref,
                    al,
                    servers,
                    userSettings.defaultNickname,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildNavBar(AppLocalizations al) {
    return GraphiteNavBar(
      title: '',
      showBack: false,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const GraphiteAsterisk(size: 15),
          const SizedBox(width: 8),
          Text('Univox', style: GraphiteType.navTitle()),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _NavIconAction(
            icon: Icons.help_outline_rounded,
            tooltip: al.guide,
            onPressed: _showGuide,
          ),
          const SizedBox(width: 4),
          _NavIconAction(
            key: _addServerKey,
            icon: Icons.add_rounded,
            tooltip: al.addServer,
            onPressed: () => _addOrEditServer(context, ref),
          ),
          const SizedBox(width: 4),
          _NavIconAction(
            icon: Icons.tune_rounded,
            tooltip: al.settings,
            onPressed: _openSettings,
          ),
        ],
      ),
    );
  }

  /// Screen 1-inspired cover layout when no servers are saved yet: centered
  /// hero headline on the 24pt drafting grid, quiet empty mark in the body,
  /// and the 50/50 Ghost + Teal CTA pair pinned above the bottom inset.
  Widget _buildCoverEmptyState(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations al,
  ) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: GraphiteSpacing.margin),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 36),
            GraphiteAccentHeading(
              leadingText: 'Univox ',
              accentText: al.voice,
              subtitle: 'TeamSpeak 3',
              fontSize: 40,
              accentSize: 44,
              centered: true,
            ),
            Expanded(
              child: GraphiteEmptyState(
                title: al.noServersAdded,
                subtitle: al.guideAddDesc,
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: GraphitePillPair(
                ghostLabel: al.settings,
                onGhost: _openSettings,
                primaryLabel: al.addServer,
                onPrimary: () => _addOrEditServer(context, ref),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Screen 2-inspired research-thread layout for saved bookmarks: light
  /// title with one italic serif accent and stacked `#1F1F1F` `14pt` modules
  /// separated by `12pt` gaps.
  Widget _buildServerThreadList(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations al,
    List<Server> servers,
    String defaultNickname,
  ) {
    final headerNick = defaultNickname.trim().isNotEmpty
        ? defaultNickname.trim()
        : servers.first.effectiveNickname(defaultNickname);
    return SafeArea(
      top: false,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(
          GraphiteSpacing.margin,
          20,
          GraphiteSpacing.margin,
          24,
        ),
        itemCount: servers.length + 1,
        separatorBuilder: (_, index) =>
            SizedBox(height: index == 0 ? 14 : GraphiteSpacing.moduleGap),
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                GraphiteAccentHeading(
                  leadingText: 'Univox ',
                  accentText: al.chatServer,
                  subtitle: '${servers.length} · $headerNick',
                  fontSize: 30,
                  accentSize: 34,
                ),
                const SizedBox(height: GraphiteSpacing.sectionGap),
                Row(
                  children: [
                    Text(al.chatServer, style: GraphiteType.sectionLabel()),
                    const Spacer(),
                    Text('${servers.length}', style: GraphiteType.monoIndex()),
                  ],
                ),
              ],
            );
          }
          final serverIndex = index - 1;
          return _buildServerModule(
            context,
            ref,
            al,
            servers[serverIndex],
            serverIndex,
            defaultNickname,
          );
        },
      ),
    );
  }

  Widget _buildServerModule(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations al,
    Server server,
    int index,
    String defaultNickname,
  ) {
    final idxLabel = (index + 1).toString().padLeft(2, '0');
    final displayNick = server.effectiveNickname(defaultNickname);
    final metaLine = server.channel != null && server.channel!.isNotEmpty
        ? '$displayNick · #${server.channel}'
        : displayNick;

    return GraphiteModule(
      onTap: () => _connectTo(context, ref, server),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  server.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GraphiteType.moduleHead(),
                ),
              ),
              const SizedBox(width: 8),
              Text(idxLabel, style: GraphiteType.monoIndex()),
              const SizedBox(width: 2),
              PopupMenuButton<String>(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: const Icon(
                  Icons.more_horiz_rounded,
                  size: 18,
                  color: GraphiteColors.secondary,
                ),
                onSelected: (action) {
                  switch (action) {
                    case 'edit':
                      _addOrEditServer(context, ref, existing: server);
                    case 'delete':
                      _deleteServer(context, ref, server);
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'edit', child: Text(al.edit)),
                  PopupMenuItem(value: 'delete', child: Text(al.delete)),
                ],
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            server.address,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: GraphiteType.meta(
              color: GraphiteColors.secondary,
              tabularDigits: true,
            ),
          ),
          const SizedBox(height: 14),
          const GraphiteHairline(),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  metaLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GraphiteType.meta(color: GraphiteColors.secondary),
                ),
              ),
              const SizedBox(width: 10),
              GraphiteChip.status(label: al.voice, dotTeal: index == 0),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _addOrEditServer(
    BuildContext context,
    WidgetRef ref, {
    Server? existing,
  }) async {
    final defaultNickname = ref.read(userSettingsProvider).defaultNickname;
    final result = await showDialog<Server>(
      context: context,
      builder: (_) => ServerFormDialog(
        existing: existing,
        defaultNickname: defaultNickname,
      ),
    );
    if (result == null) return;

    if (existing != null) {
      ref.read(serverListProvider.notifier).updateServer(result);
    } else {
      ref.read(serverListProvider.notifier).addServer(result);
    }
  }

  Future<void> _deleteServer(
    BuildContext context,
    WidgetRef ref,
    Server server,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final al = AppLocalizations.of(ctx);
        return AlertDialog(
          title: Text(al.deleteServerTitle),
          buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
          actionsOverflowButtonSpacing: 10,
          content: Text(al.deleteServerBody(server.name)),
          actions: [
            GraphitePillButton.compact(
              label: al.cancel,
              variant: GraphitePillVariant.ghost,
              onPressed: () => Navigator.pop(ctx, false),
            ),
            GraphitePillButton.compact(
              label: al.delete,
              variant: GraphitePillVariant.primary,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
        );
      },
    );
    if (confirmed != true) return;
    ref.read(serverListProvider.notifier).removeServer(server.id);
  }

  Future<void> _connectTo(
    BuildContext context,
    WidgetRef ref,
    Server server,
  ) async {
    final effectiveNick = server.effectiveNickname(
      ref.read(userSettingsProvider).defaultNickname,
    );
    final conn = ref.read(tsConnectionProvider.notifier);
    await conn.connect(
      address: server.connectAddress,
      nickname: effectiveNick,
      channel: server.channel,
      password: server.password,
      token: server.token,
      serverId: server.id,
      protocol: server.protocol,
    );

    if (context.mounted) {
      Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => const ServerScreen()))
          .then((error) {
            if (error is String && error.isNotEmpty && context.mounted) {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(error)));
            }
          });
    }
  }
}

class _NavIconAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  const _NavIconAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(GraphiteRadii.chip),
        child: SizedBox(
          width: 36,
          height: 36,
          child: Icon(icon, size: 19, color: GraphiteColors.ink),
        ),
      ),
    );
  }
}
