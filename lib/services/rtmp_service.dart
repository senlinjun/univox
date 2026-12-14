import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/rtmp_stream.dart';
import 'ts_ffi.dart';

/// Native/test hooks backing [RtmpService] so pure-Dart unit tests never load
/// the FFI dynamic library.
typedef RtmpGetStreamsFn = String Function();
typedef RtmpRefreshStreamsFn = bool Function();
typedef RtmpPublishInitFn =
    bool Function(int channelId, String title, String password, String token);
typedef RtmpPublishFileFn =
    bool Function(
      int channelId,
      String title,
      String password,
      String filePath,
      bool loopVideo,
      String token,
    );
typedef RtmpPublishUrlFn =
    bool Function(
      int channelId,
      String title,
      String password,
      String specJson,
      String token,
    );
typedef RtmpSwitchUrlFn = bool Function(int channelId, String specJson);
typedef RtmpPlayInitFn =
    bool Function(int channelId, String password, String token);
typedef RtmpStopFn = bool Function(int channelId, String reason, String token);
typedef RtmpGetPushStatusFn = String Function();

/// Coordinates active channel RTMP streams, local video/external push state,
/// and request-response completers across FFI events.
class RtmpService extends ChangeNotifier {
  static final RtmpService instance = RtmpService._();

  static const Duration _opTimeout = Duration(seconds: 10);

  final RtmpGetStreamsFn _getStreamsFn;
  final RtmpRefreshStreamsFn _refreshStreamsFn;
  final RtmpPublishInitFn _publishInitFn;
  final RtmpPublishFileFn _publishFileFn;
  final RtmpPublishUrlFn _publishUrlFn;
  final RtmpSwitchUrlFn _switchUrlFn;
  final RtmpPlayInitFn _playInitFn;
  final RtmpStopFn _stopFn;
  final RtmpGetPushStatusFn _getPushStatusFn;

  int _seq = 0;
  final Map<int, RtmpStreamInfo> _streamsByChannel = <int, RtmpStreamInfo>{};
  RtmpPushStatus _pushStatus = RtmpPushStatus.inactive;

  final Map<String, Completer<RtmpResult<RtmpStreamTicket>>> _pendingTickets =
      <String, Completer<RtmpResult<RtmpStreamTicket>>>{};
  final Map<String, Completer<RtmpResult<void>>> _pendingOps =
      <String, Completer<RtmpResult<void>>>{};

  final StreamController<RtmpStoppedEvent> _stoppedController =
      StreamController<RtmpStoppedEvent>.broadcast();
  final StreamController<RtmpPushItemFinishedEvent>
  _pushItemFinishedController =
      StreamController<RtmpPushItemFinishedEvent>.broadcast();

  RtmpService._()
    : _getStreamsFn = TsNative.rtmpGetStreams,
      _refreshStreamsFn = TsNative.rtmpRefreshStreams,
      _publishInitFn = TsNative.rtmpPublishInit,
      _publishFileFn = TsNative.rtmpPublishFile,
      _publishUrlFn = TsNative.rtmpPublishUrl,
      _switchUrlFn = TsNative.rtmpSwitchUrl,
      _playInitFn = TsNative.rtmpPlayInit,
      _stopFn = TsNative.rtmpStop,
      _getPushStatusFn = TsNative.rtmpGetPushStatus;

  @visibleForTesting
  RtmpService.forTest({
    RtmpGetStreamsFn? getStreams,
    RtmpRefreshStreamsFn? refreshStreams,
    RtmpPublishInitFn? publishInit,
    RtmpPublishFileFn? publishFile,
    RtmpPublishUrlFn? publishUrl,
    RtmpSwitchUrlFn? switchUrl,
    RtmpPlayInitFn? playInit,
    RtmpStopFn? stop,
    RtmpGetPushStatusFn? getPushStatus,
  }) : _getStreamsFn = getStreams ?? (() => '[]'),
       _refreshStreamsFn = refreshStreams ?? (() => true),
       _publishInitFn = publishInit ?? ((_, _, _, _) => true),
       _publishFileFn = publishFile ?? ((_, _, _, _, _, _) => true),
       _publishUrlFn = publishUrl ?? ((_, _, _, _, _) => true),
       _switchUrlFn = switchUrl ?? ((_, _) => true),
       _playInitFn = playInit ?? ((_, _, _) => true),
       _stopFn = stop ?? ((_, _, _) => true),
       _getPushStatusFn =
           getPushStatus ??
           (() => jsonEncode({
             'active': false,
             'channel_id': 0,
             'stream_id': '',
             'title': '',
             'file_path': '',
             'file_name': '',
             'rtmp_url': '',
             'app': '',
             'stream_key': '',
             'has_password': false,
             'mode': '',
             'backend': '',
             'elapsed_ms': 0,
             'duration_ms': 0,
             'loop_video': false,
             'state': 'idle',
             'error': null,
           }));

