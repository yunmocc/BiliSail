import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:bili_player/bili_player.dart';
import 'package:flutter/widgets.dart';
import 'package:fvp/fvp.dart' as fvp;
import 'package:fvp/mdk.dart' as mdk;

import 'fvp_buffer.dart';
import 'fvp_playback_information.dart';
import 'fvp_recovery.dart';
import 'fvp_seek.dart';
import 'fvp_surface_preroll.dart';
import 'fvp_video_decoders.dart';
import 'third_party/fvp_audio_activity.g.dart' as audio_activity;

final class FvpMediaInfo {
  const FvpMediaInfo({
    required this.duration,
    this.dimensions,
    required this.hasAudio,
    this._hasVideo,
  });
  final Duration duration;
  final VideoDimensions? dimensions;
  final bool hasAudio;
  final bool? _hasVideo;
  bool get hasVideo => _hasVideo ?? dimensions != null;
}

enum FvpNativeStatus { buffering, buffered, ended, audioEnded, invalid }

/// Small native boundary for deterministic cancellation and failure tests.
abstract interface class FvpPlayerPort {
  Stream<FvpNativeStatus> get statuses;
  int get positionMilliseconds;
  int get bufferedMilliseconds;
  Future<FvpMediaInfo> prepare(
    MediaTrack media,
    MediaTrack? audio,
    OpenOptions options, {
    required bool silent,
    bool isLive = false,
    Uri? uri,
  });
  Future<int> createTexture();
  Future<bool> confirmVideoFrame();
  Future<bool> confirmAudio();
  void play();
  void pause();
  Future<void> pauseAndWait();
  void interrupt();
  // Completes after the video and companion audio targets are ready.
  Future<int> seek(Duration target);
  // Retires in-flight preparation; the next seek restores this source.
  Future<void> cancelSeek();
  void setRate(double rate);
  void setVolume(double volume, double gainDb);
  Future<void> dispose();
}

/// Optional statistics capability, independent of playback commands so remote
/// or test adapters can be introduced without inventing native observations.
abstract interface class FvpInformationPort {
  Future<PlayerPlaybackInformation?> inspectPlaybackInformation({
    required int generation,
    required double audioGainDb,
  });
}

/// Count of frames decoded by the actual native audio pipeline, not a probe.
abstract interface class FvpAudioActivityPort {
  int get decodedAudioFrames;
}

abstract interface class FvpAudioClockPort {
  int? get audioPositionMilliseconds;
}

/// Native confirmation travels in the pause reply.
abstract interface class FvpPauseConfirmationPort {
  Future<bool> pauseAndConfirm();
}

/// Optional mirror rotation for read failures. Kept outside [FvpPlayerPort] so
/// the core command surface stays small and existing ports keep compiling.
abstract interface class FvpSourceFailoverPort {
  /// Ordered alternates for the current source, excluding its primary address.
  void setFailoverSources(List<Uri> sources);
}

Future<void>? _initialization;

/// In-process MDK player. One Dart isolate owns the Flutter texture and the
/// native decode pipeline; there is no helper process to restart.
Future<FvpPlayerPort> createFvpNativePlayer() async {
  await (_initialization ??= () async {
    // Install fvp's bundled Flutter key without forwarding raw URL/header logs.
    fvp.registerWith(
      options: <String, Object>{
        'global': <String, Object>{'log': 'off'},
      },
    );
    await Future<void>.delayed(Duration.zero);
    mdk.setLogHandler((_, _) {});
    mdk.setGlobalOption('logLevel', mdk.LogLevel.off);
    mdk.setGlobalOption('videoout.clear_on_stop', 0);
  }());
  return _MdkPlayerPort();
}

