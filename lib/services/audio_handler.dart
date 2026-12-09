import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../models/station.dart';
import 'diag_log.dart';

/// Runs inside audio_service so playback continues in the background, with
/// controls in the notification, on the lock screen, on the home-screen
/// widget and in Android Auto.
///
/// Live streams drop (network switch, tunnel, server hiccup). While the user
/// wants audio ([_wantPlaying]) the handler reconnects on its own with
/// backoff, and keeps reporting "playing / buffering" so Android doesn't
/// kill the background service in the meantime.
class RadioAudioHandler extends BaseAudioHandler {
  final AudioPlayer _player = AudioPlayer();
  Station? current;

  // Sleep timer
  Timer? _sleepTimer;
  DateTime? sleepAt;

  // Reconnect state
  bool _wantPlaying = false;
  Timer? _retryTimer;
  Timer? _stallTimer;
  int _retries = 0;
  DateTime? _pausedAt;
  static const _retryDelays = [1, 2, 4, 8, 15, 30]; // seconds
  static const _maxRetries = 45; // ~20 minutes, then give up
  final ValueNotifier<bool> reconnecting = ValueNotifier(false);

  /// Stations that next / previous move through (the dial's list, or the
  /// Android Auto folder the station was picked from).
  List<Station> queueList = [];

  // Wired up in main(): where stations come from and what to do on play.
  List<Station> Function()? favoritesProvider;
  Future<List<Station>> Function()? egyptProvider;
  Station? Function()? lastStationProvider;
  void Function(Station)? onStationPlayed;

  RadioAudioHandler() {
    _player.playbackEventStream.listen(
      (_) => _emit(),
      onError: (Object e, StackTrace __) {
        DiagLog.add('player error: $e');
        _scheduleReconnect('error');
        _emit();
      },
    );
    _player.playingStream.listen((_) => _emit());
    _player.processingStateStream.listen(_onProcessingState);
  }

  // ---------------------------------------------------------------- playback

  /// User picked a station. Throws if it can't be loaded at all.
  Future<void> playStation(Station s) async {
    DiagLog.add('playStation: ${s.name} ${s.url}');
    _cancelReconnect();
    _wantPlaying = true;
    _retries = 0;
    current = s;
    mediaItem.add(_toMediaItem(s, 'now'));
    onStationPlayed?.call(s);
    try {
      await _load(s);
    } on PlayerException catch (e) {
      DiagLog.add('PlayerException ${e.code}: ${e.message}');
      _wantPlaying = false;
      await _player.stop();
      throw Exception('المحطة دي مش شغالة دلوقتي (${e.code})');
    } on PlayerInterruptedException {
      // Another station was selected while this one was loading — fine.
    }
  }

  Future<void> _load(Station s) async {
    final load = _player.setAudioSource(AudioSource.uri(Uri.parse(s.url)));
    // Start right away (play() completes only when playback stops, so don't
    // await it). Reporting "playing" early lets the background service start
    // quickly, which Android requires when started from a widget or the car.
    unawaited(_player.play());
    await load;
  }

  @override
  Future<void> play() async {
    final s = current ?? lastStationProvider?.call();
    if (s == null) return;
    final staleSeconds = _pausedAt == null
        ? 0
        : DateTime.now().difference(_pausedAt!).inSeconds;
    if (current == null ||
        _player.processingState == ProcessingState.idle ||
        staleSeconds > 30) {
      // Live streams: reconnect instead of resuming an old buffer.
      try {
        await playStation(s);
      } catch (e) {
        DiagLog.add('play() failed: $e');
      }
    } else {
      _wantPlaying = true;
      unawaited(_player.play());
    }
    _pausedAt = null;
  }

  @override
  Future<void> pause() async {
    _wantPlaying = false;
    _cancelReconnect();
    _pausedAt = DateTime.now();
    await _player.pause();
    _emit();
  }

  @override
  Future<void> stop() async {
    DiagLog.add('stop()');
    _wantPlaying = false;
    _cancelReconnect();
    cancelSleepTimer();
    await _player.stop();
    await super.stop();
  }

  @override
  Future<void> skipToNext() => _skip(1);

  @override
  Future<void> skipToPrevious() => _skip(-1);

  Future<void> _skip(int step) async {
    if (queueList.isEmpty) return;
    final i = current == null
        ? -1
        : queueList.indexWhere((s) => s.url == current!.url);
    final next = queueList[(i + step) % queueList.length];
    try {
      await playStation(next);
    } catch (e) {
      DiagLog.add('skip failed: $e');
    }
  }

  @override
  Future<void> onTaskRemoved() async => DiagLog.add('onTaskRemoved');

  // -------------------------------------------------------------- reconnect