  UnmodifiableMapView<int, RtmpStreamInfo> get streamsByChannel =>
      UnmodifiableMapView<int, RtmpStreamInfo>(_streamsByChannel);

  RtmpPushStatus get pushStatus => _pushStatus;

  Stream<RtmpStoppedEvent> get stoppedEvents => _stoppedController.stream;

  Stream<RtmpPushItemFinishedEvent> get pushItemFinishedEvents =>
      _pushItemFinishedController.stream;

  RtmpStreamInfo? streamForChannel(int channelId) =>
      _streamsByChannel[channelId];

  String _nextToken(String prefix) => '${prefix}_${++_seq}';

  /// Pulls the current cached RTMP stream map and local push state from Rust.
  void syncFromNative() {
    var changed = false;
    try {
      final raw = _getStreamsFn();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        _streamsByChannel.clear();
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final info = RtmpStreamInfo.fromJson(item);
            if (info.channelId > 0) {
              _streamsByChannel[info.channelId] = info;
            }
          }
        }
        changed = true;
      }
    } catch (_) {}

    try {
      final rawStatus = _getPushStatusFn();
      final decodedStatus = jsonDecode(rawStatus);
      if (decodedStatus is Map<String, dynamic>) {
        _pushStatus = RtmpPushStatus.fromJson(decodedStatus);
        changed = true;
      }
    } catch (_) {}

    if (changed) notifyListeners();
  }

  /// Requests the server to push the latest RTMP stream list.
  bool refreshStreams() => _refreshStreamsFn();

  /// Dispatches an event emitted from `ts_poll_events`.
  void handleEvent(Map<String, dynamic> event) {
    switch (event['type'] as String?) {
      case 'rtmp_streams_updated':
        syncFromNative();
        break;

      case 'rtmp_stream_started':
        final raw = event['stream'];
        if (raw is Map<String, dynamic>) {
          final info = RtmpStreamInfo.fromJson(raw);
          if (info.channelId > 0) {
            _streamsByChannel[info.channelId] = info;
            notifyListeners();
          }
        }
        break;

      case 'rtmp_stream_stopped':
        final cid = (event['channel_id'] as num?)?.toInt() ?? 0;
        final streamId = (event['stream_id'] as String?) ?? '';
        final publisherId = (event['publisher_id'] as num?)?.toInt() ?? 0;
        final reason = (event['reason'] as String?) ?? '';
        final forcedBy = (event['forced_by'] as num?)?.toInt();
        final removed = _streamsByChannel.remove(cid);
        _stoppedController.add(
          RtmpStoppedEvent(
            channelId: cid,
            streamId: streamId,
            publisherId: publisherId,
            reason: reason,
            forcedBy: forcedBy,
          ),
        );
        if (removed != null) notifyListeners();
        break;

      case 'rtmp_ticket':
        final token = (event['token'] as String?) ?? '';
        final completer = _pendingTickets.remove(token);
        if (completer == null || completer.isCompleted) break;
        final ok = (event['ok'] as bool?) ?? false;
        if (ok && event['ticket'] is Map<String, dynamic>) {
          final ticket = RtmpStreamTicket.fromJson(
            event['ticket'] as Map<String, dynamic>,
          );
          completer.complete(RtmpResult<RtmpStreamTicket>.success(ticket));
        } else {
          final err = (event['error'] as String?) ?? 'RTMP request failed';
          final code = (event['error_code'] as num?)?.toInt();
          completer.complete(
            RtmpResult<RtmpStreamTicket>.failure(err, errorCode: code),
          );
        }
        break;

      case 'rtmp_op':
        final token = (event['token'] as String?) ?? '';
        final completer = _pendingOps.remove(token);
        if (completer == null || completer.isCompleted) break;
        final ok = (event['ok'] as bool?) ?? false;
        if (ok) {
          completer.complete(RtmpResult<void>.success(null));
        } else {
          final err = (event['error'] as String?) ?? 'RTMP operation failed';
          completer.complete(RtmpResult<void>.failure(err));
        }
        break;

      case 'rtmp_push_state':
        final rawStatus = event['status'];
        if (rawStatus is Map<String, dynamic>) {
          _pushStatus = RtmpPushStatus.fromJson(rawStatus);
          notifyListeners();
        }
        break;

      case 'rtmp_push_item_finished':
        _pushItemFinishedController.add(
          RtmpPushItemFinishedEvent(
            channelId: (event['channel_id'] as num?)?.toInt() ?? 0,
            streamId: (event['stream_id'] as String?) ?? '',
            itemId: (event['item_id'] as String?) ?? '',
            ok: (event['ok'] as bool?) ?? false,
            error: event['error'] as String?,
          ),
        );
        break;
    }
  }

  Future<RtmpResult<RtmpStreamTicket>> publishExternal({
    required int channelId,
    String title = '',
    String password = '',
  }) async {
    final token = _nextToken('pub_ext');
    final completer = Completer<RtmpResult<RtmpStreamTicket>>();
    _pendingTickets[token] = completer;
    if (!_publishInitFn(channelId, title, password, token)) {
      _pendingTickets.remove(token);
      return RtmpResult<RtmpStreamTicket>.failure('Not connected');
    }
    return _awaitTicket(token, completer);
  }

  Future<RtmpResult<RtmpStreamTicket>> publishFile({
    required int channelId,
    String title = '',
    String password = '',
    required String filePath,
    bool loopVideo = false,
  }) async {
    final token = _nextToken('pub_file');
    final completer = Completer<RtmpResult<RtmpStreamTicket>>();
    _pendingTickets[token] = completer;
    if (!_publishFileFn(
      channelId,
      title,
      password,
      filePath,
      loopVideo,
      token,
    )) {
      _pendingTickets.remove(token);
      return RtmpResult<RtmpStreamTicket>.failure('Not connected');
    }
    return _awaitTicket(token, completer);
  }

  Future<RtmpResult<RtmpStreamTicket>> publishUrl({
    required int channelId,
    String title = '',
    String password = '',
    required Map<String, dynamic> spec,
  }) async {
    final token = _nextToken('pub_url');
    final completer = Completer<RtmpResult<RtmpStreamTicket>>();
    _pendingTickets[token] = completer;
    if (!_publishUrlFn(channelId, title, password, jsonEncode(spec), token)) {
      _pendingTickets.remove(token);
      return RtmpResult<RtmpStreamTicket>.failure('Not connected');
    }
    return _awaitTicket(token, completer);
  }

  bool switchUrl({required int channelId, required Map<String, dynamic> spec}) {
    return _switchUrlFn(channelId, jsonEncode(spec));
  }

  Future<RtmpResult<RtmpStreamTicket>> requestPlayTicket({
    required int channelId,
    String password = '',
  }) async {
    final token = _nextToken('play');
    final completer = Completer<RtmpResult<RtmpStreamTicket>>();
    _pendingTickets[token] = completer;
    if (!_playInitFn(channelId, password, token)) {
      _pendingTickets.remove(token);
      return RtmpResult<RtmpStreamTicket>.failure('Not connected');
    }
    return _awaitTicket(token, completer);
  }

  Future<RtmpResult<void>> stopStream({
    required int channelId,
    String reason = '',
  }) async {
    final token = _nextToken('stop');
    final completer = Completer<RtmpResult<void>>();
    _pendingOps[token] = completer;
    if (!_stopFn(channelId, reason, token)) {
      _pendingOps.remove(token);
      return RtmpResult<void>.failure('Not connected');
    }
    try {
      return await completer.future.timeout(_opTimeout);
    } on TimeoutException {
      _pendingOps.remove(token);
      return RtmpResult<void>.failure('Timed out');
    }
  }

  Future<RtmpResult<RtmpStreamTicket>> _awaitTicket(
    String token,
    Completer<RtmpResult<RtmpStreamTicket>> completer,
  ) async {
    try {
      return await completer.future.timeout(_opTimeout);
    } on TimeoutException {
      _pendingTickets.remove(token);
      return RtmpResult<RtmpStreamTicket>.failure('Timed out');
    }
  }

  /// Clears state on disconnect and fails any in-flight completers cleanly.
  void reset() {
    for (final c in _pendingTickets.values) {
      if (!c.isCompleted) {
        c.complete(RtmpResult<RtmpStreamTicket>.failure('Disconnected'));
      }
    }
    _pendingTickets.clear();

    for (final c in _pendingOps.values) {
      if (!c.isCompleted) {
        c.complete(RtmpResult<void>.failure('Disconnected'));
      }
    }
    _pendingOps.clear();

    final hadState = _streamsByChannel.isNotEmpty || _pushStatus.active;
    _streamsByChannel.clear();
    _pushStatus = RtmpPushStatus.inactive;
    if (hadState) notifyListeners();
  }
}
