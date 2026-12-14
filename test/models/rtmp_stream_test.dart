import 'package:flutter_test/flutter_test.dart';

import 'package:univox/models/rtmp_stream.dart';

void main() {
  group('RtmpStreamInfo.fromJson', () {
    test('parses full payload cleanly', () {
      final info = RtmpStreamInfo.fromJson({
        'stream_id': 's-123',
        'channel_id': 7,
        'publisher_id': 42,
        'publisher_uid': 'uid-abc',
        'publisher_nickname': 'Alice',
        'title': 'Movie Night',
        'has_password': true,
        'viewer_count': 5,
        'started_at': 1700000000,
      });
      expect(info.streamId, 's-123');
      expect(info.channelId, 7);
      expect(info.publisherId, 42);
      expect(info.publisherUid, 'uid-abc');
      expect(info.publisherNickname, 'Alice');
      expect(info.title, 'Movie Night');
      expect(info.hasPassword, isTrue);
      expect(info.viewerCount, 5);
      expect(info.startedAt, 1700000000);
    });

    test('applies safe defaults for missing fields', () {
      final info = RtmpStreamInfo.fromJson(const {});
      expect(info.streamId, '');
      expect(info.channelId, 0);
      expect(info.publisherId, 0);
      expect(info.hasPassword, isFalse);
      expect(info.viewerCount, 0);
    });
  });

  group('RtmpStreamTicket', () {
    test('derives OBS serverUrl from host, port, and app', () {
      final ticket = RtmpStreamTicket.fromJson({
        'stream_id': 's-9',
        'channel_id': 3,
        'app': 'live',
        'stream_key': 'pub_secret',
        'rtmp_host': '192.168.1.10',
        'rtmp_port': 1935,
        'rtmp_url': 'rtmp://192.168.1.10:1935/live/pub_secret',
        'has_password': false,
        'publisher_id': 11,
        'publisher_nickname': 'Bob',
        'title': 'Demo',
        'expires_in_secs': 300,
      });
      expect(ticket.serverUrl, 'rtmp://192.168.1.10:1935/live');
      expect(ticket.streamKey, 'pub_secret');
      expect(ticket.publisherNickname, 'Bob');
      expect(ticket.title, 'Demo');
      expect(ticket.expiresInSecs, 300);
    });
  });

  group('RtmpPushStatus', () {
    test('computes state flags and clamped progress', () {
      final live = RtmpPushStatus.fromJson({
        'active': true,
        'channel_id': 4,
        'stream_id': 's-4',
        'title': 'Clip',
        'file_path': '/tmp/demo.mp4',
        'file_name': 'demo.mp4',
        'rtmp_url': 'rtmp://host:1935/live/key',
        'app': 'live',
        'stream_key': 'key',
        'has_password': false,
        'mode': 'file',
        'backend': 'mp4-native',
        'elapsed_ms': 15000,
        'duration_ms': 30000,
        'loop_video': true,
        'state': 'live',
      });
      expect(live.isLive, isTrue);
      expect(live.isStarting, isFalse);
      expect(live.isExternal, isFalse);
      expect(live.progress, closeTo(0.5, 1e-6));

      final ext = RtmpPushStatus.fromJson({
        'active': true,
        'mode': 'external',
        'state': 'starting',
        'elapsed_ms': 5000,
        'duration_ms': 0,
      });
      expect(ext.isStarting, isTrue);
      expect(ext.isExternal, isTrue);
      expect(ext.progress, isNull);
    });
  });

  group('RtmpErrorCodes', () {
    test('matches VoxCore protocol error constants', () {
      expect(RtmpErrorCodes.streamAlreadyActive, 4096);
      expect(RtmpErrorCodes.streamNotFound, 4097);
      expect(RtmpErrorCodes.invalidPassword, 4098);
      expect(RtmpErrorCodes.rtmpDisabled, 4099);
      expect(RtmpErrorCodes.notInChannel, 4100);
    });
  });

  group('RTMP live elapsed helpers', () {
    test('computeRtmpElapsed adds startOffset to playback position', () {
      expect(
        computeRtmpElapsed(position: const Duration(seconds: 12)),
        const Duration(seconds: 12),
      );
      expect(
        computeRtmpElapsed(
          position: const Duration(seconds: 5),
          startOffset: const Duration(seconds: 90),
        ),
        const Duration(seconds: 95),
      );
      expect(
        computeRtmpElapsed(
          position: const Duration(seconds: -4),
          startOffset: const Duration(seconds: -2),
        ),
        Duration.zero,
      );
    });

    test('formatRtmpElapsed formats MM:SS and H:MM:SS cleanly', () {
      expect(formatRtmpElapsed(const Duration(seconds: -3)), '00:00');
      expect(formatRtmpElapsed(Duration.zero), '00:00');
      expect(formatRtmpElapsed(const Duration(seconds: 45)), '00:45');
      expect(formatRtmpElapsed(const Duration(seconds: 92)), '01:32');
      expect(
        formatRtmpElapsed(const Duration(hours: 1, minutes: 5, seconds: 9)),
        '1:05:09',
      );
    });

    test('RtmpPushStatus computes remainingUntilExpiry and isExpired', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1_700_000_000_000);
      final waiting = RtmpPushStatus.fromJson({
        'active': true,
        'mode': 'external',
        'state': 'waiting',
        'expires_at_ms': now.millisecondsSinceEpoch + 125_000,
      });
      expect(
        waiting.remainingUntilExpiry(now: now),
        const Duration(seconds: 125),
      );
      expect(waiting.isExpired(now: now), isFalse);

      final afterExpiry = now.add(const Duration(seconds: 130));
      expect(waiting.remainingUntilExpiry(now: afterExpiry), Duration.zero);
      expect(waiting.isExpired(now: afterExpiry), isTrue);

      final live = RtmpPushStatus.fromJson({
        'active': true,
        'mode': 'external',
        'state': 'live',
        'expires_at_ms': now.millisecondsSinceEpoch + 125_000,
      });
      expect(live.remainingUntilExpiry(now: now), isNull);
      expect(live.isExpired(now: now), isFalse);

      final noExpiry = RtmpPushStatus.fromJson({
        'active': true,
        'mode': 'external',
        'state': 'waiting',
      });
      expect(noExpiry.remainingUntilExpiry(now: now), isNull);
    });
  });
}