  void _onProcessingState(ProcessingState ps) {
    _stallTimer?.cancel();
    switch (ps) {
      case ProcessingState.ready:
        if (_retries > 0) DiagLog.add('reconnected after $_retries tries');
        _retries = 0;
        reconnecting.value = false;
      case ProcessingState.buffering:
      case ProcessingState.loading:
        // Stuck buffering (dead connection that never errors): retry.
        if (_wantPlaying) {
          _stallTimer = Timer(const Duration(seconds: 20),
              () => _scheduleReconnect('stalled'));
        }
      case ProcessingState.completed:
        // A live stream "ended": the server closed it.
        _scheduleReconnect('stream ended');
      case ProcessingState.idle:
        break;
    }
    _emit();
  }

  void _scheduleReconnect(String why) {
    if (!_wantPlaying || current == null) return;
    if (_retryTimer?.isActive ?? false) return;
    if (_retries >= _maxRetries) {
      DiagLog.add('giving up after $_retries tries');
      _wantPlaying = false;
      reconnecting.value = false;
      _player.stop();
      _emit();
      return;
    }
    final delay =
        _retryDelays[min(_retries, _retryDelays.length - 1)];
    _retries++;
    reconnecting.value = true;
    DiagLog.add('reconnect #$_retries in ${delay}s ($why)');
    _retryTimer = Timer(Duration(seconds: delay), () async {
      final s = current;
      if (!_wantPlaying || s == null) return;
      try {
        await _load(s);
      } on PlayerInterruptedException {
        // user switched station meanwhile
      } catch (e) {
        DiagLog.add('reconnect failed: $e');
        _scheduleReconnect('retry failed');
      }
    });
    _emit();
  }

  void _cancelReconnect() {
    _retryTimer?.cancel();
    _stallTimer?.cancel();
    _retries = 0;
    reconnecting.value = false;
  }

  // ------------------------------------------------------------ sleep timer

  void setSleepTimer(Duration d) {
    _sleepTimer?.cancel();
    sleepAt = DateTime.now().add(d);
    _sleepTimer = Timer(d, () {
      sleepAt = null;
      stop();
    });
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepAt = null;
  }

  // ----------------------------------------------------------- Android Auto

  static const _favFolder = 'favorites';
  static const _egyptFolder = 'egypt';
  final Map<String, (Station, List<Station>)> _browseIndex = {};

  @override
  Future<List<MediaItem>> getChildren(String parentMediaId,
      [Map<String, dynamic>? options]) async {
    switch (parentMediaId) {
      case AudioService.browsableRootId:
        return [
          MediaItem(id: _favFolder, title: 'المفضلة', playable: false),
          MediaItem(id: _egyptFolder, title: 'محطات مصر', playable: false),
        ];
      case AudioService.recentRootId:
        final last = current ?? lastStationProvider?.call();
        return last == null ? [] : _index([last], 'recent');
      case _favFolder:
        return _index(favoritesProvider?.call() ?? [], _favFolder);
      case _egyptFolder:
        try {
          final p = egyptProvider;
          final list = p == null ? <Station>[] : await p();
          return _index(list.take(150).toList(), _egyptFolder);
        } catch (e) {
          DiagLog.add('auto: egypt list failed: $e');
          return [];
        }
    }
    return [];
  }

  List<MediaItem> _index(List<Station> list, String folder) {
    final items = <MediaItem>[];
    for (final s in list) {
      final item = _toMediaItem(s, folder);
      _browseIndex[item.id] = (s, list);
      items.add(item);
    }
    return items;
  }

  @override
  Future<void> playFromMediaId(String mediaId,
      [Map<String, dynamic>? extras]) async {
    final hit = _browseIndex[mediaId];
    if (hit == null) return;
    queueList = hit.$2;
    try {
      await playStation(hit.$1);
    } catch (e) {
      DiagLog.add('auto play failed: $e');
    }
  }

  MediaItem _toMediaItem(Station s, String folder) {
    final f = s.frequency;
    return MediaItem(
      // The UI matches the current item by URL, so keep that as the id for
      // the "now playing" item; browse items get a folder-scoped id.
      id: folder == 'now' ? s.url : '$folder|${s.uuid}',
      title: s.name,
      artist: f != null ? 'FM ${f.toStringAsFixed(1)}' : s.subtitle,
      artUri: s.favicon.isNotEmpty ? Uri.tryParse(s.favicon) : null,
      isLive: true,
      playable: true,
    );
  }

  // ------------------------------------------------------------------ state

  void _emit() => playbackState.add(_transform());

  PlaybackState _transform() {
    final reconnect = reconnecting.value && _wantPlaying;
    final playing = _player.playing || reconnect;
    return PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        playing ? MediaControl.pause : MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.skipToNext,
        MediaAction.skipToPrevious,
        MediaAction.playFromMediaId,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: reconnect
          ? AudioProcessingState.buffering
          : const {
              ProcessingState.idle: AudioProcessingState.idle,
              ProcessingState.loading: AudioProcessingState.loading,
              ProcessingState.buffering: AudioProcessingState.buffering,
              ProcessingState.ready: AudioProcessingState.ready,
              ProcessingState.completed: AudioProcessingState.completed,
            }[_player.processingState]!,
      playing: playing,
    );
  }
}
