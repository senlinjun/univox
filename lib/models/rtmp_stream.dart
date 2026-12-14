/// Error codes returned by VoxCore's RTMP control plane.
abstract final class RtmpErrorCodes {
  static const int streamAlreadyActive = 4096;
  static const int streamNotFound = 4097;
  static const int invalidPassword = 4098;
  static const int rtmpDisabled = 4099;
  static const int notInChannel = 4100;
}

/// Active RTMP stream metadata attached to a channel.
class RtmpStreamInfo {
  final String streamId;
  final int channelId;
  final int publisherId;
  final String publisherUid;
  final String publisherNickname;
  final String title;
  final bool hasPassword;
  final int viewerCount;
  final int startedAt;

  const RtmpStreamInfo({
    required this.streamId,
    required this.channelId,
    required this.publisherId,
    required this.publisherUid,
    required this.publisherNickname,
    required this.title,
    required this.hasPassword,
    required this.viewerCount,
    required this.startedAt,
  });

  factory RtmpStreamInfo.fromJson(Map<String, dynamic> json) {
    return RtmpStreamInfo(
      streamId: (json['stream_id'] as String?) ?? '',
      channelId: (json['channel_id'] as num?)?.toInt() ?? 0,
      publisherId: (json['publisher_id'] as num?)?.toInt() ?? 0,
      publisherUid: (json['publisher_uid'] as String?) ?? '',
      publisherNickname: (json['publisher_nickname'] as String?) ?? '',
      title: (json['title'] as String?) ?? '',
      hasPassword: (json['has_password'] as bool?) ?? false,
      viewerCount: (json['viewer_count'] as num?)?.toInt() ?? 0,
      startedAt: (json['started_at'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Authorized publish or play RTMP ticket issued by the server.
class RtmpStreamTicket {
  final String streamId;
  final int channelId;
  final String app;
  final String streamKey;
  final String rtmpHost;
  final int rtmpPort;
  final String rtmpUrl;
  final bool hasPassword;
  final int? publisherId;
  final String? publisherNickname;
  final String? title;
  final int expiresInSecs;

  const RtmpStreamTicket({
    required this.streamId,
    required this.channelId,
    required this.app,
    required this.streamKey,
    required this.rtmpHost,
    required this.rtmpPort,
    required this.rtmpUrl,
    required this.hasPassword,
    this.publisherId,
    this.publisherNickname,
    this.title,
    this.expiresInSecs = 0,
  });

  /// OBS-friendly RTMP server URL without the stream key suffix.
  String get serverUrl => 'rtmp://$rtmpHost:$rtmpPort/$app';

  factory RtmpStreamTicket.fromJson(Map<String, dynamic> json) {
    return RtmpStreamTicket(
      streamId: (json['stream_id'] as String?) ?? '',
      channelId: (json['channel_id'] as num?)?.toInt() ?? 0,
      app: (json['app'] as String?) ?? 'live',
      streamKey: (json['stream_key'] as String?) ?? '',
      rtmpHost: (json['rtmp_host'] as String?) ?? '',
      rtmpPort: (json['rtmp_port'] as num?)?.toInt() ?? 1935,
      rtmpUrl: (json['rtmp_url'] as String?) ?? '',
      hasPassword: (json['has_password'] as bool?) ?? false,
      publisherId: (json['publisher_id'] as num?)?.toInt(),
      publisherNickname: json['publisher_nickname'] as String?,
      title: json['title'] as String?,
      expiresInSecs: (json['expires_in_secs'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Snapshot of the local RTMP push pipeline (video file or external OBS key).
class RtmpPushStatus {
  final bool active;
  final int channelId;
  final String streamId;
  final String title;
  final String filePath;
  final String fileName;
  final String rtmpUrl;
  final String app;
  final String streamKey;
  final bool hasPassword;
  final String mode;
  final String backend;
  final int elapsedMs;
  final int durationMs;
  final bool loopVideo;
  final String state;
  final String? error;
  final int expiresAtMs;
  final String itemId;

  const RtmpPushStatus({
    required this.active,
    required this.channelId,
    required this.streamId,
    required this.title,
    required this.filePath,
    required this.fileName,
    required this.rtmpUrl,
    required this.app,
    required this.streamKey,
    required this.hasPassword,
    required this.mode,
    required this.backend,
    required this.elapsedMs,
    required this.durationMs,
    required this.loopVideo,
    required this.state,
    this.error,
    this.expiresAtMs = 0,
    this.itemId = '',
  });

  static const RtmpPushStatus inactive = RtmpPushStatus(
    active: false,
    channelId: 0,
    streamId: '',
    title: '',
    filePath: '',
    fileName: '',
    rtmpUrl: '',
    app: '',
    streamKey: '',
    hasPassword: false,
    mode: '',
    backend: '',
    elapsedMs: 0,
    durationMs: 0,
    loopVideo: false,
    state: 'idle',
    expiresAtMs: 0,
    itemId: '',
  );

  bool get isStarting => active && state == 'starting';
  bool get isLive => active && state == 'live';
  bool get isExternal => mode == 'external';

  /// Remaining time before an external stream key reservation expires on the
  /// server, or `null` once live / inactive / unknown.
  Duration? remainingUntilExpiry({DateTime? now}) {
    if (!active || isLive || expiresAtMs <= 0) return null;
    final current = now ?? DateTime.now();
    final diff = DateTime.fromMillisecondsSinceEpoch(
      expiresAtMs,
    ).difference(current);
    return diff.isNegative ? Duration.zero : diff;
  }

  bool isExpired({DateTime? now}) {
    final rem = remainingUntilExpiry(now: now);
    return rem != null && rem == Duration.zero;
  }

  /// Progress in `[0.0, 1.0]` when [durationMs] > 0, else null.
  double? get progress {
    if (durationMs <= 0) return null;
    final ratio = elapsedMs / durationMs;
    if (ratio < 0) return 0.0;
    if (ratio > 1) return 1.0;
    return ratio;
  }

  factory RtmpPushStatus.fromJson(Map<String, dynamic> json) {
    return RtmpPushStatus(
      active: (json['active'] as bool?) ?? false,
      channelId: (json['channel_id'] as num?)?.toInt() ?? 0,
      streamId: (json['stream_id'] as String?) ?? '',
      title: (json['title'] as String?) ?? '',
      filePath: (json['file_path'] as String?) ?? '',
      fileName: (json['file_name'] as String?) ?? '',
      rtmpUrl: (json['rtmp_url'] as String?) ?? '',
      app: (json['app'] as String?) ?? '',
      streamKey: (json['stream_key'] as String?) ?? '',
      hasPassword: (json['has_password'] as bool?) ?? false,
      mode: (json['mode'] as String?) ?? '',
      backend: (json['backend'] as String?) ?? '',
      elapsedMs: (json['elapsed_ms'] as num?)?.toInt() ?? 0,
      durationMs: (json['duration_ms'] as num?)?.toInt() ?? 0,
      loopVideo: (json['loop_video'] as bool?) ?? false,
      state: (json['state'] as String?) ?? 'idle',
      error: json['error'] as String?,
      expiresAtMs: (json['expires_at_ms'] as num?)?.toInt() ?? 0,
      itemId: (json['item_id'] as String?) ?? '',
    );
  }
}

/// Broadcast notification emitted when an item in an RTMP URL push finishes.
class RtmpPushItemFinishedEvent {
  final int channelId;
  final String streamId;
  final String itemId;
  final bool ok;
  final String? error;

  const RtmpPushItemFinishedEvent({
    required this.channelId,
    required this.streamId,
    required this.itemId,
    required this.ok,
    this.error,
  });
}

/// Broadcast notification emitted when an active RTMP stream ends.
class RtmpStoppedEvent {
  final int channelId;
  final String streamId;
  final int publisherId;
  final String reason;
  final int? forcedBy;

  const RtmpStoppedEvent({
    required this.channelId,
    required this.streamId,
    required this.publisherId,
    required this.reason,
    this.forcedBy,
  });
}

/// Outcome of an asynchronous RTMP control-plane command.
class RtmpResult<T> {
  final bool ok;
  final T? data;
  final String? error;
  final int? errorCode;

  const RtmpResult._({required this.ok, this.data, this.error, this.errorCode});

  factory RtmpResult.success(T? data) => RtmpResult._(ok: true, data: data);

  factory RtmpResult.failure(String error, {int? errorCode}) =>
      RtmpResult._(ok: false, error: error, errorCode: errorCode);
}

/// Computes total elapsed live-stream playback duration by adding any non-negative
/// demuxer start offset (e.g., when joining a live RTMP stream mid-broadcast)
/// to the player's local playback position.
Duration computeRtmpElapsed({
  required Duration position,
  Duration startOffset = Duration.zero,
}) {
  final pos = position.isNegative ? Duration.zero : position;
  final start = startOffset.isNegative ? Duration.zero : startOffset;
  return start + pos;
}

/// Formats an elapsed playback duration as `MM:SS` under 1 hour and `H:MM:SS`
/// at or above 1 hour. Negative values clamp to `00:00`.
String formatRtmpElapsed(Duration elapsed) {
  final totalSeconds = elapsed.isNegative ? 0 : elapsed.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
}
