import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/rtmp_stream.dart';
import '../models/ts_state.dart';
import '../services/rtmp_service.dart';
import '../widgets/rtmp_publish_dialog.dart';

class RtmpPlayerScreen extends ConsumerStatefulWidget {
  final RtmpStreamTicket ticket;
  final RtmpStreamInfo? streamInfo;
  final String channelName;
  final bool canStop;
  final String password;

  const RtmpPlayerScreen({
    super.key,
    required this.ticket,
    this.streamInfo,
    required this.channelName,
    required this.canStop,
    this.password = '',
  });

  @override
  ConsumerState<RtmpPlayerScreen> createState() => _RtmpPlayerScreenState();
}

class _RtmpPlayerScreenState extends ConsumerState<RtmpPlayerScreen> {
  late final Player _player = Player();
  late final VideoController _controller = VideoController(_player);

  final List<StreamSubscription<dynamic>> _subs = [];
  final ValueNotifier<Duration> _elapsedNotifier = ValueNotifier<Duration>(
    Duration.zero,
  );
  final ValueNotifier<bool> _syncingNotifier = ValueNotifier<bool>(false);
  late RtmpStreamTicket _ticket = widget.ticket;
  Duration _playerPosition = Duration.zero;
  Duration _streamStartOffset = Duration.zero;
  bool _loading = true;
  bool _stopping = false;
  String? _error;
  String? _endedMessage;

  @override
  void initState() {
    super.initState();
    unawaited(_attachStartTimeObserver());
    _subs.add(
      _player.stream.playing.listen((playing) {
        if (!mounted) return;
        if (playing) {
          unawaited(_refreshStartTime());
          if (_loading || _error != null) {
            setState(() {
              _loading = false;
              _error = null;
            });
          }
        }
      }),
    );
    _subs.add(
      _player.stream.position.listen((pos) {
        if (!mounted) return;
        _playerPosition = pos.isNegative ? Duration.zero : pos;
        _updateElapsed();
      }),
    );
    _subs.add(
      _player.stream.buffering.listen((buffering) {
        if (!mounted) return;
        if (!buffering && _loading && _error == null) {
          setState(() => _loading = false);
        }
      }),
    );
    _subs.add(
      _player.stream.error.listen((err) {
        if (!mounted || err.isEmpty || _endedMessage != null) return;
        setState(() {
          _loading = false;
          _error = err;
        });
      }),
    );
    _subs.add(
      _player.stream.completed.listen((done) {
        if (!mounted || !done || _endedMessage != null) return;
        final al = AppLocalizations.of(context);
        setState(() {
          _loading = false;
          _endedMessage = al.rtmpStreamEnded;
        });
      }),
    );
    _subs.add(
      RtmpService.instance.stoppedEvents.listen((ev) {
        if (!mounted || ev.channelId != _ticket.channelId) return;
        _player.stop();
        final al = AppLocalizations.of(context);
        setState(() {
          _loading = false;
          _endedMessage = ev.reason.isNotEmpty
              ? al.rtmpStreamEndedWithReason(ev.reason)
              : al.rtmpStreamEnded;
        });
      }),
    );
    unawaited(_openStream());
  }

  void _updateElapsed() {
    _elapsedNotifier.value = computeRtmpElapsed(
      position: _playerPosition,
      startOffset: _streamStartOffset,
    );
  }

  void _applyStartTimeString(String raw) {
    final seconds = double.tryParse(raw.trim());
    if (seconds == null || !seconds.isFinite || seconds < 0) return;
    _streamStartOffset = Duration(milliseconds: (seconds * 1000).round());
    _updateElapsed();
  }

