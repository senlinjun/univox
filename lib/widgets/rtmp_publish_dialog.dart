import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/rtmp_stream.dart';
import '../services/rtmp_service.dart';

/// Maps VoxCore RTMP control error codes (`4096..4100`) to localized messages.
String rtmpErrorMessage(AppLocalizations al, int? code, String? fallback) {
  switch (code) {
    case RtmpErrorCodes.streamAlreadyActive:
      return al.rtmpErrAlreadyActive;
    case RtmpErrorCodes.streamNotFound:
      return al.rtmpErrNotFound;
    case RtmpErrorCodes.invalidPassword:
      return al.rtmpErrInvalidPassword;
    case RtmpErrorCodes.rtmpDisabled:
      return al.rtmpErrDisabled;
    case RtmpErrorCodes.notInChannel:
      return al.rtmpErrNotInChannel;
    default:
      if (fallback != null && fallback.isNotEmpty) return fallback;
      return al.rtmpErrNotFound;
  }
}

Future<void> showRtmpPublishDialog(
  BuildContext context, {
  required int channelId,
  required String channelName,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) =>
        RtmpPublishDialog(channelId: channelId, channelName: channelName),
  );
}

class RtmpPublishDialog extends StatefulWidget {
  final int channelId;
  final String channelName;

  const RtmpPublishDialog({
    super.key,
    required this.channelId,
    required this.channelName,
  });

  @override
  State<RtmpPublishDialog> createState() => _RtmpPublishDialogState();
}

enum _PublishMode { videoFile, externalTool }

class _RtmpPublishDialogState extends State<RtmpPublishDialog> {
  final _titleCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();

  _PublishMode _mode = _PublishMode.videoFile;
  String? _filePath;
  String? _fileName;
  bool _loopVideo = false;
  bool _busy = false;
  String? _error;
  RtmpStreamTicket? _externalTicket;
  DateTime? _ticketExpiresAt;
  Timer? _expiryTimer;

  @override
  void dispose() {
    _expiryTimer?.cancel();
    _titleCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickVideo() async {
    try {
      PlatformFile? file;
      try {
        file = await FilePicker.pickFile(type: FileType.video);
      } catch (_) {
        file = await FilePicker.pickFile(
          type: FileType.custom,
          allowedExtensions: const [
            'mp4',
            'flv',
            'mkv',
            'mov',
            'webm',
            'avi',
            'ts',
          ],
        );
      }
      if (file == null) return;
      final path = file.path;
      if (path == null || path.isEmpty) return;
      if (!mounted) return;
      setState(() {
        _filePath = path;
        _fileName = file!.name.isNotEmpty
            ? file.name
            : path.split(Platform.pathSeparator).last;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  Future<void> _startVideoPush() async {
    final path = _filePath;
    if (path == null || path.isEmpty) return;
    final al = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    final res = await RtmpService.instance.publishFile(
      channelId: widget.channelId,
      title: _titleCtrl.text.trim(),
      password: _passwordCtrl.text,
      filePath: path,
      loopVideo: _loopVideo,
    );
    if (!mounted) return;
    if (res.ok) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = rtmpErrorMessage(al, res.errorCode, res.error);
    });
  }

  void _startExpiryTimer(int expiresInSecs) {
    _expiryTimer?.cancel();
    if (expiresInSecs <= 0) {
      _ticketExpiresAt = null;
      return;
    }
    _ticketExpiresAt = DateTime.now().add(Duration(seconds: expiresInSecs));
    _expiryTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_isTicketExpired) {
        t.cancel();
      }
      setState(() {});
    });
  }

