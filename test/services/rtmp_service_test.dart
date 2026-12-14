import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:univox/models/rtmp_stream.dart';
import 'package:univox/services/rtmp_service.dart';

void main() {
  group('RtmpService', () {
    test('syncFromNative loads streams and push status', () {
      final svc = RtmpService.forTest(
        getStreams: () => jsonEncode([
          {
            'stream_id': 's1',
            'channel_id': 5,
            'publisher_id': 12,
            'publisher_nickname': 'Alice',
            'title': 'Show',
            'has_password': true,
          },
        ]),
        getPushStatus: () => jsonEncode({
          'active': true,
          'channel_id': 5,
          'file_name': 'clip.mp4',
          'mode': 'file',
          'state': 'live',
          'elapsed_ms': 1000,
          'duration_ms': 4000,
        }),
      );

      svc.syncFromNative();
      final stream = svc.streamForChannel(5);
      expect(stream, isNotNull);
      expect(stream!.publisherNickname, 'Alice');
      expect(stream.hasPassword, isTrue);
      expect(svc.pushStatus.isLive, isTrue);
      expect(svc.pushStatus.fileName, 'clip.mp4');
      expect(svc.pushStatus.progress, closeTo(0.25, 1e-6));
    });

    test('handles stream_started and stream_stopped events', () async {
      final svc = RtmpService.forTest();
      final stopped = <RtmpStoppedEvent>[];
      final sub = svc.stoppedEvents.listen(stopped.add);
      addTearDown(sub.cancel);

      svc.handleEvent({
        'type': 'rtmp_stream_started',
        'stream': {
          'stream_id': 's2',
          'channel_id': 9,
          'publisher_id': 3,
          'publisher_nickname': 'Bob',
          'title': 'Gaming',
        },
      });
      expect(svc.streamForChannel(9)?.streamId, 's2');

      svc.handleEvent({
        'type': 'rtmp_stream_stopped',
        'channel_id': 9,
        'stream_id': 's2',
        'publisher_id': 3,
        'reason': 'ended by host',
        'forced_by': 1,
      });
      await pumpEventQueue();
      expect(svc.streamForChannel(9), isNull);
      expect(stopped, hasLength(1));
      expect(stopped.single.reason, 'ended by host');
      expect(stopped.single.forcedBy, 1);
    });

    test('resolves publishFile and requestPlayTicket completers', () async {
      late String capturedToken;
      final svc = RtmpService.forTest(
        publishFile: (cid, title, pw, path, loop, token) {
          capturedToken = token;
          return true;
        },
        playInit: (cid, pw, token) {
          capturedToken = token;
          return true;
        },
      );

      final pubFuture = svc.publishFile(
        channelId: 2,
        title: 'Demo',
        filePath: '/tmp/v.mp4',
        loopVideo: true,
      );
      svc.handleEvent({
        'type': 'rtmp_ticket',
        'token': capturedToken,
        'ok': true,
        'ticket': {
          'stream_id': 'pub-1',
          'channel_id': 2,
          'app': 'live',
          'stream_key': 'k1',
          'rtmp_host': '127.0.0.1',
          'rtmp_port': 1935,
          'rtmp_url': 'rtmp://127.0.0.1:1935/live/k1',
        },
      });
      final pubRes = await pubFuture;
      expect(pubRes.ok, isTrue);
      expect(pubRes.data?.streamKey, 'k1');

      final playFuture = svc.requestPlayTicket(channelId: 2, password: 'bad');
      svc.handleEvent({
        'type': 'rtmp_ticket',
        'token': capturedToken,
        'ok': false,
        'error': 'wrong password',
        'error_code': RtmpErrorCodes.invalidPassword,
      });
      final playRes = await playFuture;
      expect(playRes.ok, isFalse);
      expect(playRes.errorCode, RtmpErrorCodes.invalidPassword);
    });

    test('resolves stopStream and fails in-flight requests on reset', () async {
      late String capturedToken;
      final svc = RtmpService.forTest(
        stop: (cid, reason, token) {
          capturedToken = token;
          return true;
        },
        publishInit: (cid, title, pw, token) {
          capturedToken = token;
          return true;
        },
      );

      final stopFuture = svc.stopStream(channelId: 4);
      svc.handleEvent({'type': 'rtmp_op', 'token': capturedToken, 'ok': true});
      final stopRes = await stopFuture;
      expect(stopRes.ok, isTrue);

      svc.handleEvent({
        'type': 'rtmp_stream_started',
        'stream': {'stream_id': 's4', 'channel_id': 4},
      });
      final pendingExt = svc.publishExternal(channelId: 4);
      svc.reset();
      final extRes = await pendingExt;
      expect(extRes.ok, isFalse);
      expect(svc.streamForChannel(4), isNull);
    });

    test(
      'supports publishUrl, switchUrl, and pushItemFinishedEvents',
      () async {
        late String capturedToken;
        late String switchedJson;
        final svc = RtmpService.forTest(
          publishUrl: (cid, title, pw, specJson, token) {
            capturedToken = token;
            return true;
          },
          switchUrl: (cid, specJson) {
            switchedJson = specJson;
            return true;
          },
        );

        final finished = <RtmpPushItemFinishedEvent>[];
        final sub = svc.pushItemFinishedEvents.listen(finished.add);
        addTearDown(sub.cancel);

        final pubFuture = svc.publishUrl(
          channelId: 3,
          title: 'Part 1',
          spec: {
            'item_id': 'bv1:111',
            'video_urls': ['https://example.com/v1.m4s'],
            'audio_urls': ['https://example.com/a1.m4s'],
          },
        );
        svc.handleEvent({
          'type': 'rtmp_ticket',
          'token': capturedToken,
          'ok': true,
          'ticket': {
            'stream_id': 's_url',
            'channel_id': 3,
            'app': 'live',
            'stream_key': 'k_url',
            'rtmp_host': '127.0.0.1',
            'rtmp_port': 1935,
            'rtmp_url': 'rtmp://127.0.0.1:1935/live/k_url',
          },
        });
        final pubRes = await pubFuture;
        expect(pubRes.ok, isTrue);

        svc.handleEvent({
          'type': 'rtmp_push_item_finished',
          'channel_id': 3,
          'stream_id': 's_url',
          'item_id': 'bv1:111',
          'ok': true,
        });
        await pumpEventQueue();
        expect(finished, hasLength(1));
        expect(finished.single.itemId, 'bv1:111');
        expect(finished.single.ok, isTrue);

        final switched = svc.switchUrl(
          channelId: 3,
          spec: {
            'item_id': 'bv1:222',
            'video_urls': ['https://example.com/v2.m4s'],
          },
        );
        expect(switched, isTrue);
        expect(jsonDecode(switchedJson)['item_id'], 'bv1:222');
      },
    );
  });
}