  Future<void> _attachStartTimeObserver() async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.observeProperty('demuxer-start-time', (val) async {
        if (mounted) _applyStartTimeString(val);
      });
    } catch (_) {}
  }

  Future<void> _refreshStartTime() async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      final raw = await platform.getProperty('demuxer-start-time');
      if (mounted) _applyStartTimeString(raw);
    } catch (_) {}
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _elapsedNotifier.dispose();
    _syncingNotifier.dispose();
    unawaited(_player.dispose());
    super.dispose();
  }

  Future<void> _openStream() async {
    if (!mounted) return;
    _playerPosition = Duration.zero;
    _streamStartOffset = Duration.zero;
    _elapsedNotifier.value = Duration.zero;
    setState(() {
      _loading = true;
      _error = null;
      _endedMessage = null;
    });
    try {
      await _player.open(Media(_ticket.rtmpUrl));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _syncToLive() async {
    if (_syncingNotifier.value || _endedMessage != null) return;
    _syncingNotifier.value = true;
    if (mounted) setState(() {});
    try {
      final res = await RtmpService.instance.requestPlayTicket(
        channelId: _ticket.channelId,
        password: widget.password,
      );
      if (!mounted) return;
      if (res.ok && res.data != null) {
        _ticket = res.data!;
        await _openStream();
        return;
      }
      final al = AppLocalizations.of(context);
      final msg = rtmpErrorMessage(al, res.errorCode, res.error);
      if (_error != null) {
        setState(() {
          _loading = false;
          _error = msg;
        });
      } else {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(msg)));
      }
    } finally {
      if (mounted) {
        _syncingNotifier.value = false;
        setState(() {});
      }
    }
  }

  void _copyUrl() {
    Clipboard.setData(ClipboardData(text: _ticket.rtmpUrl));
    final al = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(al.rtmpCopied),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _openExternal() async {
    final url = _ticket.rtmpUrl;
    var launched = false;
    try {
      final uri = Uri.parse(url);
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (!launched && Platform.isLinux) {
      try {
        await Process.start('mpv', [url], mode: ProcessStartMode.detached);
        launched = true;
      } catch (_) {}
    }
    if (!launched && mounted) {
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).rtmpOpenExternalFailed),
        ),
      );
    }
  }

  Future<void> _stopStream() async {
    setState(() => _stopping = true);
    final res = await RtmpService.instance.stopStream(
      channelId: _ticket.channelId,
    );
    if (!mounted) return;
    setState(() => _stopping = false);
    if (!res.ok && res.error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(res.error!)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);

    ref.listen<TsConnectionState>(tsConnectionProvider, (prev, next) {
      if (!mounted || _endedMessage != null) return;
      if (!next.connected || next.ownChannelId != _ticket.channelId) {
        unawaited(_player.stop());
        setState(() {
          _loading = false;
          _endedMessage = al.rtmpLeftChannelNotice;
        });
      }
    });

    final title = (_ticket.title ?? widget.streamInfo?.title ?? '').trim();
    final nick =
        (_ticket.publisherNickname ??
                widget.streamInfo?.publisherNickname ??
                '')
            .trim();
    final headerTitle = title.isNotEmpty
        ? title
        : (nick.isNotEmpty ? nick : widget.channelName);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: const Color(0xFF16213E),
        foregroundColor: Colors.white,
        elevation: 0,
        titleSpacing: 0,
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.redAccent.withValues(alpha: 0.22),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.redAccent),
              ),
              child: Text(
                al.rtmpLiveBadge,
                style: const TextStyle(
                  color: Colors.redAccent,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    headerTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    nick.isNotEmpty
                        ? '${widget.channelName} · $nick'
                        : widget.channelName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: al.rtmpSyncLive,
            icon: _syncingNotifier.value
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.sync_rounded, size: 20),
            onPressed: (_syncingNotifier.value || _endedMessage != null)
                ? null
                : _syncToLive,
          ),
          IconButton(
            tooltip: al.rtmpCopyUrl,
            icon: const Icon(Icons.copy_rounded, size: 20),
            onPressed: _copyUrl,
          ),
          IconButton(
            tooltip: al.rtmpOpenExternal,
            icon: const Icon(Icons.open_in_new_rounded, size: 20),
            onPressed: _openExternal,
          ),
          if (widget.canStop)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: TextButton.icon(
                icon: const Icon(
                  Icons.stop_circle_outlined,
                  size: 18,
                  color: Colors.redAccent,
                ),
                label: Text(
                  al.rtmpStopStream,
                  style: const TextStyle(color: Colors.redAccent),
                ),
                onPressed: (_stopping || _endedMessage != null)
                    ? null
                    : _stopStream,
              ),
            ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Container(color: Colors.black, child: _buildLiveVideo()),
          if (_loading && _endedMessage == null && _error == null)
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFF1A1A2E),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFF2A2A4A)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      al.rtmpConnecting,
                      style: const TextStyle(color: Colors.white),
                    ),
                  ],
                ),
              ),
            ),
          if (_endedMessage != null || _error != null)
            Center(
              child: Container(
                constraints: const BoxConstraints(maxWidth: 420),
                margin: const EdgeInsets.all(24),
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: const Color(0xFF1A1A2E),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFF2A2A4A)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _endedMessage != null
                          ? Icons.sensors_off_rounded
                          : Icons.error_outline_rounded,
                      size: 32,
                      color: Colors.white70,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _endedMessage ?? _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        if (_endedMessage == null)
                          FilledButton(
                            onPressed: _syncingNotifier.value
                                ? null
                                : _syncToLive,
                            child: Text(al.rtmpRetry),
                          ),
                        OutlinedButton.icon(
                          onPressed: _copyUrl,
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          label: Text(al.rtmpCopyUrl),
                        ),
                        OutlinedButton.icon(
                          onPressed: _openExternal,
                          icon: const Icon(Icons.open_in_new_rounded, size: 16),
                          label: Text(al.rtmpOpenExternal),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildLiveVideo() {
    final al = AppLocalizations.of(context);
    final desktopTheme = MaterialDesktopVideoControlsThemeData(
      displaySeekBar: false,
      automaticallyImplySkipNextButton: false,
      automaticallyImplySkipPreviousButton: false,
      bottomButtonBar: [
        const MaterialDesktopPlayOrPauseButton(),
        const MaterialDesktopVolumeButton(),
        _RtmpElapsedIndicator(elapsed: _elapsedNotifier),
        _RtmpSyncButton(
          syncing: _syncingNotifier,
          tooltip: al.rtmpSyncLive,
          onPressed: _syncToLive,
        ),
        const Spacer(),
        const MaterialDesktopFullscreenButton(),
      ],
    );

    MaterialVideoControlsThemeData mobileTheme({required bool fullscreen}) {
      return MaterialVideoControlsThemeData(
        displaySeekBar: false,
        automaticallyImplySkipNextButton: false,
        automaticallyImplySkipPreviousButton: false,
        seekGesture: false,
        seekOnDoubleTap: false,
        primaryButtonBar: [
          const Spacer(),
          MaterialPlayOrPauseButton(iconSize: fullscreen ? 56.0 : 48.0),
          const Spacer(),
        ],
        bottomButtonBar: [
          _RtmpElapsedIndicator(elapsed: _elapsedNotifier),
          _RtmpSyncButton(
            syncing: _syncingNotifier,
            tooltip: al.rtmpSyncLive,
            onPressed: _syncToLive,
          ),
          const Spacer(),
          const MaterialFullscreenButton(),
        ],
        bottomButtonBarMargin: const EdgeInsets.only(
          left: 16.0,
          right: 8.0,
          bottom: 8.0,
        ),
      );
    }

    return MaterialDesktopVideoControlsTheme(
      normal: desktopTheme,
      fullscreen: desktopTheme,
      child: MaterialVideoControlsTheme(
        normal: mobileTheme(fullscreen: false),
        fullscreen: mobileTheme(fullscreen: true),
        child: Video(controller: _controller),
      ),
    );
  }
}

class _RtmpSyncButton extends StatelessWidget {
  final ValueListenable<bool> syncing;
  final String tooltip;
  final VoidCallback onPressed;

  const _RtmpSyncButton({
    required this.syncing,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: syncing,
      builder: (context, busy, _) {
        return IconButton(
          tooltip: tooltip,
          iconSize: 20,
          visualDensity: VisualDensity.compact,
          color: Colors.white,
          onPressed: busy ? null : onPressed,
          icon: busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.sync_rounded),
        );
      },
    );
  }
}

class _RtmpElapsedIndicator extends StatelessWidget {
  final ValueListenable<Duration> elapsed;

  const _RtmpElapsedIndicator({required this.elapsed});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Duration>(
      valueListenable: elapsed,
      builder: (context, value, _) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Text(
            formatRtmpElapsed(value),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        );
      },
    );
  }
}