final class _MdkPlayerPort
    with WidgetsBindingObserver
    implements
        FvpPlayerPort,
        FvpInformationPort,
        FvpAudioActivityPort,
        FvpAudioClockPort,
        FvpPauseConfirmationPort,
        FvpSourceFailoverPort {
  _MdkPlayerPort({this.audioOnly = false});

  final bool audioOnly;
  mdk.Player? _native;
  mdk.Player get _player => _native!;
  _MdkPlayerPort? _audioCompanion;
  StreamSubscription<FvpNativeStatus>? _audioSubscription;
  Pointer<Void> _audioClock = nullptr;
  int _durationMilliseconds = 0;
  bool _videoBuffering = false, _audioBuffering = false;

  /// Live recovery reuses the same player and texture. Rebuilding them would
  /// release the registered Flutter texture and surface as a black frame.
  bool _liveReloading = false;
  int _liveReloadEpoch = 0;

  /// A VOD reader that fails after the open is reopened in place at the last
  /// confirmed position. The texture and the shared timeline survive, so a
  /// long video does not drop into the page-level failure state.
  bool _vodRescuing = false;
  int? _rescuePosition;
  int _lastKnownPosition = 0;
  final _rescueClock = Stopwatch()..start();
  final _vodRescues = <Duration>[];
  int _playIntentRevision = 0;
  bool _openCompleted = false;
  bool _playbackStarted = false;
  bool _appActive = true;
  bool _observingLifecycle = false;

  /// Bounded in-place repair. The player keeps one texture and one timeline;
  /// every recovery is limited by the policy or by the source list, so a dead
  /// host reaches the page-level failure path instead of looping forever.
  static const _firstFrameTimeout = Duration(seconds: 15);
  static const _watchdogInterval = Duration(seconds: 1);
  // Longer than rw_timeout (30s) plus the VOD reconnect delay window (10s), so
  // the demuxer always gets its own bounded chance before a wedged buffer is
  // treated as a pipeline failure.
  static const _bufferingWedgeTimeout = Duration(seconds: 45);
  final _stallRecovery = FvpStallRecoveryPolicy();
  Timer? _watchdog;
  Duration? _bufferingSince;
  int? _bufferingPosition;
  FvpSourceFailover? _failover;
  List<Uri> _failoverSources = const [];
  VideoDecodingMode _videoDecoding = VideoDecodingMode.automatic;
  bool _videoSoftwareFallback = false;
  bool _readerRecoveryGivenUp = false;
  int _readerRecoveries = 0;
  int _stallRecoveries = 0;
  int _liveReloads = 0;
  int _sourceFailovers = 0;
  int _firstFrameTimeouts = 0;
  int _softwareFallbacks = 0;
  int _maxAudioDriftMilliseconds = 0;

  /// DASH audio is a separate player and the video master clock. A starved
  /// video demuxer must freeze it, or sound runs ahead of a picture that
  /// cannot render.
  bool _videoStallHeldAudio = false;
  bool _playRequested = false;
  final _playingClock = Stopwatch();
  double _rate = 1;
  int _audioReadyPosition = 0;
  bool _audioTargetReady = false;

  @override
  int? get audioPositionMilliseconds =>
      _audioCompanion?.positionMilliseconds ??
      (!_silent ? positionMilliseconds : null);
  final _interrupted = Completer<void>();
  final _statuses = StreamController<FvpNativeStatus>.broadcast(sync: true);
  StreamSubscription<Object?>? _statusSubscription;
  StreamSubscription<Object?>? _eventSubscription;
  StreamSubscription<Object?>? _stateSubscription;
  final _audioOpened = Completer<bool>();
  final _firstFrame = FvpFirstVideoFrame();
  final _prepared = Completer<bool>();
  final _paused = Completer<void>();
  Future<int>? _textureCreation;
  int? _readyTexture;
  bool _closed = false;
  bool _closing = false;
  bool _live = false;
  bool _ended = false;
  mdk.PlaybackState _observedState = mdk.PlaybackState.stopped;
  Duration _startPosition = Duration.zero;
  int? _preparedAudioPosition;
  VideoDimensions? _dimensions;
  Future<void>? _disposal;
  Completer<int>? _seekCancelled;
  Future<void>? _retiringSeek;
  bool _repreparing = false;
  int _nativeSeekRevision = 0;
  String _mediaUri = '';
  bool _silent = false;
  double? _appliedGainDb;
  mdk.AudioCodecParameters? _externalAudio;
  String? _videoDecoder;
  bool _videoDecoded = false;
  bool _audioDecoded = false;
  bool _videoRendered = false;
  VideoDimensions? _textureDimensions;
  Pointer<Void> _audioActivity = nullptr;

  @override
  int get decodedAudioFrames =>
      _audioCompanion?.decodedAudioFrames ??
      audio_activity.bili_fvp_audio_frames(_audioActivity);

  void _buffering(bool value, {bool audio = false}) {
    if (audio) {
      _audioBuffering = value;
    } else {
      _videoBuffering = value;
      _syncAudioToVideoStall(value);
    }
    _statuses.add(
      _audioBuffering || _videoBuffering
          ? FvpNativeStatus.buffering
          : FvpNativeStatus.buffered,
    );
  }

  /// Freeze the companion audio while video frames are missing. The audio
  /// position is the video master clock, so holding at the current position
  /// resumes the picture from the same instant instead of skipping ahead.
  /// A hidden screen has no picture to keep in step, so audio keeps its stream.
  void _syncAudioToVideoStall(bool buffering) {
    if (_closed ||
        _closing ||
        _live ||
        _repreparing ||
        _seekCancelled != null ||
        !_appActive) {
      return;
    }
    final companion = _audioCompanion;
    if (companion == null) return;
    if (buffering) {
      if (_videoStallHeldAudio || !_playRequested) return;
      _videoStallHeldAudio = true;
      _holdClock(companion.positionMilliseconds);
      companion.pause();
    } else if (_videoStallHeldAudio) {
      _videoStallHeldAudio = false;
      if (!_playRequested) return;
      companion.play();
      audio_activity.bili_fvp_audio_clock_play(_audioClock);
    }
  }

  void _observeLifecycle() {
    if (_observingLifecycle) return;
    final binding = WidgetsBinding.instance;
    _appActive = switch (binding.lifecycleState) {
      null || AppLifecycleState.resumed => true,
      _ => false,
    };
    binding.addObserver(this);
    _observingLifecycle = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    if (_appActive || !_videoStallHeldAudio) return;
    // The stall hold belongs to a visible picture. Screen off or a suspended
    // raster must not silence the companion, or background audio stutters.
    _videoStallHeldAudio = false;
    if (_playRequested) {
      _audioCompanion?.play();
      audio_activity.bili_fvp_audio_clock_play(_audioClock);
    }
  }

  @override
  void setFailoverSources(List<Uri> sources) {
    _failoverSources = List<Uri>.unmodifiable(sources);
  }

  /// Mirrors are ordered after the primary used by this open. They resolve to
  /// the same bytes, so headers and track selection remain unchanged.
  void _armFailover(Uri primary) {
    _failover = FvpSourceFailover(<Uri>[
      for (final candidate in _failoverSources)
        if (candidate != primary) candidate,
    ]);
  }

  bool _switchToAlternateSource() {
    final next = _failover?.next();
    if (next == null) return false;
    _mediaUri = _uri(next);
    // The previous host exhausted its reader budget; the mirror starts fresh
    // so a genuinely different line still gets its own bounded recoveries.
    _vodRescues.clear();
    _sourceFailovers++;
    return true;
  }

  void _startWatchdog() {
    _watchdog ??= Timer.periodic(_watchdogInterval, (_) => _watchdogTick());
  }

  /// Fills two gaps the native events leave open: a demuxer or decoder that
  /// stops advancing without reporting `buffering`, `invalid` or `stopped`, and
  /// a buffering state that outlives the demuxer's own read timeout. Seeking,
  /// pausing and repair snapshots suspend the policy, so only a genuinely
  /// frozen playing pipeline recovers, and at most once per cooldown.
  void _watchdogTick() {
    if (_closed ||
        _closing ||
        audioOnly ||
        !_openCompleted ||
        _interrupted.isCompleted ||
        !_appActive ||
        !_playRequested ||
        _ended ||
        _repreparing ||
        _vodRescuing ||
        _liveReloading ||
        _seekCancelled != null) {
      _bufferingSince = null;
      _bufferingPosition = null;
      _stallRecovery.suspend();
      return;
    }
    final now = _rescueClock.elapsed;
    final position = Duration(milliseconds: _native?.position ?? 0);
    final companion = _audioCompanion;
    if (companion != null) {
      // Observation only: correcting an audible drift needs its own tuned
      // policy, so the largest observed gap is reported instead.
      final drift = (companion.positionMilliseconds - position.inMilliseconds)
          .abs();
      if (drift > _maxAudioDriftMilliseconds) {
        _maxAudioDriftMilliseconds = drift;
      }
    }
    if (_videoBuffering || _audioBuffering) {
      // Live keeps its own longer reconnect window and its own reader events.
      if (_live) {
        _bufferingSince = null;
        _bufferingPosition = null;
        _stallRecovery.suspend();
        return;
      }
      // A slow network legitimately reports buffering, so this only fires when
      // the whole read-timeout plus reconnect window passed without a single
      // position tick. That is a wedged pipeline, not a slow download.
      if (_bufferingPosition != position.inMilliseconds) {
        _bufferingPosition = position.inMilliseconds;
        _bufferingSince = now;
      }
      final since = _bufferingSince ??= now;
      _stallRecovery.suspend();
      if (now - since < _bufferingWedgeTimeout) return;
      _bufferingSince = null;
      _bufferingPosition = null;
      _recoverFromStall();
      return;
    }
    _bufferingSince = null;
    _bufferingPosition = null;
    if (!_stallRecovery.sample(position: position, now: now)) return;
    _recoverFromStall();
  }

  /// One bounded repair for a frozen or wedged VOD pipeline. Mirrors rotate
  /// only after the reader budget is spent, and an exhausted source fails
  /// instead of leaving a dead frame forever.
  void _recoverFromStall() {
    if (_live) {
      _stallRecoveries++;
      unawaited(_reloadLive());
      return;
    }
    if (_canRescueVod()) {
      _stallRecoveries++;
      unawaited(_rescueVod());
      return;
    }
    if (_lastKnownPosition > 0 && _switchToAlternateSource()) {
      _stallRecoveries++;
      unawaited(_rescueVod());
      return;
    }
    // Every bounded in-place attempt is spent and the picture is still frozen
    // without any native error. Surface the failure instead of showing a dead
    // frame forever; a repeat emission is harmless once the session fails.
    if (_lastKnownPosition > 0 && !_readerRecoveryGivenUp) {
      _readerRecoveryGivenUp = true;
      _statuses.add(FvpNativeStatus.invalid);
    }
  }

  /// Reloads a live reader on the current player after it stopped. The texture
  /// and its render callback stay registered, so the picture resumes without a
  /// new backend, a black surface or a page-level reconnect.
  Future<void> _reloadLive() async {
    if (_liveReloading || _closed || _closing || _interrupted.isCompleted) {
      return;
    }
    _liveReloading = true;
    _liveReloads++;
    final epoch = ++_liveReloadEpoch;
    _videoBuffering = true;
    _statuses.add(FvpNativeStatus.buffering);
    var attempt = 0;
    while (!_closed &&
        !_closing &&
        !_interrupted.isCompleted &&
        epoch == _liveReloadEpoch) {
      attempt++;
      try {
        _ended = false;
        _player.media = _mediaUri;
        final position = await _active(_player.prepare())
            .timeout(const Duration(seconds: 15));
        if (position < 0) throw StateError('MDK live reload failed');
        if (_closed || _closing || epoch != _liveReloadEpoch) return;
        // The demuxer confirmed a new live edge; keep the user's play intent.
        final state = _playRequested
            ? mdk.PlaybackState.playing
            : mdk.PlaybackState.paused;
        _player.state = state;
        _observedState = state;
        _videoBuffering = false;
        _audioBuffering = false;
        _liveReloading = false;
        _statuses.add(FvpNativeStatus.buffered);
        return;
      } on Object {
        if (attempt >= 4) break;
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
    if (_closed || _closing || epoch != _liveReloadEpoch) return;
    _liveReloading = false;
    _videoBuffering = false;
    if (_switchToAlternateSource()) {
      // The preferred line stopped answering; try one resolver mirror in place
      // before the session's bounded live retry takes over.
      unawaited(_reloadLive());
      return;
    }
    // Every candidate failed; let the session's bounded live retry take over
    // instead of leaving the player silently stopped.
    _statuses.add(FvpNativeStatus.ended);
  }

  /// Only a playing or paused VOD pipeline has a confirmed position worth
  /// resuming. The open and the engine's own seeks keep their existing paths.
  bool _canRescueVod() {
    if (_live ||
        audioOnly ||
        _readerRecoveryGivenUp ||
        _vodRescuing ||
        _repreparing ||
        _seekCancelled != null ||
        _closed ||
        _closing ||
        _interrupted.isCompleted ||
        !_openCompleted ||
        !_playbackStarted) {
      return false;
    }
    final position = _lastKnownPosition;
    if (position <= 0) return false;
    final now = _rescueClock.elapsed;
    _vodRescues.removeWhere(
      (attempt) => now - attempt >= const Duration(minutes: 5),
    );
    return _vodRescues.length < 3;
  }

  /// Reopens the same pair at the confirmed position on the current player.
  /// The demuxers are retired first so MDK accepts the identical source again.
  Future<void> _rescueVod() async {
    if (!_canRescueVod()) return;
    final resume = _playRequested;
    final intent = _playIntentRevision;
    final target = _lastKnownPosition;
    _vodRescuing = true;
    _rescuePosition = target;
    _vodRescues.add(_rescueClock.elapsed);
    _videoBuffering = true;
    _statuses.add(FvpNativeStatus.buffering);
    try {
      final result = await seek(
        Duration(milliseconds: target),
        restart: true,
      ).timeout(const Duration(seconds: 25));
      if (_closed || _closing) return;
      if (result < 0 && result != -2) {
        _rescueFailed();
        return;
      }
      if (result == -2) return;
      _readerRecoveries++;
      _statuses.add(FvpNativeStatus.buffered);
      // Only resume when no other intent arrived while the reader reopened.
      if (resume && intent == _playIntentRevision) play();
    } on Object {
      if (!_closed && !_closing) _rescueFailed();
    } finally {
      _vodRescuing = false;
      _rescuePosition = null;
    }
  }

  /// Software decoding is a last resort, not a default: it rescues a decoder
  /// fault on sources the CPU can sustain. A 4K software decode on Apple
  /// devices cannot hold frame rate, so a clear failure is kinder there.
  bool get _softwareFallbackAllowed {
    if (audioOnly) return false;
    final dimensions = _dimensions;
    return !(Platform.isIOS && dimensions != null && dimensions.height > 1080);
  }

  /// A failed in-place reopen first assumes a decoder fault and retries once
  /// with software decoding. A later failure switches to the next mirror. Only
  /// an exhausted list reaches the page-level failure path.
  void _rescueFailed() {
    if (!_videoSoftwareFallback && _softwareFallbackAllowed) {
      _videoSoftwareFallback = true;
      _softwareFallbacks++;
      _videoDecoding = VideoDecodingMode.software;
      // A decoder fault is not a reader failure: do not spend that budget.
      if (_vodRescues.isNotEmpty) _vodRescues.removeLast();
      _retryRescue();
      return;
    }
    if (_switchToAlternateSource()) {
      _retryRescue();
      return;
    }
    // Software decoding, the preferred line and every mirror have failed. Stop
    // reopening: an endless retry would leave the page buffering forever.
    _readerRecoveryGivenUp = true;
    _statuses.add(FvpNativeStatus.invalid);
  }

  /// Runs after the caller's `finally` clears `_vodRescuing`, otherwise the
  /// retry would be rejected by its own guard.
  void _retryRescue() {
    scheduleMicrotask(() {
      if (_closed || _closing || _interrupted.isCompleted) return;
      unawaited(_rescueVod());
    });
  }

  /// Central failure entry for a reader that died without EOF. Keeps the
  /// existing bounded recovery, then mirror rotation, then the terminal path.
  void _onReaderLost() {
    // A completed VOD has nothing left to resume; a late companion error must
    // not reopen it behind the page's ended state.
    if (_ended) return;
    // A reader that reports while a repair is already running belongs to that
    // repair; rotating a mirror here would spend it without a retry.
    if (_vodRescuing || _repreparing || _liveReloading) return;
    if (!_openCompleted || !_playbackStarted || _lastKnownPosition <= 0) {
      // Nothing confirmed to resume from, so a mirror switch cannot help.
      _statuses.add(FvpNativeStatus.invalid);
      return;
    }
    if (_canRescueVod()) {
      unawaited(_rescueVod());
      return;
    }
    if (_switchToAlternateSource()) {
      unawaited(_rescueVod());
      return;
    }
    _statuses.add(FvpNativeStatus.invalid);
  }

  void _companionStatus(FvpNativeStatus status) {
    if (_closed || _closing || _repreparing || _seekCancelled != null) return;
    switch (status) {
      case FvpNativeStatus.buffering:
        _buffering(true, audio: true);
      case FvpNativeStatus.buffered:
        _buffering(false, audio: true);
      case FvpNativeStatus.invalid || FvpNativeStatus.audioEnded:
        if (status == FvpNativeStatus.invalid) {
          // The companion reader lost its connection, not the source: reopen
          // both tracks at the confirmed position.
          _onReaderLost();
        } else {
          _statuses.add(status);
        }
      case FvpNativeStatus.ended:
        // MDK may reset audio.position to zero as the output reaches EOS.
        // The still displayed video frame confirms a natural paired ending.
        final audioPosition = _audioCompanion?.positionMilliseconds ?? 0;
        final videoPosition = _native?.position ?? 0;
        final position = audioPosition > videoPosition
            ? audioPosition
            : videoPosition;
        if (_durationMilliseconds - position > 500) {
          _statuses.add(FvpNativeStatus.audioEnded);
        } else {
          // Natural audio EOS has no further clock ticks. Drain only the
          // paired final video frame, instead of waiting on a reset AO clock.
          _holdClock(_durationMilliseconds);
        }
    }
  }

  void _initializePlayer() {
    _observeLifecycle();
    _startWatchdog();
    _native = mdk.Player();
    _audioActivity = audio_activity.bili_fvp_audio_attach(_player.nativeHandle);
    if (_audioActivity == nullptr) {
      throw StateError('MDK audio activity observation unavailable');
    }
    _eventSubscription = _player.onEvent.listen((event) {
      if (_closed) return;
      if (event.category == 'decoder.video') {
        if (event.detail == 'open' && event.error < 0) {
          _videoDecoded = false;
          _videoDecoder = null;
        } else if (event.error == 0 && fvpDecoderName(event.detail) != null) {
          _videoDecoder = event.detail;
          _videoDecoded = true;
        }
      }
      if (event.category == 'decoder.audio' &&
          event.error >= 0 &&
          event.detail != 'decode error') {
        _audioDecoded = true;
      }
      if (event.category == 'decoder.audio' && !_audioOpened.isCompleted) {
        _audioOpened.complete(event.error >= 0);
      }
      if (event.category == 'render.video' && event.detail == '1st_frame') {
        _videoRendered = event.error >= 0;
        _videoDecoded = _videoRendered;
        _firstFrame.rendered(event.error >= 0);
      }
    });
    _statusSubscription = _player.onMediaStatus.listen((event) {
      if (_closed ||
          _repreparing ||
          _seekCancelled != null ||
          _liveReloading ||
          _vodRescuing) {
        return;
      }
      final status = event.newValue;
      if (status.test(mdk.MediaStatus.invalid)) {
        if (!_prepared.isCompleted) {
          _prepared.complete(false);
          _statuses.add(FvpNativeStatus.invalid);
        } else {
          _onReaderLost();
        }
      } else if (status.test(
        mdk.MediaStatus.buffering | mdk.MediaStatus.stalled,
      )) {
        _buffering(true);
      } else if (status.test(mdk.MediaStatus.buffered)) {
        _buffering(false);
      }
      if (status.test(mdk.MediaStatus.prepared) && !_prepared.isCompleted) {
        _prepared.complete(true);
      }
    });
    _stateSubscription = _player.onStateChanged.listen((event) {
      if (_closed || _liveReloading) return;
      _observedState = event.newValue;
      if (_repreparing) return;
      if (event.newValue == mdk.PlaybackState.paused && !_paused.isCompleted) {
        _paused.complete();
      }
      if (event.newValue == mdk.PlaybackState.stopped &&
          event.oldValue != mdk.PlaybackState.stopped) {
        // Demux EOF can precede completion while decoded data remains buffered.
        _ended = _player.mediaStatus.test(mdk.MediaStatus.end);
        // Keep the native EOF fact even while the shared engine ignores seek
        // events. Otherwise the next pause can wait forever on an EOF player.
        if (_seekCancelled != null) return;
        if (_ended) _audioCompanion?.pause();
        if (_live && !_closing && _openCompleted) {
          // A live reader stopped although playback is still desired. Reload
          // in place so the registered texture and the engine timeline survive.
          unawaited(_reloadLive());
          return;
        }
        if (!_ended) {
          // A VOD demuxer that stops without EOF lost its reader. Reopen at the
          // confirmed position instead of failing the whole playback session.
          _onReaderLost();
          return;
        }
        _statuses.add(FvpNativeStatus.ended);
      }
    });
  }

  @override
  Stream<FvpNativeStatus> get statuses => _statuses.stream;
  @override
  int get positionMilliseconds {
    if (_closed) return 0;
    // Hold the confirmed position while the reader is reopened, otherwise the
    // engine would sample 0 mid-rescue and reset the user's progress.
    if (_rescuePosition case final rescue?) return rescue;
    final position = _native?.position ?? 0;
    // Pure audio has no presentation clock until first play. Use the native
    // prepare/seek confirmation while paused, then retire it on the first tick.
    final prepared = _preparedAudioPosition;
    if (prepared != null) {
      if (!_playingClock.isRunning ||
          position == 0 && prepared > 0 ||
          (position - prepared).abs() >
              500 + _playingClock.elapsedMilliseconds * _rate) {
        return prepared;
      }
    }
    _preparedAudioPosition = null;
    // Remember the last confirmed tick: a failed reader may report zero.
    if (position > 0 && !_repreparing && _seekCancelled == null) {
      _lastKnownPosition = position;
    }
    return position;
  }

  @override
  int get bufferedMilliseconds {
    if (_closed) return 0;
    final audio = _audioCompanion;
    return fvpBufferedMilliseconds(
      position: positionMilliseconds,
      buffered: _native?.buffered() ?? 0,
      audioPosition: audio?.positionMilliseconds,
      audioBuffered: audio?.bufferedMilliseconds,
    );
  }

  @override
  Future<PlayerPlaybackInformation?> inspectPlaybackInformation({
    required int generation,
    required double audioGainDb,
  }) async {
    final player = _native;
    if (_closed ||
        _closing ||
        _repreparing ||
        player == null ||
        _interrupted.isCompleted ||
        // Live playlists never report `loaded`; tracks are already discovered
        // once prepare completed, which is the safe point to sample metadata.
        !_prepared.isCompleted) {
      return null;
    }
    return sampleFvpPlaybackInformation(
      media: player.mediaInfo,
      externalAudio: _externalAudio,
      silent: _silent,
      videoDecoded: _videoDecoded,
      audioDecoded: _audioDecoded || decodedAudioFrames > 0,
      videoRendered: _videoRendered,
      videoDecoder: _videoDecoder,
      outputDimensions: _textureDimensions,
      generation: generation,
      positionMilliseconds: positionMilliseconds,
      bufferedMilliseconds: bufferedMilliseconds,
      audioPositionMilliseconds: _audioCompanion?.positionMilliseconds,
      audioGainDb: audioGainDb,
      recovery: PlaybackRecoveryStats(
        readerRecoveries: _readerRecoveries,
        stallRecoveries: _stallRecoveries,
        liveReloads: _liveReloads,
        sourceFailovers: _sourceFailovers,
        firstFrameTimeouts: _firstFrameTimeouts,
        softwareDecoderFallbacks: _softwareFallbacks,
        maxAvSyncSeconds: _maxAudioDriftMilliseconds > 0
            ? _maxAudioDriftMilliseconds / 1000
            : null,
      ),
    );
  }

  Future<T> _active<T>(Future<T> operation) => Future.any<T>([
    operation,
    _interrupted.future.then<T>((_) => throw StateError('MDK interrupted')),
  ]);

  @override
  Future<FvpMediaInfo> prepare(
    MediaTrack media,
    MediaTrack? audio,
    OpenOptions options, {
    required bool silent,
    bool isLive = false,
    Uri? uri,
  }) async {
    if (audio != null) {
      // Keep a real paused audio player. Both native targets are decoded before
      // play, and video follows this player's native audio presentation clock.
      final companion = _audioCompanion = _MdkPlayerPort(audioOnly: true);
      final info = await _active(
        companion.prepare(audio, null, options, silent: false),
      );
      if (!info.hasAudio) throw StateError('No companion audio track');
      if (!await _active(companion._audioOpened.future)) {
        throw StateError('Companion audio decoder failed');
      }
      final codec = companion._player.mediaInfo.audio?.firstOrNull?.codec;
      if (codec != null) {
        _externalAudio = mdk.AudioCodecParameters()
          ..codec = codec.codec
          ..bitRate = codec.bitRate
          ..channels = codec.channels
          ..sampleRate = codec.sampleRate;
      }
      _audioSubscription = companion.statuses.listen(_companionStatus);
      if (!_audioOpened.isCompleted) _audioOpened.complete(true);
    }
    if (_interrupted.isCompleted || _closing) {
      throw StateError('MDK preparation cancelled');
    }
    _initializePlayer();
    _connectAudioClock();
    _holdClock(options.startPosition.inMilliseconds);
    _audioReadyPosition = options.startPosition.inMilliseconds;
    _videoDecoding = options.videoDecoding;
    _applyVideoDecoders();
    _player.setProperty('subtitle', '0');
    _player.setProperty(
      'avio.headers',
      media.requestPolicy.headers.entries
          .map((entry) => '${entry.key}: ${entry.value}\r\n')
          .join(),
    );
    // Read drops are reconnects, not source failures: the demuxer reopens the
    // connection and playback continues at the same byte offset. EOF stays a
    // real end for VOD, and only live treats EOF as a dead connection.
    _player.setProperty('avio.reconnect', '1');
    _player.setProperty('avio.rw_timeout', '30000000');
    _player.setProperty('avio.reconnect_streamed', '1');
    _player.setProperty('avio.reconnect_on_network_error', '1');
    _player.setProperty('avio.reconnect_delay_max', '2');
    // Bound the retry window so a dead host still reaches the failure path.
    _player.setProperty('avio.reconnect_delay_total_max', isLive ? '30' : '10');
    if (isLive) {
      // A live playlist reaching EOF is a disconnect, not the end of media.
      _player.setProperty('avio.reconnect_at_eof', '1');
    }
    _player.setBufferRange(
      min: options.maxBufferAhead.inMilliseconds.clamp(1, 1000),
      max: options.maxBufferAhead.inMilliseconds.clamp(
        1,
        OpenOptions.maximumBufferAhead.inMilliseconds,
      ),
    );
    setRate(options.rate);
    _startPosition = options.startPosition;
    // Both real pipelines prepare while paused at the user's selected volume.
    setVolume(options.volume, options.audioGainDb);
    _mediaUri = _uri(uri ?? media.uri);
    _armFailover(uri ?? media.uri);
    _silent = silent;
    _player.media = _mediaUri;
    _player.activeSubtitleTracks = const [];
    if (_silent || _audioCompanion != null) {
      _player.activeAudioTracks = const [];
    }
    if (audioOnly) _player.activeVideoTracks = const [];
    final result = await _active(_player.prepare());
    if (_closing || _closed || result < 0) {
      throw StateError('MDK preparation failed');
    }
    if (!await _active(_prepared.future)) {
      throw StateError('MDK tracks did not prepare');
    }
    await _active(_paused.future);
    if (_closing || _closed) throw StateError('MDK preparation cancelled');
    final info = _player.mediaInfo;
    _live = isLive || _player.isLive;
    _durationMilliseconds = info.duration;
    final video = info.video?.firstOrNull;
    if ((video == null || audioOnly) && !_live) {
      // Pure audio never enters confirmVideoFrame. Confirm its resume target
      // here, while still paused, before publishing a ready source.
      final position = await _active(
        _player.seek(
          position: options.startPosition.inMilliseconds,
          flags: _preciseSeek,
        ),
      );
      if (position < 0) throw StateError('MDK audio position did not prepare');
      _preparedAudioPosition = position;
      _audioTargetReady = true;
      _audioDecoded = true;
    }
    VideoDimensions? dimensions;
    if (!audioOnly &&
        video != null &&
        video.codec.width > 0 &&
        video.codec.height > 0) {
      var width = video.codec.width;
      var height = (video.codec.height / video.codec.par).round();
      if (video.rotation % 180 == 90) (width, height) = (height, width);
      dimensions = VideoDimensions(width, height);
    }
    _dimensions = dimensions;
    _openCompleted = true;
    return FvpMediaInfo(
      duration: _live || info.duration <= 0
          ? Duration.zero
          : Duration(milliseconds: info.duration),
      dimensions: dimensions,
      hasAudio: audio != null || (!silent && info.audio?.isNotEmpty == true),
      hasVideo: !audioOnly && info.video?.isNotEmpty == true,
    );
  }

  /// Decoder preference for the current open. Re-applied before every reopen
  /// so a software fallback survives an in-place repair.
  void _applyVideoDecoders() {
    _player.videoDecoders = fvpVideoDecoders(
      operatingSystem: Platform.operatingSystem,
      decoding: _videoDecoding,
    );
  }

  // Keep a borrowed descriptor alive until confirmed native disposal.
  String _uri(Uri uri) => switch (uri.scheme) {
    'file' => uri.toFilePath(),
    'fd' => 'fd:${uri.host}',
    _ => uri.toString(),
  };

  @override
  Future<int> createTexture() => _textureCreation = () async {
    // Live registers its texture before playback starts. Reuse it so the
    // render callback keeps a single destination instead of replacing it.
    if (_readyTexture case final texture? when texture >= 0) return texture;
    final texture = await _player.updateTexture(
      width: _dimensions?.width,
      height: _dimensions?.height,
      fit: false,
    );
    if (!_closing && !_closed && texture >= 0) {
      _readyTexture = texture;
      _textureDimensions = _dimensions;
    }
    return texture;
  }();

  @override
  Future<bool> confirmVideoFrame() async {
    _connectAudioClock();
    _holdClock(_startPosition.inMilliseconds);
    if (_live) {
      // Live playback starts during prepare, before this texture exists, so
      // MDK's one-shot `render.video 1st_frame` event is already consumed and
      // will never arrive. The texture player installs its render callback when
      // the texture is created and refreshes it for every following frame, so
      // the output is live. Never pause or seek a live pipeline here: that
      // interrupts the stream the engine has already started.
      _videoRendered = true;
      return true;
    }
    var result = await _active(
      _player.seek(
        position: _startPosition.inMilliseconds,
        flags: _preciseSeek,
      ),
    );
    if (result < 0) return false;
    if (await _awaitFirstFrame()) return true;
    if (_closed || _closing || _interrupted.isCompleted) return false;
    // Retry only when the decoder itself opened: that is the stalled-output
    // case this recovery targets. A decoder that never opened is a broken
    // source, and a second seek would only delay the failure.
    if (!_videoDecoded) return false;
    // The demuxer opened but delivered no image. Retry once on the same player
    // before the open is reported as failed; the engine still owns the total
    // open deadline, so this cannot hang the page.
    _firstFrameTimeouts++;
    _firstFrame.reset();
    result = await _active(
      _player.seek(
        position: _startPosition.inMilliseconds,
        flags: _preciseSeek,
      ),
    );
    if (result < 0) return false;
    return _awaitFirstFrame();
  }

  /// Bounds the one-shot first-frame confirmation. A timeout is a failed
  /// attempt, not an infinite wait behind the black preparation overlay.
  Future<bool> _awaitFirstFrame() {
    return _active(_firstFrame.ready(directSurface: false))
        .timeout(_firstFrameTimeout, onTimeout: () => false);
  }

  void _connectAudioClock() {
    if (_audioClock != nullptr) return;
    if (_audioCompanion case final companion?) {
      _audioClock = audio_activity.bili_fvp_audio_clock(
        _player.nativeHandle,
        companion._player.nativeHandle,
      );
      if (_audioClock == nullptr) {
        throw StateError('Audio master clock unavailable');
      }
    }
  }

  Future<void> _pauseAndWait() async {
    _player.state = mdk.PlaybackState.paused;
    while (!_player.waitFor(mdk.PlaybackState.paused, timeout: 0)) {
      // waitFor(Stopped) can join native I/O even with a zero timeout. Keep
      // normal pause polling on Paused and use the asynchronous EOF evidence.
      if (_ended ||
          _repreparing ||
          _observedState == mdk.PlaybackState.stopped &&
              _player.mediaStatus.test(mdk.MediaStatus.end)) {
        _ended = _player.mediaStatus.test(mdk.MediaStatus.end);
        return;
      }
      await _active(Future<void>.delayed(const Duration(milliseconds: 10)));
    }
  }

  @override
  Future<bool> confirmAudio() async {
    var revision = _nativeSeekRevision;
    if (_audioCompanion case final companion?) {
      final ready = await _active(companion.confirmAudio());
      if (revision != _nativeSeekRevision || _repreparing) return false;
      _audioDecoded = ready;
      return ready;
    }
    if (!await _active(_audioOpened.future)) return false;
    if (revision != _nativeSeekRevision ||
        _repreparing ||
        _closed ||
        _closing ||
        _ended) {
      return false;
    }
    final target = positionMilliseconds;
    if (!_live &&
        _dimensions == null &&
        (!_audioTargetReady || (target - _audioReadyPosition).abs() > 100)) {
      final seeking = seek(Duration(milliseconds: target));
      revision = _nativeSeekRevision;
      if (await seeking < 0 || revision != _nativeSeekRevision) return false;
    }
    while (!_player.mediaStatus.test(mdk.MediaStatus.prepared) ||
        (!_live && _dimensions == null && !_audioTargetReady)) {
      if (_ended ||
          _closed ||
          _closing ||
          _repreparing ||
          revision != _nativeSeekRevision) {
        return false;
      }
      await _active(Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    if (revision != _nativeSeekRevision) return false;
    _audioDecoded = true;
    return true;
  }

  @override
  void play() {
    ++_playIntentRevision;
    _playbackStarted = true;
    _playRequested = true;
    _videoStallHeldAudio = false;
    _audioCompanion?.play();
    audio_activity.bili_fvp_audio_clock_play(_audioClock);
    _playingClock
      ..reset()
      ..start();
    _native?.state = mdk.PlaybackState.playing;
  }

  void _holdClock(int position) =>
      audio_activity.bili_fvp_audio_clock_hold(_audioClock, position);
  @override
  void pause() {
    ++_playIntentRevision;
    _playRequested = false;
    _videoStallHeldAudio = false;
    if (_dimensions == null && _native != null) {
      _preparedAudioPosition = positionMilliseconds;
    }
    _playingClock.stop();
    _audioCompanion?.pause();
    if (_seekCancelled == null) {
      _holdClock(_audioCompanion?.positionMilliseconds ?? positionMilliseconds);
    }
    // Keep EOF stopped so replay can prepare it before requesting a pause.
    if (!_closed && !_ended && !_repreparing) {
      _native?.state = mdk.PlaybackState.paused;
    }
  }

  @override
  Future<void> pauseAndWait() async {
    await pauseAndConfirm();
  }

  @override
  Future<bool> pauseAndConfirm() async {
    if (_closed) return true;
    ++_playIntentRevision;
    _playRequested = false;
    _videoStallHeldAudio = false;
    if (_closing || _ended || _repreparing) return false;
    if (_audioCompanion case final companion?) {
      if (!await companion.pauseAndConfirm()) return false;
      if (_seekCancelled == null) _holdClock(companion.positionMilliseconds);
    }
    await _pauseAndWait();
    return !_ended && !_repreparing;
  }

  @override
  void interrupt() {
    _playRequested = false;
    _videoStallHeldAudio = false;
    _stallRecovery.suspend();
    ++_liveReloadEpoch;
    _liveReloading = false;
    _holdClock(_audioCompanion?.positionMilliseconds ?? positionMilliseconds);
    final cancelled = _seekCancelled;
    if (cancelled != null && !cancelled.isCompleted) cancelled.complete(-2);
    if (!_interrupted.isCompleted) _interrupted.complete();
    _audioCompanion?.interrupt();
    if (!_closed && _native != null) {
      // Clear the video source as well as retiring the audio companion.
      _native!.media = '';
      _native!.state = mdk.PlaybackState.stopped;
    }
  }

  @override
  Future<int> seek(Duration target, {bool restart = false}) async {
    _playRequested = false;
    _videoStallHeldAudio = false;
    final forward = target.inMilliseconds - positionMilliseconds;
    final flags =
        !_ended &&
            !_repreparing &&
            forward > 0 &&
            forward <= bufferedMilliseconds
        ? const mdk.SeekFlag(mdk.SeekFlag.fromStart | mdk.SeekFlag.inCache)
        : _preciseSeek;
    final revision = ++_nativeSeekRevision;
    final cancelled = _seekCancelled = Completer<int>();
    // Freeze the old timeline until video acknowledges pause. Moving its master
    // to a backward target before that acknowledgement can strand an old frame.
    if (!_repreparing) {
      _holdClock(_audioCompanion?.positionMilliseconds ?? positionMilliseconds);
    }
    _audioCompanion?.pause();
    _playingClock.stop();
    _audioReadyPosition = target.inMilliseconds;
    _audioTargetReady = false;
    var reuseRetirement = _repreparing;
    int? confirmedPosition;
    bool isCancelled() =>
        cancelled.isCompleted || revision != _nativeSeekRevision;
    Future<int> restoreTarget() async {
      _repreparing = true;
      if (!reuseRetirement) {
        _retiringSeek ??= _retireSeek().whenComplete(
          () => _retiringSeek = null,
        );
      }
      await _retiringSeek;
      // A replacement reuses cancelSeek's completed teardown once. A native
      // busy/unloaded reply after prepare needs a fresh teardown of that load.
      reuseRetirement = false;
      if (isCancelled()) return -2;
      audio_activity.bili_fvp_audio_clock_seek(_audioClock);
      // Keep a software fallback across an in-place reopen; decoders must be
      // installed before the source is loaded, matching the initial open.
      _applyVideoDecoders();
      _player.media = _mediaUri;
      _player.activeSubtitleTracks = const [];
      if (_silent || _audioCompanion != null) {
        _player.activeAudioTracks = const [];
      }
      final result = await _active(
        _player.prepare(position: target.inMilliseconds, flags: _preciseSeek),
      );
      if (isCancelled()) return -2;
      if (result < 0) return result;
      _ended = false;
      return result;
    }

    Future<bool> pauseTarget() async {
      _player.state = mdk.PlaybackState.paused;
      while (!_player.waitFor(mdk.PlaybackState.paused, timeout: 0)) {
        if (isCancelled() || _observedState == mdk.PlaybackState.stopped) {
          return false;
        }
        await _active(Future<void>.delayed(const Duration(milliseconds: 10)));
      }
      return true;
    }

    Future<int> prepareTarget() async {
      await _retiringSeek;
      return seekFvpTarget(
        isCancelled: isCancelled,
        needsPrepare: () => restart || _ended || _repreparing,
        prepare: restoreTarget,
        pauseAndWait: pauseTarget,
        seek: () {
          audio_activity.bili_fvp_audio_clock_seek(_audioClock);
          return _active(
            _player.seek(position: target.inMilliseconds, flags: flags),
          );
        },
      );
    }

    try {
      final result = await _active(
        Future.any([prepareTarget(), cancelled.future]),
      );
      final audio = _audioCompanion;
      if (result >= 0 && !isCancelled() && audio != null) {
        final audioResult = await _active(
          Future.any([
            audio.seek(Duration(milliseconds: result), restart: restart),
            cancelled.future,
          ]),
        );
        if (audioResult < 0 || isCancelled()) return audioResult;
        if ((audioResult - result).abs() > 100) return -8;
        if (!await _active(
          Future.any([
            audio.confirmAudio(),
            cancelled.future.then((_) => false),
          ]),
        )) {
          return isCancelled() ? -2 : -8;
        }
      }
      if (isCancelled()) return -2;
      if (result >= 0) confirmedPosition = result;
      if (result >= 0 &&
          revision == _nativeSeekRevision &&
          _dimensions == null) {
        _preparedAudioPosition = result;
        _audioTargetReady = true;
        _audioDecoded = true;
      }

      return result;
    } finally {
      if (revision == _nativeSeekRevision) {
        // Only this seek may end its clock override. A retired callback cannot
        // freeze the replacement at an old target or release its audio early.
        _holdClock(
          confirmedPosition ??
              _audioCompanion?.positionMilliseconds ??
              _audioReadyPosition,
        );
        // A confirmed target is authoritative, including a backward seek.
        if (confirmedPosition case final confirmed?) {
          _lastKnownPosition = confirmed;
        }
        _seekCancelled = null;
        _repreparing = false;
        if (!_closed && !_closing) {
          _audioBuffering =
              _audioCompanion?._player.mediaStatus.test(
                mdk.MediaStatus.buffering | mdk.MediaStatus.stalled,
              ) ??
              false;
          _buffering(
            _player.mediaStatus.test(
              mdk.MediaStatus.buffering | mdk.MediaStatus.stalled,
            ),
          );
        }
      }
    }
  }

  @override
  Future<void> cancelSeek() => _cancelSeek();

  Future<void> _cancelSeek({bool retire = false}) async {
    final cancelled = _seekCancelled;
    if (!retire && (cancelled == null || cancelled.isCompleted)) return;
    if (_native == null || _closed || _closing) return;
    ++_nativeSeekRevision;
    _repreparing = true;
    if (cancelled != null && !cancelled.isCompleted) cancelled.complete(-2);
    _retiringSeek ??= _retireSeek().whenComplete(() => _retiringSeek = null);
    // Stop/dispose can supersede the replacement before anyone awaits it.
    unawaited(
      _retiringSeek!.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    await Future.wait([
      _retiringSeek!,
      // Shared transport cancellation retires both tracks' HTTP readers. The
      // audio demuxer must stop even if video has not reached its seek yet.
      if (_audioCompanion case final audio?) audio._cancelSeek(retire: true),
    ]);
  }

  Future<void> _retireSeek() async {
    // Changing media also aborts an in-flight prepare, whose playback state
    // can already be Stopped while its network open is still pending.
    _player.media = '';
    _player.state = mdk.PlaybackState.stopped;
    while (true) {
      if (_closed || _closing || _interrupted.isCompleted) {
        throw StateError('MDK seek retirement cancelled');
      }
      if (_player.waitFor(mdk.PlaybackState.stopped, timeout: 0)) break;
      await _active(Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    // Native teardown has retired its callbacks. Drain queued Dart replies
    // before reusing fvp's single prepare-completion slot.
    await _active(Future<void>.delayed(Duration.zero));
  }

  // Preparation, backward and uncached seeks use ordinary precise demux seek.
  static const _preciseSeek = mdk.SeekFlag(mdk.SeekFlag.fromStart);
  @override
  void setRate(double rate) {
    _rate = rate;
    _audioCompanion?.setRate(rate);
    _player.playbackRate = rate;
  }

  @override
  void setVolume(double volume, double gainDb) {
    _audioCompanion?.setVolume(volume, gainDb);
    _player.volume = volume / 100;
    // Updating base volume must not rebuild an unchanged MDK audio filter.
    // Apply gain while paused, before the target timeline advances.
    if (_appliedGainDb == gainDb) return;
    _player.setProperty(
      'audio.avfilter',
      gainDb == 0 ? '' : 'volume=${gainDb}dB',
    );
    _appliedGainDb = gainDb;
  }

  @override
  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    if (_closed) return;
    _closing = true;
    interrupt();
    _watchdog?.cancel();
    _watchdog = null;
    if (_observingLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
      _observingLifecycle = false;
    }

    // Own a late CreateRT reply before deleting the native player.
    try {
      await _textureCreation;
    } on Object {
      // Texture creation already reports its failure; release remains required.
    }
    _closed = true;
    _readyTexture = null;
    await _native?.disposeAsync();
    audio_activity.bili_fvp_audio_clock_release(_audioClock);
    _audioClock = nullptr;
    await _audioSubscription?.cancel();
    await _audioCompanion?.dispose();
    _audioCompanion = null;
    // Destruction joins MDK's decoder threads. Only then can the observer's
    // opaque state be freed; unregistering alone is not a callback barrier.
    audio_activity.bili_fvp_audio_release(_audioActivity);
    _audioActivity = nullptr;
    await _statusSubscription?.cancel();
    await _eventSubscription?.cancel();
    await _stateSubscription?.cancel();
    await _statuses.close();
  }
}
