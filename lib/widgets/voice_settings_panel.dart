import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/ts_state.dart';
import '../models/vad_settings.dart';
import '../services/mic_error.dart';
import '../services/ts_ffi.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// Shared mic voice settings panel, modeled after the TeamSpeak client's
/// capture options: transmission mode (PTT / voice activation with auto,
/// volume-gate and hybrid modes), a dB sensitivity slider over a dBFS bar
/// chart with noise-floor and gate markers, a "measure noise floor"
/// calibration flow (TS's "Begin test"), AGC and noise-suppression toggles,
/// a response-speed preset and the mic gain slider.
class VoiceSettingsPanel extends StatefulWidget {
  const VoiceSettingsPanel({
    super.key,
    required this.conn,
    required this.notifier,
    this.showTitle = true,
    this.errorOverride,
  });

  final TsConnectionState conn;
  final TsConnectionNotifier notifier;
  final bool showTitle;

  /// External mic error text (e.g. from the settings mic test). When null
  /// the panel falls back to [TsConnectionState.micError].
  final String? errorOverride;

  @override
  State<VoiceSettingsPanel> createState() => _VoiceSettingsPanelState();
}

enum _CalPhase { idle, quiet, speak, done }

class _VoiceSettingsPanelState extends State<VoiceSettingsPanel> {
  static const _quietPhase = Duration(seconds: 2);
  static const _speakPhase = Duration(seconds: 4);

  _CalPhase _calPhase = _CalPhase.idle;
  double _measuredNoiseDb = -90.0;
  double _measuredSpeechDb = -40.0;
  Timer? _calTimer;
  Timer? _sampleTimer;

  VadStatusData _localStatus = VadStatusData();
  String? _lastLocalStatusJson;
  Timer? _statusTimer;

