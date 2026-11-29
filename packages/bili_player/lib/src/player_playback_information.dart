import '../android_audio_output.dart';
import 'player_diagnostics.dart';

/// Optional, read-only sampling. It must not open media or change playback.
abstract interface class PlayerInformationSource {
  Future<PlayerPlaybackInformation?> inspectPlaybackInformation();
}

/// Bounded in-place repairs performed for the current source. Zero means the
/// path stayed untouched; these are evidence for slow or unstable networks, not
/// a product playback state.
final class PlaybackRecoveryStats {
  const PlaybackRecoveryStats({
    this.readerRecoveries = 0,
    this.stallRecoveries = 0,
    this.liveReloads = 0,
    this.sourceFailovers = 0,
    this.firstFrameTimeouts = 0,
    this.softwareDecoderFallbacks = 0,
    this.maxAvSyncSeconds,
  });

  /// Reader failures reopened in place at the confirmed position.
  final int readerRecoveries;

  /// Frozen pictures detected by the position watchdog and reopened.
  final int stallRecoveries;

  /// Live readers reopened by the player instead of the page.
  final int liveReloads;

  /// Mirror lines adopted after the preferred line and its recoveries failed.
  final int sourceFailovers;

  /// Opens whose first-frame confirmation timed out.
  final int firstFrameTimeouts;

  /// Sessions that switched to software decoding after a hardware fault.
  final int softwareDecoderFallbacks;

  /// Largest absolute audio/video clock gap observed while playing.
  final double? maxAvSyncSeconds;

  bool get isIdle =>
      readerRecoveries == 0 &&
      stallRecoveries == 0 &&
      liveReloads == 0 &&
      sourceFailovers == 0 &&
      firstFrameTimeouts == 0 &&
      softwareDecoderFallbacks == 0 &&
      maxAvSyncSeconds == null;
}

/// Safe native measurements for one source generation. Missing values mean
/// unavailable, never zero. Contains no paths, URLs, headers or track IDs.
final class PlayerPlaybackInformation {
  const PlayerPlaybackInformation({
    required this.generation,
    required this.backend,
    this.diagnostics,
    this.recovery,
    this.hardwareDecoder,
    this.videoCodec,
    this.audioCodec,
    this.atmosSource = false,
    this.audioOutputFormat,
    this.audioDecoder,
    this.appleJocRenderedPackets,
    this.sourceFps,
    this.outputFps,
    this.videoBitrate,
    this.audioBitrate,
    this.videoNominalBitrate,
    this.audioNominalBitrate,
    this.pixelFormat,
    this.hardwarePixelFormat,
    this.colorMatrix,
    this.colorLevels,
    this.colorPrimaries,
    this.transferFunction,
    this.hdrFormat,
    this.videoOutput,
    this.audioOutput,
    this.actualOpenSlMode,
    this.requestedOpenSlMode,
    this.requestedAudioDriver,
    this.avSyncSeconds,
    this.audioPositionSeconds,
    this.videoPositionSeconds,
    this.frameDrops,
    this.decoderDrops,
    this.cacheBytes,
    this.cacheSpeed,
    this.cacheSeconds,
    this.audioGainDb,
  });

  final int generation;
  final String backend;
  final PlayerDiagnostics? diagnostics;

  /// In-place repairs performed for this source, if the backend reports them.
  final PlaybackRecoveryStats? recovery;
  final String? hardwareDecoder, videoCodec, audioCodec;
  final bool atmosSource;
  final String? audioOutputFormat;
  bool get encodedAudioOutput =>
      audioOutputFormat?.startsWith('spdif-') == true ||
      audioOutputFormat == 'E-AC-3 JOC' ||
      audioOutputFormat == 'E-AC-3';
  final String? audioDecoder;
  final int? appleJocRenderedPackets;
  final double? sourceFps, outputFps;
  final double? videoBitrate, audioBitrate;

  /// Native stream metadata, distinct from measured demuxer bitrates.
  final double? videoNominalBitrate, audioNominalBitrate;
  final String? pixelFormat, colorMatrix, colorPrimaries, transferFunction;

  /// Human-readable dynamic range, e.g. Dolby Vision P8 or HDR10.
  final String? hdrFormat;
  final String? hardwarePixelFormat, colorLevels;
  final String? videoOutput, audioOutput;
  final AndroidAudioDriver? requestedAudioDriver;
  final OpenSlPerformanceMode? requestedOpenSlMode, actualOpenSlMode;

  /// Native A−V difference and per-track timestamps, in seconds.
  final double? avSyncSeconds, audioPositionSeconds, videoPositionSeconds;
  final int? frameDrops, decoderDrops;

  /// Forward packet cache in bytes; read speed is bytes per second.
  final int? cacheBytes;
  final double? cacheSpeed, cacheSeconds;
  final double? audioGainDb;

  PlayerPlaybackInformation withGeneration(int generation) =>
      PlayerPlaybackInformation(
        generation: generation,
        backend: backend,
        diagnostics: switch (diagnostics) {
          final info? => PlayerDiagnostics(
            generation: generation,
            position: info.position,
            hasDecodedVideo: info.hasDecodedVideo,
            hasDecodedAudio: info.hasDecodedAudio,
            hasVideoOutput: info.hasVideoOutput,
            outputWidth: info.outputWidth,
            outputHeight: info.outputHeight,
            videoWidth: info.videoWidth,
            videoHeight: info.videoHeight,
            audioChannels: info.audioChannels,
            audioSampleRate: info.audioSampleRate,
            videoCodec: info.videoCodec,
            audioCodec: info.audioCodec,
          ),
          null => null,
        },
        recovery: recovery,
        hardwareDecoder: hardwareDecoder,
        videoCodec: videoCodec,
        audioCodec: audioCodec,
        atmosSource: atmosSource,
        audioOutputFormat: audioOutputFormat,
        audioDecoder: audioDecoder,
        appleJocRenderedPackets: appleJocRenderedPackets,
        sourceFps: sourceFps,
        outputFps: outputFps,
        videoBitrate: videoBitrate,
        audioBitrate: audioBitrate,
        videoNominalBitrate: videoNominalBitrate,
        audioNominalBitrate: audioNominalBitrate,
        pixelFormat: pixelFormat,
        hardwarePixelFormat: hardwarePixelFormat,
        colorMatrix: colorMatrix,
        colorLevels: colorLevels,
        colorPrimaries: colorPrimaries,
        transferFunction: transferFunction,
        hdrFormat: hdrFormat,
        videoOutput: videoOutput,
        audioOutput: audioOutput,
        actualOpenSlMode: actualOpenSlMode,
        requestedOpenSlMode: requestedOpenSlMode,
        requestedAudioDriver: requestedAudioDriver,
        avSyncSeconds: avSyncSeconds,
        audioPositionSeconds: audioPositionSeconds,
        videoPositionSeconds: videoPositionSeconds,
        frameDrops: frameDrops,
        decoderDrops: decoderDrops,
        cacheBytes: cacheBytes,
        cacheSpeed: cacheSpeed,
        cacheSeconds: cacheSeconds,
        audioGainDb: audioGainDb,
      );
}