  Duration? get _remainingExpiry {
    final expiresAt = _ticketExpiresAt;
    if (expiresAt == null) return null;
    final diff = expiresAt.difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  bool get _isTicketExpired {
    final rem = _remainingExpiry;
    return rem != null && rem == Duration.zero;
  }

  Future<void> _generateExternalTicket({bool clearExisting = false}) async {
    final al = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    if (clearExisting && _externalTicket != null) {
      await RtmpService.instance.stopStream(channelId: widget.channelId);
    }
    final res = await RtmpService.instance.publishExternal(
      channelId: widget.channelId,
      title: _titleCtrl.text.trim(),
      password: _passwordCtrl.text,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res.ok && res.data != null) {
        _externalTicket = res.data;
        _startExpiryTimer(res.data!.expiresInSecs);
      } else {
        _error = rtmpErrorMessage(al, res.errorCode, res.error);
      }
    });
  }

  Future<void> _stopExternal() async {
    final al = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    final res = await RtmpService.instance.stopStream(
      channelId: widget.channelId,
    );
    if (!mounted) return;
    if (res.ok) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = res.error ?? al.rtmpErrNotFound;
    });
  }

  void _copyField(String value) {
    Clipboard.setData(ClipboardData(text: value));
    final al = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(al.rtmpCopied),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Widget _modeButton(_PublishMode mode, IconData icon, String label) {
    final selected = _mode == mode;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: _busy || _externalTicket != null
            ? null
            : () => setState(() {
                _mode = mode;
                _error = null;
              }),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: selected
                ? Colors.blueAccent.withValues(alpha: 0.22)
                : const Color(0xFF16213E),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected ? Colors.blueAccent : const Color(0xFF2A2A4A),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                selected ? Icons.check_rounded : icon,
                size: 14,
                color: selected ? Colors.blueAccent : Colors.white70,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? Colors.white : Colors.white70,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _copyRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        decoration: BoxDecoration(
          color: const Color(0xFF16213E),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: const Color(0xFF2A2A4A)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: const TextStyle(color: Colors.grey, fontSize: 12),
                  ),
                  const SizedBox(height: 2),
                  SelectableText(
                    value,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.copy_rounded, size: 17),
              color: Colors.white70,
              onPressed: () => _copyField(value),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final ticket = _externalTicket;
    return AlertDialog(
      backgroundColor: const Color(0xFF1A1A2E),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            al.rtmpPublishTitle,
            style: const TextStyle(color: Colors.white),
          ),
          const SizedBox(height: 2),
          Text(
            widget.channelName,
            style: const TextStyle(color: Colors.grey, fontSize: 13),
          ),
        ],
      ),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _modeButton(
                    _PublishMode.videoFile,
                    Icons.movie_outlined,
                    al.rtmpTabVideoFile,
                  ),
                  const SizedBox(width: 8),
                  _modeButton(
                    _PublishMode.externalTool,
                    Icons.sensors_rounded,
                    al.rtmpTabExternal,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              if (ticket == null) ...[
                TextField(
                  controller: _titleCtrl,
                  enabled: !_busy,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: al.rtmpStreamTitle,
                    filled: true,
                    fillColor: const Color(0xFF16213E),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _passwordCtrl,
                  enabled: !_busy,
                  obscureText: true,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: al.rtmpStreamPassword,
                    filled: true,
                    fillColor: const Color(0xFF16213E),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (_mode == _PublishMode.videoFile) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF16213E),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFF2A2A4A)),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.video_file_outlined,
                        size: 20,
                        color: Colors.white70,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _fileName ?? al.rtmpNoFileSelected,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            color: _fileName != null
                                ? Colors.white
                                : Colors.grey,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _pickVideo,
                        child: Text(al.rtmpPickVideoFile),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  value: _loopVideo,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _loopVideo = v),
                  title: Text(
                    al.rtmpLoopVideo,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
              ] else if (ticket != null) ...[
                ListenableBuilder(
                  listenable: RtmpService.instance,
                  builder: (context, _) {
                    final push = RtmpService.instance.pushStatus;
                    final isLive =
                        push.isLive && push.streamId == ticket.streamId;
                    final remaining = _remainingExpiry;
                    final expired = !isLive && remaining == Duration.zero;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (isLive) ...[
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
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
                          ),
                          const SizedBox(height: 10),
                        ] else ...[
                          Text(
                            al.rtmpExternalReadyHint,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12.5,
                            ),
                          ),
                          if (remaining != null) ...[
                            const SizedBox(height: 8),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      (expired
                                              ? Colors.redAccent
                                              : Colors.blueAccent)
                                          .withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: expired
                                        ? Colors.redAccent
                                        : Colors.blueAccent,
                                  ),
                                ),
                                child: Text(
                                  expired
                                      ? al.rtmpKeyExpired
                                      : al.rtmpExpiresIn(
                                          formatRtmpElapsed(remaining),
                                        ),
                                  style: TextStyle(
                                    color: expired
                                        ? Colors.redAccent
                                        : Colors.white,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                        ],
                        _copyRow(al.rtmpServerUrl, ticket.serverUrl),
                        _copyRow(al.rtmpStreamKey, ticket.streamKey),
                        _copyRow(al.rtmpFullUrl, ticket.rtmpUrl),
                      ],
                    );
                  },
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: const TextStyle(
                    color: Colors.redAccent,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (ticket == null) ...[
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: Text(al.cancel),
          ),
          if (_mode == _PublishMode.videoFile)
            FilledButton(
              onPressed: (!_busy && _filePath != null) ? _startVideoPush : null,
              child: Text(al.rtmpStartPush),
            )
          else
            FilledButton(
              onPressed: _busy ? null : _generateExternalTicket,
              child: Text(al.rtmpGenerateKey),
            ),
        ] else ...[
          TextButton(
            onPressed: _busy ? null : _stopExternal,
            child: Text(
              al.rtmpStopStream,
              style: const TextStyle(color: Colors.redAccent),
            ),
          ),
          if (_isTicketExpired)
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _generateExternalTicket(clearExisting: true),
              child: Text(al.rtmpRegenerateKey),
            )
          else
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(al.gotIt),
            ),
        ],
      ],
    );
  }
}