  @override
  void initState() {
    super.initState();
    _statusTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (widget.conn.connected) return;
      try {
        final statusJson = TsNative.getVadStatus();
        if (statusJson == _lastLocalStatusJson) return;
        _lastLocalStatusJson = statusJson;
        if (!mounted) return;
        setState(() {
          _localStatus = VadStatusData.fromJson(
            jsonDecode(statusJson) as Map<String, dynamic>,
          );
        });
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    _calTimer?.cancel();
    _sampleTimer?.cancel();
    _statusTimer?.cancel();
    super.dispose();
  }

  VadStatusData get _status =>
      widget.conn.connected ? widget.conn.vadStatus : _localStatus;

  void _startCalibration() {
    _calTimer?.cancel();
    _sampleTimer?.cancel();
    TsNative.resetVad();
    _measuredNoiseDb = 0.0;
    _measuredSpeechDb = -90.0;
    setState(() => _calPhase = _CalPhase.quiet);
    _sampleTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      final status = _status;
      if (_calPhase == _CalPhase.quiet) {
        final db = status.noiseDb;
        if (db > -90.0 && (_measuredNoiseDb == 0.0 || db < _measuredNoiseDb)) {
          _measuredNoiseDb = db;
        }
      } else if (_calPhase == _CalPhase.speak) {
        if (status.levelDb > _measuredSpeechDb) {
          _measuredSpeechDb = status.levelDb;
        }
      }
    });
    _calTimer = Timer(_quietPhase, () {
      if (!mounted) return;
      setState(() => _calPhase = _CalPhase.speak);
      _calTimer = Timer(_speakPhase, () {
        if (!mounted) return;
        setState(() => _calPhase = _CalPhase.done);
        _sampleTimer?.cancel();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final conn = widget.conn;
    final settings = conn.vadSettings;
    final vadControlsEnabled = !conn.pttMode && settings.enabled;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.showTitle) ...[
          Text(al.voiceSettings, style: GraphiteType.moduleHead()),
          const SizedBox(height: 14),
        ],
        // PTT / VA mode toggle
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              al.pttMode,
              style: GraphiteType.rowLabel(color: GraphiteColors.ink),
            ),
            Switch(
              value: conn.pttMode,
              onChanged: (_) => widget.notifier.togglePttMode(),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const GraphiteHairline(),
        const SizedBox(height: 8),
        // VAD enable/disable
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              al.voiceActivation,
              style: GraphiteType.rowLabel(
                color: conn.pttMode
                    ? GraphiteColors.tertiary
                    : GraphiteColors.ink,
              ),
            ),
            Switch(
              value: settings.enabled,
              onChanged: conn.pttMode
                  ? null
                  : (v) => widget.notifier.setVadEnabled(v),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // Transmission mode chips
        GraphiteChipSelector<VadMode>(
          enabled: vadControlsEnabled,
          selected: settings.mode,
          options: [
            GraphiteChipOption(value: VadMode.auto, label: al.vadModeAuto),
            GraphiteChipOption(value: VadMode.gate, label: al.vadModeGate),
            GraphiteChipOption(value: VadMode.hybrid, label: al.vadModeHybrid),
          ],
          onChanged: (mode) => widget.notifier.setVadMode(mode),
        ),
        const SizedBox(height: 16),
        // dB level meter with noise-floor + gate markers
        _buildMeter(context, conn, settings),
        const SizedBox(height: 10),
        // Sensitivity (activation level) slider
        Row(
          children: [
            SizedBox(
              width: 72,
              child: Text(al.vadSensitivity, style: GraphiteType.meta()),
            ),
            Expanded(
              child: Slider(
                value: settings.sliderValue(),
                onChanged: vadControlsEnabled && settings.mode != VadMode.auto
                    ? (v) => widget.notifier.setVadActivationDb(
                        VadSettings.activationFromSlider(v),
                      )
                    : null,
              ),
            ),
            SizedBox(
              width: 54,
              child: Text(
                '${settings.activationDb.round()} dB',
                style: GraphiteType.monoIndex(color: GraphiteColors.ink),
                textAlign: TextAlign.end,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _buildCalibration(context, al),
        const SizedBox(height: 14),
        const GraphiteHairline(),
        const SizedBox(height: 10),
        // AGC
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              al.agcLabel,
              style: GraphiteType.rowLabel(color: GraphiteColors.ink),
            ),
            Row(
              children: [
                if (settings.agcEnabled)
                  Text(
                    al.agcGainNow(_status.agcGainDb.toStringAsFixed(1)),
                    style: GraphiteType.monoIndex(
                      color: GraphiteColors.secondary,
                    ),
                  ),
                const SizedBox(width: 8),
                Switch(
                  value: settings.agcEnabled,
                  onChanged: (v) => widget.notifier.setAgcEnabled(v),
                ),
              ],
            ),
          ],
        ),
        // Noise suppression
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              al.denoiseLabel,
              style: GraphiteType.rowLabel(color: GraphiteColors.ink),
            ),
            Switch(
              value: settings.denoiseEnabled,
              onChanged: (v) => widget.notifier.setDenoiseEnabled(v),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const GraphiteHairline(),
        const SizedBox(height: 12),
        // Response speed preset
        Text(al.vadResponseSpeed, style: GraphiteType.meta()),
        const SizedBox(height: 8),
        GraphiteChipSelector<VadPreset>(
          selected: settings.preset,
          options: [
            GraphiteChipOption(value: VadPreset.fast, label: al.vadPresetFast),
            GraphiteChipOption(
              value: VadPreset.standard,
              label: al.vadPresetStandard,
            ),
            GraphiteChipOption(
              value: VadPreset.robust,
              label: al.vadPresetRobust,
            ),
          ],
          onChanged: (preset) => widget.notifier.setVadPreset(preset),
        ),
        const SizedBox(height: 8),
        Text(al.vadPresetHint, style: GraphiteType.meta(fontSize: 12)),
        _buildMicError(context),
        const SizedBox(height: 12),
        const GraphiteHairline(),
        const SizedBox(height: 8),
        // Mic gain slider
        Row(
          children: [
            Text(al.micGain, style: GraphiteType.meta()),
            Expanded(
              child: Slider(
                value: conn.micGain,
                min: 0.0,
                max: 2.0,
                divisions: 40,
                onChanged: (v) => widget.notifier.setMicGain(v),
              ),
            ),
            Text(
              conn.micGain.toStringAsFixed(2),
              style: GraphiteType.monoIndex(color: GraphiteColors.ink),
            ),
          ],
        ),
      ],
    );
  }

  /// Vertical bar dBFS meter (-80..0) showing live level, tracked noise
  /// floor marker, and gate threshold marker.
  Widget _buildMeter(
    BuildContext context,
    TsConnectionState conn,
    VadSettings settings,
  ) {
    final al = AppLocalizations.of(context);
    final micActive = !conn.inputMuted && (!conn.pttMode || conn.pttPressed);
    final status = _status;
    final levelDb = micActive ? status.levelDb : VadStatusData().levelDb;
    final fill = VadSettings.meterFill(levelDb);
    final noiseFrac = VadSettings.meterFill(
      micActive ? status.noiseDb : VadStatusData().noiseDb,
    );
    final gateFrac = VadSettings.meterFill(settings.activationDb);

    return Row(
      children: [
        SizedBox(width: 60, child: Text(al.level, style: GraphiteType.meta())),
        Expanded(
          child: GraphiteLevelChart(
            value: fill,
            speaking: status.speaking && micActive,
            noiseFrac: noiseFrac,
            gateFrac: gateFrac,
            gateActive: settings.enabled && settings.mode != VadMode.auto,
            height: 28,
          ),
        ),
      ],
    );
  }

  Widget _buildCalibration(BuildContext context, AppLocalizations al) {
    final conn = widget.conn;
    switch (_calPhase) {
      case _CalPhase.idle:
        return Align(
          alignment: Alignment.centerLeft,
          child: GraphitePillButton.compact(
            icon: Icons.graphic_eq_rounded,
            label: al.vadCalibrate,
            variant: GraphitePillVariant.ghost,
            onPressed: _startCalibration,
          ),
        );
      case _CalPhase.quiet:
        return Row(
          children: [
            const GraphiteStepIcon(state: GraphiteStepState.active),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                al.vadCalibrateQuiet,
                style: GraphiteType.rowLabel(color: GraphiteColors.ink),
              ),
            ),
          ],
        );
      case _CalPhase.speak:
        return Row(
          children: [
            const GraphiteStepIcon(state: GraphiteStepState.question),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                al.vadCalibrateSpeak,
                style: GraphiteType.rowLabel(color: GraphiteColors.ink),
              ),
            ),
          ],
        );
      case _CalPhase.done:
        final recommended = VadSettings.recommendActivationDb(
          _measuredNoiseDb,
          _measuredSpeechDb,
        );
        return Row(
          children: [
            const GraphiteStepIcon(state: GraphiteStepState.done),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                al.vadCalibrateResult(
                  _measuredNoiseDb.round().toString(),
                  _measuredSpeechDb.round().toString(),
                ),
                style: GraphiteType.meta(
                  color: GraphiteColors.secondary,
                  tabularDigits: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            GraphitePillButton.compact(
              label: al.vadCalibrateApply,
              variant: GraphitePillVariant.primary,
              onPressed: conn.pttMode
                  ? null
                  : () {
                      widget.notifier.applyCalibratedActivation(recommended);
                      setState(() => _calPhase = _CalPhase.idle);
                    },
            ),
          ],
        );
    }
  }

  Widget _buildMicError(BuildContext context) {
    final raw = widget.errorOverride ?? widget.conn.micError;
    if (raw == null || raw.isEmpty) return const SizedBox.shrink();
    final al = AppLocalizations.of(context);
    final text = classifyMicError(raw) == MicErrorKind.privacy
        ? al.micPrivacyHint
        : raw;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(
        text,
        style: GraphiteType.meta(color: GraphiteColors.ink, fontSize: 12.5),
      ),
    );
  }
}
