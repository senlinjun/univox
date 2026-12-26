import 'dart:io' show Platform;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/app_locale.dart';
import '../models/background_settings.dart';
import '../models/notification_settings.dart';
import '../models/recording_settings.dart';
import '../models/ts_state.dart';
import '../models/user_settings.dart';
import '../models/vad_settings.dart';
import '../models/window_settings.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/ui/plugin_detail_screen.dart';
import '../plugins/ui/plugin_manager_screen.dart';
import '../services/audio_service.dart';
import '../services/background_service.dart';
import '../services/foreground_service.dart';
import '../services/mic_error.dart';
import '../services/ota_service.dart';
import '../services/sfx_pack_service.dart';
import '../services/ts_ffi.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';
import '../widgets/voice_settings_panel.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  static const _languageOptions = ['system', 'en', 'zh'];
  static const _githubUrl = 'https://github.com/senlinjun/Univox';

  final OtaSettings _ota = OtaSettings();
  bool _otaLoaded = false;
  String _languageCode = 'system';
  String _version = '';

  AudioService? _testAudio;
  bool _micTest = false;
  // Raw native mic error from the current/last test run (null = healthy).
  String? _testError;
  List<SfxPack> _sfxPacks = [];
  String? _activeSfxPack;
  String? _bgName;

  // Audio device picker (desktop only; '' = system default).
  List<Map<String, dynamic>> _outputDevices = [];
  List<Map<String, dynamic>> _inputDevices = [];
  String _outputDevice = '';
  String _inputDevice = '';

  late final TextEditingController _defaultNicknameCtrl =
      TextEditingController();
  bool _nicknameCtrlSeeded = false;

  @override
  void initState() {
    super.initState();
    _ota.load().then((_) {
      if (mounted) setState(() => _otaLoaded = true);
    });
    PackageInfo.fromPlatform().then((info) {
      if (mounted) setState(() => _version = info.version);
    });
    _loadLanguage();
    _loadSfxPacks();
    _loadBgName();
    ref.read(tsConnectionProvider.notifier).loadVoiceSettings();
    if (!Platform.isAndroid) _loadAudioDevices();
  }

  /// Restores the persisted device choice and fetches the device list.
  /// The Rust-side selection is (re)applied here so a choice made in an
  /// earlier session takes effect before the first connect.
  Future<void> _loadAudioDevices() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final out = prefs.getString('audio_output_device') ?? '';
      final inp = prefs.getString('audio_input_device') ?? '';
      TsNative.setAudioOutputDevice(out);
      TsNative.setAudioInputDevice(inp);
      final devs = TsNative.getAudioDevices();
      if (!mounted) return;
      setState(() {
        _outputDevice = out;
        _inputDevice = inp;
        _outputDevices = (devs['outputs'] as List? ?? const [])
            .cast<Map<String, dynamic>>();
        _inputDevices = (devs['inputs'] as List? ?? const [])
            .cast<Map<String, dynamic>>();
      });
    } catch (e) {
      debugPrint('SettingsScreen: audio device load failed: $e');
    }
  }

  Future<void> _onOutputDeviceChanged(String value) async {
    setState(() => _outputDevice = value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('audio_output_device', value);
    TsNative.setAudioOutputDevice(value);
  }

  Future<void> _onInputDeviceChanged(String value) async {
    setState(() => _inputDevice = value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('audio_input_device', value);
    TsNative.setAudioInputDevice(value);
  }

  Widget _deviceDropdown(
    String label,
    String current,
    List<Map<String, dynamic>> devices,
    ValueChanged<String> onChanged,
  ) {
    final al = AppLocalizations.of(context);
    final items = <DropdownMenuItem<String>>[
      DropdownMenuItem(value: '', child: Text(al.audioSystemDefault)),
      // `name` is the selection/persistence key (an ALSA PCM name on Linux);
      // `label` is the display name (card longname there, cpal's friendly
      // name elsewhere — falls back to `name` when absent).
      for (final d in devices)
        DropdownMenuItem(
          value: d['name'] as String,
          child: Text(
            (d['label'] as String?) ?? (d['name'] as String),
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];
    return Row(
      children: [
        SizedBox(
          width: 110,
          child: Text(
            label,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
        ),
        Expanded(
          child: DropdownButton<String>(
            value: current,
            isExpanded: true,
            underline: const SizedBox.shrink(),
            dropdownColor: GraphiteColors.module,
            style: GraphiteType.rowLabel(color: GraphiteColors.ink),
            items: items,
            onChanged: (v) => onChanged(v ?? ''),
          ),
        ),
      ],
    );
  }

  Future<void> _loadLanguage() async {
    final prefs = await SharedPreferences.getInstance();
    final code = prefs.getString('locale') ?? 'system';
    if (mounted) setState(() => _languageCode = code);
  }

  String _languageLabel(BuildContext context, String code) {
    final al = AppLocalizations.of(context);
    return switch (code) {
      'en' => al.languageEnglish,
      'zh' => al.languageChinese,
      _ => al.languageSystem,
    };
  }

  String _closeActionLabel(BuildContext context, WindowCloseAction action) {
    final al = AppLocalizations.of(context);
    return switch (action) {
      WindowCloseAction.ask => al.closeActionAsk,
      WindowCloseAction.hide => al.closeActionHide,
      WindowCloseAction.exit => al.closeActionExit,
    };
  }

  @override
  void dispose() {
    _defaultNicknameCtrl.dispose();
    _testAudio?.disableMic();
    _testAudio?.stop();
    _testAudio = null;
    super.dispose();
  }

  Future<void> _toggleMicTest() async {
    if (_micTest) {
      _testAudio?.disableMic();
      _testAudio?.stop();
      _testAudio = null;
      setState(() {
        _micTest = false;
        _testError = null;
      });
      return;
    }
    final a = AudioService();
    // Native capture failures (start or a stream dying mid-test). The level
    // itself is shown by the panel via the native pipeline's status — no
    // local RMS tracking needed.
    a.onMicError = (raw) {
      if (mounted) setState(() => _testError = raw);
    };
    final started = await a.start();
    final granted = started ? await a.enableMic() : false;
    if (!granted) {
      a.stop();
      if (mounted) {
        final raw = _testError;
        final al = AppLocalizations.of(context);
        // The generic "permission denied" text is often wrong on desktop —
        // show the localized Windows-privacy hint or the raw native error.
        final text =
            raw != null && classifyMicError(raw) == MicErrorKind.privacy
            ? al.micPrivacyHint
            : (raw ?? al.micPermissionDenied);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(text)));
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _testAudio = a;
      _micTest = true;
    });
  }

  Future<void> _checkNow() async {
    if (!OtaService.isSupported) return;
    final source = _ota.source;
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(AppLocalizations.of(context).checkingForUpdates),
        duration: const Duration(seconds: 2),
      ),
    );
    final info = await OtaService.checkForUpdate(source);
    if (!mounted) return;
    if (info == null) {
      messenger.showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).noUpdateAvailable)),
      );
    } else {
      await showUpdateDialog(context, info);
    }
  }

  /// Opens the project repository via the platform's external browser/app.
  Future<void> _openGitHub() async {
    final messenger = ScaffoldMessenger.of(context);
    final failed = AppLocalizations.of(context).openLinkFailed;
    try {
      final launched = await launchUrl(
        Uri.parse(_githubUrl),
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        messenger.showSnackBar(SnackBar(content: Text(failed)));
      }
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(failed)));
    }
  }

  Future<void> _loadSfxPacks() async {
    final packs = await SfxPackService.loadPacks();
    final active = await SfxPackService.activePackId();
    if (mounted) {
      setState(() {
        _sfxPacks = packs;
        _activeSfxPack = active;
      });
    }
  }

  Future<void> _importSfxPack() async {
    final al = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    SfxPack? pack;
    try {
      pack = await SfxPackService.importZip();
    } on SfxPackImportException catch (e) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            e.error == SfxPackImportError.invalidZip
                ? al.sfxPackInvalidZip
                : al.sfxPackInvalidManifest,
          ),
        ),
      );
      return;
    }
    if (pack == null) return;
    final failed = await SfxPackService.activate(pack.id);
    await _loadSfxPacks();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failed > 0 ? al.sfxPackPartialLoad : al.sfxPackImported(pack.name),
        ),
      ),
    );
  }

  Future<void> _activateSfxPack(SfxPack pack) async {
    final al = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final failed = await SfxPackService.activate(pack.id);
    await _loadSfxPacks();
    if (failed > 0) {
      messenger.showSnackBar(SnackBar(content: Text(al.sfxPackPartialLoad)));
    }
  }

  Future<void> _deactivateSfxPack() async {
    await SfxPackService.deactivate();
    await _loadSfxPacks();
  }

  Future<void> _deleteSfxPack(SfxPack pack) async {
    final al = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(al.delete),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: Text(al.sfxPackDeleteBody(pack.name)),
        actions: [
          GraphitePillButton.compact(
            label: al.cancel,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
          ),
          GraphitePillButton.compact(
            label: al.delete,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await SfxPackService.delete(pack.id);
    if (mounted) await _loadSfxPacks();
  }

  Future<void> _loadBgName() async {
    final name = await BackgroundService.customName();
    if (mounted) setState(() => _bgName = name);
  }

  Future<void> _pickBackground() async {
    final path = await BackgroundService.pickAndStore();
    if (!mounted || path == null) return;
    await ref.read(backgroundSettingsProvider.notifier).setPath(path);
    if (mounted) await _loadBgName();
  }

  Future<void> _resetBackground() async {
    await BackgroundService.reset();
    await ref.read(backgroundSettingsProvider.notifier).setPath(null);
    if (mounted) setState(() => _bgName = null);
  }

  String _vadSummary(AppLocalizations al, TsConnectionState conn) {
    if (conn.pttMode) return al.pttMode;
    final modeLabel = switch (conn.vadSettings.mode) {
      VadMode.auto => al.vadModeAuto,
      VadMode.gate => al.vadModeGate,
      VadMode.hybrid => al.vadModeHybrid,
    };
    return '$modeLabel · ${conn.vadSettings.activationDb.round()} dB';
  }

  Widget _buildVoiceModule(
    BuildContext context,
    AppLocalizations al,
    TsConnectionState conn,
    TsConnectionNotifier notifier,
  ) {
    final connected = conn.connected;
    return GraphiteModule(
      title: al.voiceSettings,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: _vadSummary(al, conn),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          VoiceSettingsPanel(
            conn: conn,
            notifier: notifier,
            showTitle: false,
            errorOverride: connected ? null : _testError,
          ),
          const SizedBox(height: 14),
          const GraphiteHairline(),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      al.micTest,
                      style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                    ),
                    if (connected) ...[
                      const SizedBox(height: 4),
                      Text(
                        al.micInUseWhileConnected,
                        style: GraphiteType.meta(fontSize: 12),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              GraphitePillButton.compact(
                onPressed: connected ? null : _toggleMicTest,
                icon: _micTest ? Icons.stop : Icons.mic_rounded,
                label: _micTest ? al.stopMicTest : al.startMicTest,
                variant: _micTest
                    ? GraphitePillVariant.ghost
                    : GraphitePillVariant.primary,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingModule(BuildContext context, AppLocalizations al) {
    final recording = ref.watch(recordingSettingsProvider);
    final dirLabel = _recordingSaveDirLabel(recording.saveDir);

    return GraphiteModule(
      title: al.recordingTitle,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary:
          '${al.minutesCount(recording.backtrackMinutes)} · $dirLabel',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            al.recordingBacktrack,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
          Row(
            children: [
              Expanded(
                child: Slider(
                  value: recording.backtrackMinutes.toDouble(),
                  min: 1,
                  max: 60,
                  divisions: 59,
                  label: '${recording.backtrackMinutes}',
                  onChanged: (v) => ref
                      .read(recordingSettingsProvider.notifier)
                      .setBacktrackMinutes(v.round()),
                ),
              ),
              Text(
                al.minutesCount(recording.backtrackMinutes),
                style: GraphiteType.meta(
                  color: GraphiteColors.ink,
                  tabularDigits: true,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          const GraphiteHairline(),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      al.recordingSaveDir,
                      style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                    ),
                    const SizedBox(height: 2),
                    Text(dirLabel, style: GraphiteType.meta(fontSize: 12)),
                  ],
                ),
              ),
              GraphitePillButton.compact(
                label: al.recordingSaveDirPick,
                variant: GraphitePillVariant.ghost,
                onPressed: _pickRecordingSaveDir,
              ),
              if (recording.saveDir.isNotEmpty) ...[
                const SizedBox(width: 8),
                GraphitePillButton.compact(
                  label: al.recordingSaveDirReset,
                  variant: GraphitePillVariant.ghost,
                  onPressed: () => ref
                      .read(recordingSettingsProvider.notifier)
                      .setSaveDir(''),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Text(
            al.recordingBacktrackHint,
            style: GraphiteType.meta(fontSize: 12),
          ),
        ],
      ),
    );
  }

  /// Short user-facing description of the current recordings location:
  /// the localized default line, or the picked folder's own name (a SAF
  /// tree URI on Android decodes to its last path segment).
  String _recordingSaveDirLabel(String saveDir) {
    final al = AppLocalizations.of(context);
    if (saveDir.isEmpty) return al.recordingSaveDirDefault;
    if (Platform.isAndroid) {
      final raw = saveDir.split('/tree/').last;
      final name = Uri.decodeComponent(raw.split(':').last);
      return name.isEmpty ? saveDir : name;
    }
    final parts = saveDir.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
    return parts.isEmpty ? saveDir : parts.last;
  }

  /// Opens the platform directory picker for the recordings location:
  /// SAF tree picker on Android, system directory dialog on desktop.
  /// Cancelled pickers keep the current setting.
  Future<void> _pickRecordingSaveDir() async {
    final al = AppLocalizations.of(context);
    final picked = Platform.isAndroid
        ? await ForegroundService.pickSaveDir()
        : await FilePicker.getDirectoryPath(
            dialogTitle: al.recordingSaveDirPick,
          );
    if (picked == null || !mounted) return;
    await ref.read(recordingSettingsProvider.notifier).setSaveDir(picked);
  }

  Widget _buildSfxModule(BuildContext context, AppLocalizations al) {
    final activeIndex = _sfxPacks.indexWhere((p) => p.id == _activeSfxPack);
    final active = activeIndex >= 0 ? _sfxPacks[activeIndex] : null;

    return GraphiteModule(
      title: al.channelSounds,
      collapsible: true,
      initiallyExpanded: false,
      trailingMeta: '${_sfxPacks.length}',
      collapsedSummary: active?.name ?? al.sfxPackNone,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                active == null ? Icons.graphic_eq : Icons.music_note,
                color: active == null
                    ? GraphiteColors.secondary
                    : GraphiteColors.ink,
                size: 20,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      active?.name ?? al.sfxPackNone,
                      style: GraphiteType.rowLabel(
                        color: active == null
                            ? GraphiteColors.secondary
                            : GraphiteColors.ink,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      active == null
                          ? al.sfxPackNoneDesc
                          : (active.description.isNotEmpty
                                ? active.description
                                : al.sfxPackActive),
                      style: GraphiteType.meta(fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (active != null)
                IconButton(
                  icon: const Icon(Icons.restore_rounded, size: 18),
                  color: GraphiteColors.ink,
                  tooltip: al.sfxPackDeactivate,
                  onPressed: _deactivateSfxPack,
                ),
            ],
          ),
          for (final pack in _sfxPacks) ...[
            const SizedBox(height: 10),
            const GraphiteHairline(),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        pack.name,
                        style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (pack.description.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          pack.description,
                          style: GraphiteType.meta(fontSize: 12),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
                if (pack.id != _activeSfxPack)
                  IconButton(
                    onPressed: () => _activateSfxPack(pack),
                    tooltip: al.sfxPackActivate,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.all(6),
                    icon: const Icon(Icons.play_circle_outline, size: 20),
                    color: GraphiteColors.ink,
                  )
                else
                  const Icon(
                    Icons.check_rounded,
                    color: GraphiteColors.ink,
                    size: 18,
                  ),
                IconButton(
                  onPressed: () => _deleteSfxPack(pack),
                  tooltip: al.sfxPackDelete,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(6),
                  icon: const Icon(Icons.delete_outline, size: 20),
                  color: GraphiteColors.secondary,
                ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: GraphitePillButton.compact(
              icon: Icons.upload_file_outlined,
              label: al.sfxPackImport,
              variant: GraphitePillVariant.ghost,
              onPressed: _importSfxPack,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _saveDefaultNickname() async {
    final trimmed = _defaultNicknameCtrl.text.trim();
    await ref.read(userSettingsProvider.notifier).setDefaultNickname(trimmed);
    _defaultNicknameCtrl.text = trimmed;
    _defaultNicknameCtrl.selection = TextSelection.collapsed(
      offset: trimmed.length,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(AppLocalizations.of(context).defaultNicknameSaved),
      ),
    );
  }

  Widget _buildDefaultNicknameModule(
    BuildContext context,
    AppLocalizations al,
    UserSettingsState userSettings,
  ) {
    final current = userSettings.defaultNickname.trim();
    return GraphiteModule(
      title: al.defaultNickname,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: current.isNotEmpty ? current : al.defaultNicknameNotSet,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            al.defaultNicknameDesc,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _defaultNicknameCtrl,
                  textInputAction: TextInputAction.done,
                  style: GraphiteType.body(color: GraphiteColors.ink),
                  decoration: InputDecoration(
                    hintText: al.defaultNicknameHint,
                    isDense: true,
                    prefixIcon: const Icon(
                      Icons.person_outline,
                      color: GraphiteColors.secondary,
                      size: 18,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                  ),
                  onSubmitted: (_) => _saveDefaultNickname(),
                ),
              ),
              const SizedBox(width: 10),
              GraphitePillButton.compact(
                label: al.save,
                variant: GraphitePillVariant.primary,
                onPressed: _saveDefaultNickname,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPluginsModule(BuildContext context, AppLocalizations al) {
    final pluginState = ref.watch(pluginManagerProvider);
    final enabledCount = pluginState.plugins.where((p) => p.enabled).length;
    final configurable = pluginState.plugins
        .where((p) => p.enabled && p.manifest.settings.isNotEmpty)
        .toList();
    final summary = al.pluginsCountSummary(
      enabledCount,
      pluginState.plugins.length,
    );

    return GraphiteModule(
      title: al.pluginsTitle,
      collapsible: true,
      initiallyExpanded: false,
      trailingMeta: '${pluginState.plugins.length}',
      collapsedSummary: summary,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(GraphiteRadii.chip),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const PluginManagerScreen()),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  const Icon(
                    Icons.extension_outlined,
                    color: GraphiteColors.ink,
                    size: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          al.pluginsManage,
                          style: GraphiteType.rowLabel(
                            color: GraphiteColors.ink,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(summary, style: GraphiteType.meta(fontSize: 12)),
                      ],
                    ),
                  ),
                  const Icon(
                    Icons.chevron_right_rounded,
                    color: GraphiteColors.secondary,
                  ),
                ],
              ),
            ),
          ),
          for (final p in configurable) ...[
            const SizedBox(height: 10),
            const GraphiteHairline(),
            const SizedBox(height: 10),
            InkWell(
              borderRadius: BorderRadius.circular(GraphiteRadii.chip),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => PluginDetailScreen(pluginId: p.manifest.id),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    const Icon(
                      Icons.tune_rounded,
                      size: 18,
                      color: GraphiteColors.secondary,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        p.manifest.name,
                        style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: GraphiteColors.secondary,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBackgroundModule(BuildContext context, AppLocalizations al) {
    final settings = ref.watch(backgroundSettingsProvider);
    final hasBg = settings.path != null;

    return GraphiteModule(
      title: al.backgroundSection,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: hasBg ? (_bgName ?? al.sfxDefault) : al.sfxDefault,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  hasBg ? (_bgName ?? al.sfxDefault) : al.sfxDefault,
                  style: GraphiteType.meta(
                    color: hasBg
                        ? GraphiteColors.ink
                        : GraphiteColors.secondary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (hasBg) ...[
                GraphitePillButton.compact(
                  label: al.bgReset,
                  variant: GraphitePillVariant.ghost,
                  onPressed: _resetBackground,
                ),
                const SizedBox(width: 8),
              ],
              GraphitePillButton.compact(
                label: al.bgPickImage,
                variant: GraphitePillVariant.primary,
                onPressed: _pickBackground,
              ),
            ],
          ),
          const SizedBox(height: 12),
          const GraphiteHairline(),
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                al.bgDim,
                style: GraphiteType.meta(color: GraphiteColors.secondary),
              ),
              Expanded(
                child: Slider(
                  value: settings.dim,
                  min: 0.0,
                  max: 0.8,
                  onChanged: (v) =>
                      ref.read(backgroundSettingsProvider.notifier).setDim(v),
                ),
              ),
            ],
          ),
          Row(
            children: [
              Text(
                al.bgOpacity,
                style: GraphiteType.meta(color: GraphiteColors.secondary),
              ),
              Expanded(
                child: Slider(
                  value: settings.opacity,
                  min: 0.1,
                  max: 1.0,
                  onChanged: (v) => ref
                      .read(backgroundSettingsProvider.notifier)
                      .setOpacity(v),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildNotificationsModule(BuildContext context, AppLocalizations al) {
    final settings = ref.watch(notificationSettingsProvider);
    final notifier = ref.read(notificationSettingsProvider.notifier);
    final toggles = [
      (settings.poke, notifier.setPoke, al.notifyPoke, al.notifyPokeDesc),
      (
        settings.pmMessages,
        notifier.setPmMessages,
        al.notifyPmMessages,
        al.notifyPmMessagesDesc,
      ),
      (
        settings.channelMessages,
        notifier.setChannelMessages,
        al.notifyChannelMessages,
        al.notifyChannelMessagesDesc,
      ),
      (
        settings.channelEvents,
        notifier.setChannelEvents,
        al.notifyChannelEvents,
        al.notifyChannelEventsDesc,
      ),
      (
        settings.channelMoves,
        notifier.setChannelMoves,
        al.notifyChannelMoves,
        al.notifyChannelMovesDesc,
      ),
    ];
    final activeCount = toggles.where((t) => t.$1).length;

    return GraphiteModule(
      title: al.notificationsSection,
      collapsible: true,
      initiallyExpanded: false,
      trailingMeta: '$activeCount/${toggles.length}',
      collapsedSummary: '$activeCount / ${toggles.length}',
      child: Column(
        children: [
          for (final (index, toggle) in toggles.indexed) ...[
            if (index > 0) ...[
              const SizedBox(height: 10),
              const GraphiteHairline(),
              const SizedBox(height: 10),
            ],
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        toggle.$3,
                        style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                      ),
                      const SizedBox(height: 2),
                      Text(toggle.$4, style: GraphiteType.meta(fontSize: 12)),
                    ],
                  ),
                ),
                Switch(value: toggle.$1, onChanged: (v) => toggle.$2(v)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildLanguageModule(BuildContext context, AppLocalizations al) {
    return GraphiteModule(
      title: al.language,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: _languageLabel(context, _languageCode),
      child: GraphiteChipSelector<String>(
        selected: _languageCode,
        options: [
          for (final code in _languageOptions)
            GraphiteChipOption(
              value: code,
              label: _languageLabel(context, code),
            ),
        ],
        onChanged: (code) {
          setState(() => _languageCode = code);
          ref.read(localeProvider.notifier).setLanguage(code);
        },
      ),
    );
  }

  Widget _buildAudioDevicesModule(BuildContext context, AppLocalizations al) {
    return GraphiteModule(
      title: al.audioDevicesSection,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: _outputDevice.isEmpty
          ? al.audioSystemDefault
          : _outputDevice,
      child: Column(
        children: [
          _deviceDropdown(
            al.audioOutputDevice,
            _outputDevice,
            _outputDevices,
            _onOutputDeviceChanged,
          ),
          const SizedBox(height: 8),
          const GraphiteHairline(),
          const SizedBox(height: 8),
          _deviceDropdown(
            al.audioInputDevice,
            _inputDevice,
            _inputDevices,
            _onInputDeviceChanged,
          ),
        ],
      ),
    );
  }

  Widget _buildWindowModule(BuildContext context, AppLocalizations al) {
    final action = ref.watch(windowSettingsProvider).closeAction;
    return GraphiteModule(
      title: al.windowSection,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: _closeActionLabel(context, action),
      child: GraphiteChipSelector<WindowCloseAction>(
        selected: action,
        options: [
          for (final item in WindowCloseAction.values)
            GraphiteChipOption(
              value: item,
              label: _closeActionLabel(context, item),
            ),
        ],
        onChanged: (next) =>
            ref.read(windowSettingsProvider.notifier).setCloseAction(next),
      ),
    );
  }

  Widget _buildUpdateModule(BuildContext context, AppLocalizations al) {
    final sourceLabel = _ota.source == OtaSource.auto
        ? al.updateSourceAuto
        : _ota.source.label;

    return GraphiteModule(
      title: al.updateSection,
      collapsible: true,
      initiallyExpanded: false,
      collapsedSummary: sourceLabel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                al.checkForUpdates,
                style: GraphiteType.rowLabel(color: GraphiteColors.ink),
              ),
              Switch(
                value: _ota.enabled,
                onChanged: (v) {
                  setState(() => _ota.enabled = v);
                  _ota.setEnabled(v);
                },
              ),
            ],
          ),
          const SizedBox(height: 10),
          const GraphiteHairline(),
          const SizedBox(height: 12),
          Text(
            al.updateSource,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
          const SizedBox(height: 10),
          GraphiteChipSelector<OtaSource>(
            selected: _ota.source,
            options: [
              for (final source in OtaSource.values)
                GraphiteChipOption(
                  value: source,
                  label: source == OtaSource.auto
                      ? al.updateSourceAuto
                      : source.label,
                ),
            ],
            onChanged: (v) {
              setState(() => _ota.source = v);
              _ota.setSource(v);
            },
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: GraphitePillButton.compact(
              icon: Icons.system_update_alt_rounded,
              label: al.checkNow,
              variant: GraphitePillVariant.primary,
              onPressed: _otaLoaded ? _checkNow : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAboutModule(BuildContext context, AppLocalizations al) {
    return GraphiteModule(
      title: al.about,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                _version.isNotEmpty ? _version : 'Univox',
                style: GraphiteType.heroNumeral(fontSize: 44),
              ),
              if (_version.isNotEmpty) ...[
                const SizedBox(width: 10),
                Text(
                  'Univox',
                  style: GraphiteType.meta(color: GraphiteColors.secondary),
                ),
              ],
            ],
          ),
          if (_version.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(al.appVersion(_version), style: GraphiteType.meta()),
          ],
          const SizedBox(height: 14),
          const GraphiteHairline(),
          const SizedBox(height: 8),
          InkWell(
            onTap: _openGitHub,
            borderRadius: BorderRadius.circular(GraphiteRadii.chip),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  const Icon(
                    Icons.code_rounded,
                    color: GraphiteColors.secondary,
                    size: 18,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      al.viewOnGitHub,
                      style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                    ),
                  ),
                  const Icon(
                    Icons.north_east_rounded,
                    color: GraphiteColors.secondary,
                    size: 16,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final conn = ref.watch(tsConnectionProvider);
    final notifier = ref.read(tsConnectionProvider.notifier);
    final userSettings = ref.watch(userSettingsProvider);
    if (userSettings.loaded && !_nicknameCtrlSeeded) {
      _nicknameCtrlSeeded = true;
      _defaultNicknameCtrl.text = userSettings.defaultNickname;
    }

    return Scaffold(
      body: Column(
        children: [
          GraphiteNavBar(title: al.settingsTitle),
          Expanded(
            child: SafeArea(
              top: false,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(
                  GraphiteSpacing.margin,
                  20,
                  GraphiteSpacing.margin,
                  32,
                ),
                children: [
                  GraphiteAccentHeading(
                    leadingText: 'Univox ',
                    accentText: al.settingsTitle,
                    subtitle: _version.isNotEmpty
                        ? al.appVersion(_version)
                        : null,
                    fontSize: 30,
                    accentSize: 34,
                  ),
                  const SizedBox(height: GraphiteSpacing.sectionGap),
                  Text(al.audio, style: GraphiteType.sectionLabel()),
                  const SizedBox(height: 10),
                  _buildVoiceModule(context, al, conn, notifier),
                  const SizedBox(height: GraphiteSpacing.moduleGap),
                  _buildRecordingModule(context, al),
                  const SizedBox(height: GraphiteSpacing.moduleGap),
                  _buildSfxModule(context, al),
                  const SizedBox(height: GraphiteSpacing.sectionGap),
                  _buildDefaultNicknameModule(context, al, userSettings),
                  const SizedBox(height: GraphiteSpacing.moduleGap),
                  _buildPluginsModule(context, al),
                  const SizedBox(height: GraphiteSpacing.moduleGap),
                  _buildBackgroundModule(context, al),
                  const SizedBox(height: GraphiteSpacing.moduleGap),
                  _buildNotificationsModule(context, al),
                  const SizedBox(height: GraphiteSpacing.moduleGap),
                  _buildLanguageModule(context, al),
                  if (!Platform.isAndroid) ...[
                    const SizedBox(height: GraphiteSpacing.moduleGap),
                    _buildAudioDevicesModule(context, al),
                    const SizedBox(height: GraphiteSpacing.moduleGap),
                    _buildWindowModule(context, al),
                  ],
                  if (OtaService.isSupported) ...[
                    const SizedBox(height: GraphiteSpacing.moduleGap),
                    _buildUpdateModule(context, al),
                  ],
                  const SizedBox(height: GraphiteSpacing.sectionGap),
                  _buildAboutModule(context, al),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
