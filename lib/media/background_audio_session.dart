import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import 'remote_media_proxy.dart';

/// App-level audio service. The player and its remote proxy outlive the preview
/// route when background playback is enabled.
class BackgroundAudioSession extends BaseAudioHandler with SeekHandler {
  BackgroundAudioSession._();

  static final BackgroundAudioSession instance = BackgroundAudioSession._();
  static const MethodChannel _notificationChannel = MethodChannel(
    'filespace/audio_notification',
  );

  AudioPlayer? _player;
  RemoteMediaProxy? _proxy;
  StreamSubscription<PlayerState>? _stateSubscription;
  StreamSubscription<PlaybackEvent>? _eventSubscription;
  bool _hasStarted = false;
  bool _initialized = false;
  bool? _notificationPinned;
  int _notificationPinRequest = 0;

  Future<void> initialize() async {
    if (_initialized) return;
    await AudioService.init(
      builder: () => this,
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.phyluke.filespace.audio',
        androidNotificationChannelName: 'FileSpace audio playback',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: true,
        fastForwardInterval: Duration(seconds: 10),
        rewindInterval: Duration(seconds: 10),
      ),
    );
    _initialized = true;
  }

  Future<AudioPlayer> createPlayer({RemoteMediaProxy? proxy}) async {
    await _disposeCurrent();
    final player = AudioPlayer();
    _player = player;
    _proxy = proxy;
    _hasStarted = false;
    _eventSubscription = player.playbackEventStream.listen(
      (_) => _publishPlaybackState(),
      onError: (Object error, StackTrace stackTrace) {
        _publishPlaybackState(error: error.toString());
      },
    );
    _stateSubscription = player.playerStateStream.listen((state) {
      if (state.playing) _hasStarted = true;
      if (_hasStarted &&
          !state.playing &&
          (state.processingState == ProcessingState.idle ||
              state.processingState == ProcessingState.completed)) {
        unawaited(_closeProxy());
      }
      _publishPlaybackState();
    });
    _publishPlaybackState();
    return player;
  }

  bool owns(AudioPlayer player) => identical(_player, player);

  @override
  Future<void> updateMediaItem(MediaItem mediaItem) async {
    this.mediaItem.add(mediaItem);
  }

  Future<void> disposePlayer(AudioPlayer player) async {
    if (!owns(player)) {
      await player.dispose();
      return;
    }
    await _disposeCurrent();
  }

  @override
  Future<void> play() async {
    await _player?.play();
  }

  @override
  Future<void> pause() async {
    await _player?.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    await _player?.seek(position);
  }

  @override
  Future<void> stop() async {
    final player = _player;
    try {
      await player?.stop();
    } finally {
      await _closeProxy();
      await _disposeCurrent();
    }
  }

  @override
  Future<void> onNotificationDeleted() => stop();

  @override
  Future<void> onTaskRemoved() => stop();

  Future<void> _closeProxy() async {
    final proxy = _proxy;
    _proxy = null;
    await proxy?.close();
  }

  void _publishPlaybackState({String? error}) {
    final player = _player;
    if (player == null) {
      playbackState.add(
        PlaybackState(
          controls: const [MediaControl.play],
          processingState: AudioProcessingState.idle,
          playing: false,
        ),
      );
      return;
    }

    final processingState = switch (player.processingState) {
      ProcessingState.idle => AudioProcessingState.idle,
      ProcessingState.loading => AudioProcessingState.loading,
      ProcessingState.buffering => AudioProcessingState.buffering,
      ProcessingState.ready => AudioProcessingState.ready,
      ProcessingState.completed => AudioProcessingState.completed,
    };
    final controls = <MediaControl>[
      MediaControl.rewind,
      player.playing ? MediaControl.pause : MediaControl.play,
      MediaControl.fastForward,
    ];
    final isPlaying =
        player.playing &&
        processingState != AudioProcessingState.idle &&
        processingState != AudioProcessingState.completed;
    _syncNotificationPinnedState(isPlaying);
    playbackState.add(
      PlaybackState(
        controls: controls,
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: processingState,
        playing: isPlaying,
        updatePosition: player.position,
        bufferedPosition: player.bufferedPosition,
        speed: player.speed,
        updateTime: DateTime.now(),
        errorMessage: error,
      ),
    );
  }

  void _syncNotificationPinnedState(bool pinned) {
    if (_notificationPinned == pinned) return;
    _notificationPinned = pinned;
    final request = ++_notificationPinRequest;
    for (final delay in const [
      Duration.zero,
      Duration(milliseconds: 100),
      Duration(milliseconds: 350),
      Duration(milliseconds: 800),
    ]) {
      unawaited(Future<void>.delayed(delay, () async {
        if (request != _notificationPinRequest) return;
        try {
          final updated = await _notificationChannel.invokeMethod<bool>(
            'setPinned',
            {'pinned': pinned},
          );
          if (updated == true) return;
        } on MissingPluginException {
          return;
        } on PlatformException {
          return;
        }
      }));
    }
  }

  Future<void> _disposeCurrent() async {
    final player = _player;
    _player = null;
    try {
      await _stateSubscription?.cancel();
    } finally {
      _stateSubscription = null;
      try {
        await _eventSubscription?.cancel();
      } finally {
        _eventSubscription = null;
        try {
          await _closeProxy();
        } finally {
          try {
            await player?.dispose();
          } finally {
            mediaItem.add(null);
            _hasStarted = false;
            _publishPlaybackState();
          }
        }
      }
    }
  }
}
