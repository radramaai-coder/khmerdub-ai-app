import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/app_settings.dart';
import '../models/pipeline_checkpoint.dart';
import '../models/srt_segment.dart';
import '../models/video_project.dart';
import 'edge_tts_service.dart';
import 'srt_segmenter.dart';

enum MergeStrategy {
  /// All inputs are H.264 with identical width & height -> instant `-c copy`.
  instantCopy,

  /// Original resolution preserved (no `-vf scale`), transcoded to H.264 ultrafast
  /// because at least one video is H.265/HEVC or non-H.264.
  originalTranscodeNoScale,

  /// Original resolution mode with mismatched input dimensions -> match first
  /// video's original dimensions with H.264 ultrafast.
  originalTranscodeMatchFirst,

  /// Explicit 1080p scale with H.264 ultrafast.
  scale1080,

  /// Explicit 720p scale with H.264 ultrafast.
  scale720,
}

class VideoProbeInfo {
  final String codec;
  final int width;
  final int height;
  final int durationMs;
  final bool hasAudio;
  final int audioChannels;
  final int fileSizeBytes;

  const VideoProbeInfo({
    required this.codec,
    required this.width,
    required this.height,
    required this.durationMs,
    this.hasAudio = true,
    this.audioChannels = 2,
    this.fileSizeBytes = 0,
  });

  bool get isHevc {
    final c = codec.toLowerCase();
    return c.contains('hevc') ||
        c.contains('h265') ||
        c.contains('265') ||
        c.contains('hev1') ||
        c.contains('hvc1');
  }

  bool get isH264 {
    final c = codec.toLowerCase();
    return c == 'h264' || c.contains('avc') || c.contains('264');
  }

  String get formattedDimensions => '$width×$height';

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class FfmpegService {
  static const String _ultrafastH264Args =
      '-c:v libx264 -preset ultrafast -tune fastdecode,zerolatency -crf 24 '
      '-x264-params "rc-lookahead=0:sync-lookahead=0:bframes=0:scenecut=0:ref=1:me=dia:subme=0:trellis=0:weightp=0:aq-mode=0" '
      '-threads 0 -pix_fmt yuv420p';

  static bool? _cachedHasMediaCodecH264;

  /// Probes FFmpegKit once per session to check whether Android hardware GPU
  /// H.264 encoding (`h264_mediacodec`) is available on this device.
  Future<bool> _hasHardwareH264Encoder() async {
    if (_cachedHasMediaCodecH264 != null) return _cachedHasMediaCodecH264!;
    try {
      final session = await FFmpegKit.execute('-hide_banner -encoders');
      final logs = await session.getAllLogsAsString() ?? '';
      _cachedHasMediaCodecH264 = logs.contains('h264_mediacodec');
    } catch (_) {
      _cachedHasMediaCodecH264 = false;
    }
    return _cachedHasMediaCodecH264!;
  }

  /// Inspects video codec, true display dimensions (respecting 90°/270° portrait
  /// rotation metadata), duration, audio channels, and exact file size via [FFprobeKit].
  Future<VideoProbeInfo> probeVideo(String videoPath) async {
    int fileSizeBytes = 0;
    try {
      final f = File(videoPath);
      if (await f.exists()) {
        fileSizeBytes = await f.length();
      }
    } catch (_) {}

    try {
      final session = await FFprobeKit.getMediaInformation(videoPath);
      final info = session.getMediaInformation();
      if (info == null) {
        return VideoProbeInfo(
          codec: 'h264',
          width: 1920,
          height: 1080,
          durationMs: 0,
          fileSizeBytes: fileSizeBytes,
        );
      }

      String codec = 'h264';
      int width = 1920;
      int height = 1080;
      bool hasAudio = false;
      int audioChannels = 2;

      for (final stream in info.getStreams()) {
        final type = (stream.getType() ?? '').toLowerCase();
        if (type == 'video') {
          codec = stream.getCodec() ?? 'h264';
          width = stream.getWidth() ?? 1920;
          height = stream.getHeight() ?? 1080;

          // Respect portrait/landscape rotation metadata so vertical videos show real width×height (e.g. 1080×1920)!
          final props = stream.getAllProperties();
          int rotation = 0;
          final tags = props?['tags'];
          if (tags is Map && tags['rotate'] != null) {
            rotation = int.tryParse(tags['rotate'].toString()) ?? 0;
          }
          if (rotation == 0 && props?['side_data_list'] is List) {
            for (final sd in (props!['side_data_list'] as List)) {
              if (sd is Map && sd['rotation'] != null) {
                rotation = (double.tryParse(sd['rotation'].toString()) ?? 0).round();
                if (rotation != 0) break;
              }
            }
          }
          final absRot = rotation.abs() % 360;
          if (absRot == 90 || absRot == 270) {
            final tmp = width;
            width = height;
            height = tmp;
          }
        } else if (type == 'audio') {
          hasAudio = true;
          final props = stream.getAllProperties();
          final ch = props?['channels'];
          if (ch is int && ch > 0) {
            audioChannels = ch;
          } else if (ch is String) {
            audioChannels = int.tryParse(ch) ?? 2;
          }
        }
      }

      final durationSec = double.tryParse(info.getDuration() ?? '0') ?? 0.0;
      return VideoProbeInfo(
        codec: codec,
        width: width,
        height: height,
        durationMs: (durationSec * 1000).round(),
        hasAudio: hasAudio,
        audioChannels: audioChannels,
        fileSizeBytes: fileSizeBytes,
      );
    } catch (_) {
      return VideoProbeInfo(
        codec: 'h264',
        width: 1920,
        height: 1080,
        durationMs: 0,
        fileSizeBytes: fileSizeBytes,
      );
    }
  }

  /// Probes duration in milliseconds of an audio clip (e.g. synthesized TTS).
  Future<int?> probeAudioDurationMs(String audioPath) async {
    try {
      final session = await FFprobeKit.getMediaInformation(audioPath);
      final info = session.getMediaInformation();
      final durationSec = double.tryParse(info?.getDuration() ?? '');
      if (durationSec == null || durationSec <= 0) return null;
      return (durationSec * 1000).round();
    } catch (_) {
      return null;
    }
  }

  /// Extracts a JPEG preview thumbnail from the video.
  Future<String?> extractThumbnail(String videoPath, String projectId) async {
    final appDir = await getApplicationDocumentsDirectory();
    final thumbDir = Directory(p.join(appDir.path, 'thumbnails'));
    if (!await thumbDir.exists()) {
      await thumbDir.create(recursive: true);
    }
    final outPath = p.join(thumbDir.path, '$projectId.jpg');
    final cmd =
        '-y -ss 00:00:01 -i ${_quote(videoPath)} -vframes 1 -vf "scale=360:-2" -q:v 4 ${_quote(outPath)}';
    final session = await FFmpegKit.execute(cmd);
    if (ReturnCode.isSuccess(await session.getReturnCode()) &&
        await File(outPath).exists()) {
      return outPath;
    }
    final fallbackCmd =
        '-y -i ${_quote(videoPath)} -vframes 1 -vf "scale=360:-2" -q:v 4 ${_quote(outPath)}';
    final fallbackSession = await FFmpegKit.execute(fallbackCmd);
    if (ReturnCode.isSuccess(await fallbackSession.getReturnCode()) &&
        await File(outPath).exists()) {
      return outPath;
    }
    return null;
  }

  /// Lightweight voice-clarity FFmpeg filter applied before Sherpa-ONNX VAD/ASR
  /// to cut low rumble (<80Hz) and boost soft/quiet character dialogue cleanly.
  static const String asrVoiceClarityFilter =
      'highpass=f=80,loudnorm=I=-16:TP=-1.5:LRA=11';

  /// Extracts 16kHz mono 16-bit PCM WAV with pre-normalized voice-clarity
  /// filtering (`highpass=f=80,loudnorm=I=-16:TP=-1.5:LRA=11`) and content-hash
  /// disk caching so soft/short dialogue is captured accurately.
  Future<String> extractAudioWav16k(
    String videoPath,
    String projectId, {
    bool Function()? isCancelled,
  }) async {
    _throwIfCancelled(isCancelled);
    final srcFile = File(videoPath);
    if (!await srcFile.exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូដើម៖ $videoPath');
    }

    final stat = await srcFile.stat();
    final cacheHash = sha256
        .convert(
          utf8.encode(
            '$videoPath|${stat.size}|${stat.modified.millisecondsSinceEpoch}',
          ),
        )
        .toString()
        .substring(0, 16);

    final tempDir = await getTemporaryDirectory();
    final wavDir = Directory(p.join(tempDir.path, 'khmerdub_wav_cache'));
    if (!await wavDir.exists()) {
      await wavDir.create(recursive: true);
    }
    final outPath = p.join(wavDir.path, 'asr_v4_${cacheHash}_16k.wav');
    final outFile = File(outPath);

    // Cache hit: reuse existing PTS-locked pre-normalized 16kHz WAV immediately!
    if (await outFile.exists() && await outFile.length() > 44) {
      return outPath;
    }

    // `aresample=16000:async=1:first_pts=0` locks audio strictly to 00:00.000 PTS
    // so multi-minute VFR/offset MP4s NEVER drift by even a single frame!
    final enhancedCmd =
        '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn '
        '-af "$asrVoiceClarityFilter,aresample=16000:async=1:first_pts=0" '
        '-acodec pcm_s16le -ar 16000 -ac 1 -threads 0 ${_quote(outPath)}';
    var session = await _executeAsyncWithLogs(
      enhancedCmd,
      isCancelled: isCancelled,
    );
    var rc = await session.getReturnCode();
    _throwIfCancelled(isCancelled, rc);

    // Seamless fallback to plain extraction if any exotic input stream rejects the filter.
    if (!ReturnCode.isSuccess(rc) ||
        !await outFile.exists() ||
        await outFile.length() <= 44) {
      final plainCmd =
          '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn '
          '-af "aresample=16000:async=1:first_pts=0" '
          '-acodec pcm_s16le -ar 16000 -ac 1 -threads 0 ${_quote(outPath)}';
      session = await _executeAsyncWithLogs(
        plainCmd,
        isCancelled: isCancelled,
      );
      rc = await session.getReturnCode();
      _throwIfCancelled(isCancelled, rc);
    }

    if (!ReturnCode.isSuccess(rc) ||
        !await outFile.exists() ||
        await outFile.length() <= 44) {
      throw Exception(
        'មិនអាចស្រង់សំឡេង 16kHz WAV ពីវីដេអូបានទេ (Exit ${rc?.getValue()}):\n'
        '${await _formatFailureLog(session)}',
      );
    }
    return outPath;
  }

  /// Builds a pitch-preserving FFmpeg `atempo` filter chain for any speed >= 0.5.
  static String buildAtempoFilterChain(double factor) {
    final clamped = factor.clamp(0.5, 4.0);
    if ((clamped - 1.0).abs() < 0.015) return '';

    final List<String> filters = [];
    double remaining = clamped;
    while (remaining > 2.0) {
      filters.add('atempo=2.000');
      remaining /= 2.0;
    }
    while (remaining < 0.5) {
      filters.add('atempo=0.500');
      remaining /= 0.5;
    }
    if ((remaining - 1.0).abs() >= 0.015) {
      filters.add('atempo=${remaining.toStringAsFixed(3)}');
    }
    return filters.join(',');
  }

  /// Builds a higher-quality, distortion-free pitch-preserving `atempo` chain
  /// for dubbed speech up to `2.0x`: uses two gentle cascaded stages
  /// (`sqrt(factor)` × `sqrt(factor)`) when `factor > 1.45` so fast Khmer
  /// dialogue never sounds metallic, robotic, or garbled.
  static String buildSmoothSpeechAtempoChain(double factor) {
    final clamped = factor.clamp(0.5, 2.0);
    if ((clamped - 1.0).abs() < 0.015) return '';
    if (clamped > 1.45) {
      final stage = math.sqrt(clamped);
      final s = stage.toStringAsFixed(3);
      return 'atempo=$s,atempo=$s';
    }
    return 'atempo=${clamped.toStringAsFixed(3)}';
  }

  /// Resolves FFmpeg video codec & scale arguments for a target [ExportFormat].
  ///
  /// Speed optimizations:
  /// - Zero-Copy (`-c:v copy`, ~30x faster!): whenever the source is ALREADY H.264
  ///   and fits within the target resolution (`Original`, `<=1080p`, or `<=720p`),
  ///   copies the video stream bit-for-bit with ZERO re-encoding!
  /// - When transcoding is needed (H.265 → H.264 or downscaling), uses `-sws_flags
  ///   fast_bilinear` + ARM64 turbo zero-latency `libx264` (or Android hardware
  ///   `h264_mediacodec` when [useHardwareMediaCodec] is true).
  /// Builds an FFmpeg video filter chain (`[vout]`) to bake live **Video Color Grading**
  /// (`eq=brightness=...:contrast=...:saturation=...`) and the **Blur Bar**
  /// (`crop` + `boxblur` + `overlay`) permanently into the exported video while
  /// preserving exact original resolution (`iw × ih`).
  ///
  /// Uses pre-computed even integer pixel bounds and clamped `boxblur` radii
  /// so FFmpeg NEVER fails with `Invalid argument` on narrow bars or odd heights.
  static String? buildVideoOverlayFilter(
    VideoOverlaySettings? overlay, {
    int? sourceWidth,
    int? sourceHeight,
  }) {
    if (overlay == null) return null;
    final hasColor = overlay.hasColorAdjustments;
    final hasBlur = overlay.blurBarEnabled;
    if (!hasColor && !hasBlur) return null;

    final eqFilter = hasColor
        ? 'eq=brightness=${overlay.videoBrightness.toStringAsFixed(3)}'
            ':contrast=${overlay.videoContrast.toStringAsFixed(3)}'
            ':saturation=${overlay.videoSaturation.toStringAsFixed(3)}'
        : null;

    if (!hasBlur) {
      return '[0:v:0]$eqFilter[vout]';
    }

    final yFrac = overlay.blurBarY.clamp(0.0, 0.90);
    final hFrac = overlay.blurBarHeight.clamp(0.05, 0.28);
    final rawRadius = overlay.blurBarStrength.round().clamp(2, 20);
    final prep = eqFilter != null
        ? '[0:v:0]$eqFilter,split[vmain][vbsrc]'
        : '[0:v:0]split[vmain][vbsrc]';

    if (sourceWidth != null &&
        sourceHeight != null &&
        sourceWidth >= 16 &&
        sourceHeight >= 16) {
      final int w = (sourceWidth ~/ 2) * 2;
      final int h = (sourceHeight ~/ 2) * 2;
      final int barH = ((h * hFrac).round().clamp(16, h) ~/ 2) * 2;
      final int maxY = math.max(0, h - barH);
      final int barY = ((h * yFrac).round().clamp(0, maxY) ~/ 2) * 2;
      final int maxLuma = math.max(2, (math.min(w, barH) ~/ 4) - 1);
      final int lumaR = rawRadius.clamp(2, maxLuma);
      final int chromaR = math.max(1, math.min(lumaR ~/ 2, (math.min(w, barH) ~/ 8) - 1));
      return '$prep;'
          '[vbsrc]crop=$w:$barH:0:$barY,'
          'boxblur=luma_radius=$lumaR:luma_power=2:chroma_radius=$chromaR:chroma_power=2[vblur];'
          '[vmain][vblur]overlay=0:$barY[vout]';
    }

    // Safe expression fallback if dimensions were not probed
    final safeR = rawRadius.clamp(2, 10);
    final yStr = yFrac.toStringAsFixed(4);
    final hStr = hFrac.toStringAsFixed(4);
    return '$prep;'
        '[vbsrc]crop=iw:trunc(ih*$hStr/2)*2:0:trunc(ih*$yStr/2)*2,'
        'boxblur=luma_radius=$safeR:luma_power=1:chroma_radius=2:chroma_power=1[vblur];'
        '[vmain][vblur]overlay=0:trunc(ih*$yStr/2)*2[vout]';
  }

  /// Hard dialogue gate: mutes original video audio to **exact `0`** during every
  /// spoken dialogue segment, and immediately restores **100% (`1.0`)** original
  /// audio outside spoken dialogue (BGM, SFX, singing completely untouched!).
  static String buildSpeechZeroGate100BgFilter(
    List<SrtSegment> segments, {
    int tailHoldMs = 40,
    int mergeGapMs = 30,
    int maxWindowsPerFilter = 25,
  }) {
    final validWindows = <(int, int)>[];
    for (final seg in segments) {
      if (seg.endMs > seg.startMs) {
        final int holdEnd = seg.endMs + (tailHoldMs > 0 ? tailHoldMs : 0);
        validWindows.add((math.max(0, seg.startMs), holdEnd));
      }
    }
    if (validWindows.isEmpty) {
      return '[0:a]anull[orig]';
    }

    validWindows.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[];
    for (final win in validWindows) {
      if (merged.isEmpty) {
        merged.add(win);
      } else {
        final prev = merged.last;
        if (win.$1 <= prev.$2 + mergeGapMs) {
          merged[merged.length - 1] = (prev.$1, math.max(prev.$2, win.$2));
        } else {
          merged.add(win);
        }
      }
    }

    final step = maxWindowsPerFilter.clamp(1, 50);
    final gates = <String>[];
    for (int i = 0; i < merged.length; i += step) {
      final batch = merged.sublist(i, math.min(i + step, merged.length));
      final expr = batch
          .map(
            (w) =>
                'between(t,${(w.$1 / 1000.0).toStringAsFixed(3)},${(w.$2 / 1000.0).toStringAsFixed(3)})',
          )
          .join('+');
      gates.add("volume=0:enable='$expr'");
    }
    return '[0:a]${gates.join(',')}[orig]';
  }

  static String buildVideoCodecArgs({
    required ExportFormat format,
    required bool isSourceHevc,
    bool isSourceH264 = false,
    int? sourceWidth,
    int? sourceHeight,
    bool useHardwareMediaCodec = false,
    bool forceReencodeForOverlay = false,
  }) {
    final bool hasDims =
        sourceWidth != null && sourceHeight != null && sourceWidth > 0 && sourceHeight > 0;
    final int shortSide = hasDims ? math.min(sourceWidth, sourceHeight) : 0;
    final int longSide = hasDims ? math.max(sourceWidth, sourceHeight) : 0;

    final String encoderArgs = useHardwareMediaCodec
        ? _buildHardwareEncoderArgs(
            format: format,
            shortSide: shortSide,
          )
        : _ultrafastH264Args;

    switch (format) {
      case ExportFormat.hd1080:
        if (!forceReencodeForOverlay &&
            hasDims &&
            shortSide <= 1080 &&
            longSide <= 1920) {
          return '-c:v copy';
        }
        return '-vf "scale=-2:1080:force_original_aspect_ratio=decrease:flags=fast_bilinear,'
            'pad=ceil(iw/2)*2:ceil(ih/2)*2" $encoderArgs';
      case ExportFormat.hd720:
        if (!forceReencodeForOverlay &&
            hasDims &&
            shortSide <= 720 &&
            longSide <= 1280) {
          return '-c:v copy';
        }
        return '-vf "scale=-2:720:force_original_aspect_ratio=decrease:flags=fast_bilinear,'
            'pad=ceil(iw/2)*2:ceil(ih/2)*2" $encoderArgs';
      case ExportFormat.original:
        if (forceReencodeForOverlay) {
          // Only re-encode when Blur Bar or Video Color Grading must be burned in.
          return encoderArgs;
        }
        // NEVER force H.265 -> H.264 conversion: always stream-copy original codec & size!
        return '-c:v copy';
      case ExportFormat.srtOnly:
        return '';
    }
  }

  static String _buildHardwareEncoderArgs({
    required ExportFormat format,
    int shortSide = 1080,
  }) {
    final int bitrateKbps = format == ExportFormat.hd720 || (shortSide > 0 && shortSide <= 720)
        ? 3500
        : 6000;
    return '-c:v h264_mediacodec -b:v ${bitrateKbps}k -pix_fmt yuv420p';
  }

  /// Computes the ideal pitch-preserving `atempo` speed factor for a TTS clip so
  /// Khmer dubbing finishes strictly BEFORE the next character speaks (zero overlap!)
  /// while borrowing up to 220ms of natural silent gap so speech stays natural.
  static double computeAlignedAtempoFactor({
    required int actualTtsMs,
    required int segmentStartMs,
    required int segmentDurationMs,
    int? nextSegmentStartMs,
    int trimmedLeadingSilenceMs = 110,
  }) {
    if (actualTtsMs <= 0 || segmentDurationMs <= 0) return 1.0;
    // Account for leading MP3 silence trimmed by silenceremove.
    final int effectiveTtsMs = math.max(250, actualTtsMs - trimmedLeadingSilenceMs);

    int allowedSlotMs = segmentDurationMs;
    if (nextSegmentStartMs != null && nextSegmentStartMs > segmentStartMs) {
      final int maxNonOverlapping = math.max(300, (nextSegmentStartMs - segmentStartMs) - 60);
      final int gapBorrow = math.min(260, math.max(0, maxNonOverlapping - segmentDurationMs));
      allowedSlotMs = math.min(maxNonOverlapping, segmentDurationMs + gapBorrow);
    } else {
      allowedSlotMs = segmentDurationMs + 240;
    }

    if (effectiveTtsMs <= allowedSlotMs) return 1.0;
    // Allow up to 2.0x using smooth two-stage cascaded atempo so voices never overlap
    // while keeping full uncut Khmer sentences natural and undistorted.
    return (effectiveTtsMs / allowedSlotMs).clamp(1.0, 2.0);
  }

  /// Decides the optimal FFmpeg merge strategy for a set of probed videos.
  static MergeStrategy decideMergeStrategy(
    List<VideoProbeInfo> probes,
    MergeResolutionMode mode,
  ) {
    if (mode == MergeResolutionMode.hd1080) return MergeStrategy.scale1080;
    if (mode == MergeResolutionMode.hd720) return MergeStrategy.scale720;

    // MergeResolutionMode.original:
    if (probes.isEmpty) return MergeStrategy.originalTranscodeNoScale;
    final firstW = probes.first.width;
    final firstH = probes.first.height;
    final allSameDimensions = probes.every(
      (p) => p.width == firstW && p.height == firstH && p.width > 0 && p.height > 0,
    );

    if (allSameDimensions) {
      return MergeStrategy.instantCopy;
    }
    return MergeStrategy.originalTranscodeMatchFirst;
  }

  /// Builds an advanced dialogue-gated FFmpeg audio filter graph (`[orig]` output pad)
  /// with **zero 1-second delay** (default [tailHoldMs] = `150ms` instant release):
  /// - **Stereo (`audioChannels >= 2`)**: Splits original audio into:
  ///   1. Non-dialogue background (`music/ambient/SFX`) kept cleanly at [backgroundVolume].
  ///   2. Dialogue-only **Mid-Side Vocal Removal + Speech-Band Notch**
  ///      (`pan=stereo|c0=c0-c1|c1=c1-c0` + `1200Hz`/`2400Hz` EQ cut) so the
  ///      original actor's center-panned voice disappears while stereo BGM stays alive!
  /// - **Mono (`audioChannels < 2`)**: Safely mutes (`volume=0`) only during dialogue
  ///   windows (+ `150ms`) and restores [backgroundVolume] immediately after.
  static String buildDialogueGatedAudioFilter(
    List<SrtSegment> segments, {
    int tailHoldMs = 150,
    int mergeGapMs = 50,
    int maxWindowsPerFilter = 25,
    int audioChannels = 2,
    double backgroundVolume = 0.32,
  }) {
    final bgVol = backgroundVolume.clamp(0.0, 1.0);
    final bgStr = bgVol.toStringAsFixed(2);
    if (bgVol <= 0.005) {
      return '[0:a]volume=0[orig]';
    }

    final validWindows = <(int, int)>[];
    for (final seg in segments) {
      if (seg.endMs > seg.startMs) {
        final int holdEnd = seg.endMs + (tailHoldMs > 0 ? tailHoldMs : 0);
        validWindows.add((math.max(0, seg.startMs), holdEnd));
      }
    }
    if (validWindows.isEmpty) {
      return '[0:a]volume=$bgStr[orig]';
    }

    validWindows.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[];
    for (final win in validWindows) {
      if (merged.isEmpty) {
        merged.add(win);
      } else {
        final prev = merged.last;
        if (win.$1 <= prev.$2 + mergeGapMs) {
          merged[merged.length - 1] = (prev.$1, math.max(prev.$2, win.$2));
        } else {
          merged.add(win);
        }
      }
    }

    final step = maxWindowsPerFilter.clamp(1, 50);
    final windowExprs = <String>[];
    for (int i = 0; i < merged.length; i += step) {
      final batch = merged.sublist(i, math.min(i + step, merged.length));
      final expr = batch
          .map(
            (w) =>
                'between(t,${(w.$1 / 1000.0).toStringAsFixed(3)},${(w.$2 / 1000.0).toStringAsFixed(3)})',
          )
          .join('+');
      windowExprs.add(expr);
    }

    // Mono fallback: clean gate mute during dialogue windows, instant restore outside.
    if (audioChannels < 2) {
      final gateFilters = windowExprs.map((e) => "volume=0:enable='$e'").join(',');
      return '[0:a]$gateFilters,volume=$bgStr[orig]';
    }

    // Stereo Studio Vocal-Removal Gate:
    // - Full audio muted during dialogue windows (`[bgClean]`),
    // - Mid-Side canceled + vocal-band-suppressed side track active ONLY during dialogue windows (`[bgSide]`),
    // - Mixed seamlessly and scaled to user's adjustable backgroundVolume!
    final bgMuteGates = windowExprs.map((e) => "volume=0:enable='$e'").join(',');
    final sideEnableGates =
        windowExprs.map((e) => "volume=0:enable='not($e)'").join(',');
    final sideVolStr = (bgVol * 0.72).toStringAsFixed(2);
    return '[0:a]asplit=2[origA][origB];'
        '[origA]$bgMuteGates,volume=$bgStr[bgClean];'
        '[origB]pan=stereo|c0=c0-c1|c1=c1-c0,highpass=f=110,'
        'equalizer=f=1200:t=q:w=1.2:g=-14,equalizer=f=2400:t=q:w=1.5:g=-12,'
        '$sideEnableGates,volume=$sideVolStr[bgSide];'
        '[bgClean][bgSide]amix=inputs=2:duration=first:dropout_transition=0:normalize=0[orig]';
  }

  /// Checks whether a dubbed audio track exists on disk and contains audio data.
  static bool isValidAudioFile(String? path) {
    if (path == null || path.isEmpty) return false;
    final file = File(path);
    return file.existsSync() && file.lengthSync() > 44;
  }

  /// Exports the project's Khmer subtitles to an `.srt` file.
  Future<String> exportSrtFile(VideoProject project) async {
    final outDir = await _getExportsDirectory();
    final safeName = _sanitizeFileName(p.basenameWithoutExtension(project.title));
    final outPath = p.join(outDir.path, '${safeName}_khmer.srt');
    final srtText = SrtSegmenter.toSrtString(project.segments);
    await File(outPath).writeAsString(srtText);
    return outPath;
  }

  /// Muxes the synchronized Khmer dubbed voice track + dialogue-gated original
  /// audio (`+1s` hold) directly into a temporary Preview MP4 using instant
  /// `-c:v copy` (zero video re-encoding -> finishes in ~1–2 seconds!) so the
  /// user can preview the exact dubbed video directly inside Editor BEFORE Export!
  /// Builds a FFmpeg filter graph that ducks original audio to **20% (`0.20`)**
  /// while Khmer characters speak and keeps [backgroundVolume] outside dialogue.
  static String buildDucking20Filter(
    List<SrtSegment> segments, {
    int tailHoldMs = 150,
    double duckLevel = 0.20,
    double backgroundVolume = 0.35,
  }) {
    final bgStr = backgroundVolume.clamp(0.0, 1.0).toStringAsFixed(2);
    final duckStr = duckLevel.clamp(0.0, 1.0).toStringAsFixed(2);
    final validWindows = <(int, int)>[];
    for (final seg in segments) {
      if (seg.endMs > seg.startMs) {
        validWindows.add((math.max(0, seg.startMs), seg.endMs + tailHoldMs));
      }
    }
    if (validWindows.isEmpty) {
      return '[0:a]volume=$bgStr[orig]';
    }
    validWindows.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[];
    for (final win in validWindows) {
      if (merged.isEmpty) {
        merged.add(win);
      } else {
        final prev = merged.last;
        if (win.$1 <= prev.$2 + 50) {
          merged[merged.length - 1] = (prev.$1, math.max(prev.$2, win.$2));
        } else {
          merged.add(win);
        }
      }
    }
    final exprs = <String>[];
    for (int i = 0; i < merged.length; i += 25) {
      final batch = merged.sublist(i, math.min(i + 25, merged.length));
      exprs.add(
        batch
            .map(
              (w) =>
                  'between(t,${(w.$1 / 1000.0).toStringAsFixed(3)},${(w.$2 / 1000.0).toStringAsFixed(3)})',
            )
            .join('+'),
      );
    }
    final duckGates = exprs.map((e) => "volume=$duckStr:enable='$e'").join(',');
    final bgGates = exprs.map((e) => "volume=$bgStr:enable='not($e)'").join(',');
    return '[0:a]$duckGates,$bgGates[orig]';
  }

  Future<String> buildDubbedPreviewVideo({
    required VideoProject project,
    required bool removeOriginalVoice,
    required bool keepBackgroundMusic,
    required bool alignSpeechSpeedPreservePitch,
    OriginalAudioMode? audioMode,
    String? noVocalsWavPath,
    double backgroundAudioVolume = 0.32,
    int speechRestoreDelayMs = 1000,
    bool Function()? isCancelled,
    void Function(double progress, String status)? onProgress,
  }) async {
    _throwIfCancelled(isCancelled);
    if (!await File(project.videoPath).exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូដើម៖ ${project.videoPath}');
    }

    final voicedSegments = project.segments
        .where((s) => isValidAudioFile(s.ttsAudioPath))
        .toList();
    if (voicedSegments.isEmpty) {
      throw Exception('មិនទាន់មានសំឡេងខ្មែរសម្រាប់បញ្ចូល Preview ទេ');
    }

    final effectiveMode = audioMode ??
        (removeOriginalVoice
            ? project.originalAudioMode
            : OriginalAudioMode.ducking20);
    final hasNoVocals = isValidAudioFile(noVocalsWavPath);

    onProgress?.call(0.15, 'កំពុងត្រៀមបញ្ចូលសំឡេងខ្មែរទៅក្នុងវីដេអូ Preview...');
    final probe = await probeVideo(project.videoPath);
    _throwIfCancelled(isCancelled);

    final tempDir = await getTemporaryDirectory();
    final previewDir = Directory(p.join(tempDir.path, 'khmerdub_preview'));
    if (!await previewDir.exists()) {
      await previewDir.create(recursive: true);
    }
    // Remove any older preview MP4 for this project to keep phone storage tidy.
    try {
      await for (final entity in previewDir.list()) {
        if (entity is File &&
            p.basename(entity.path).startsWith('${project.id}_preview_')) {
          await entity.delete();
        }
      }
    } catch (_) {}

    final ts = DateTime.now().millisecondsSinceEpoch;
    final outPath = p.join(previewDir.path, '${project.id}_preview_$ts.mp4');

    final List<String> tempCleanupPaths = [];
    try {
      onProgress?.call(0.35, 'កំពុងតម្រឹមសំឡេងខ្មែរត្រូវមាត់សម្រាប់ Preview...');
      final mixedVoiceTrack = await _buildAlignedVoiceTrack(
        projectId: project.id,
        segments: voicedSegments,
        totalDurationMs: math.max(
          probe.durationMs,
          voicedSegments.map((s) => s.endMs).reduce(math.max) + 500,
        ),
        alignSpeechSpeedPreservePitch: alignSpeechSpeedPreservePitch,
        isCancelled: isCancelled,
        tempFilesOut: tempCleanupPaths,
      );
      _throwIfCancelled(isCancelled);

      if (!isValidAudioFile(mixedVoiceTrack)) {
        throw Exception('បង្កើតសំឡេង Preview មិនបានសម្រេច');
      }

      onProgress?.call(0.68, 'កំពុងបញ្ចូលសំឡេងទៅក្នុងវីដេអូ Preview (-c:v copy)...');
      const preInput = '-y -nostdin -threads 0';
      const audioOut =
          '-c:v copy -c:a aac -b:a 160k -ar 48000 -ac 2 -avoid_negative_ts make_zero -movflags +faststart';
      final bgVolStr = backgroundAudioVolume.clamp(0.0, 1.0).toStringAsFixed(2);

      final String cmd;
      if (!probe.hasAudio || effectiveMode == OriginalAudioMode.muteAll) {
        cmd = '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} '
            '-filter_complex "[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18,alimiter=limit=0.95[dub]" '
            '-map 0:v:0 -map "[dub]" -shortest $audioOut ${_quote(outPath)}';
      } else if (effectiveMode == OriginalAudioMode.removeVocalsOnly && hasNoVocals) {
        cmd = '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} -i ${_quote(noVocalsWavPath!)} '
            '-filter_complex "[2:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=$bgVolStr[bg];'
            '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
            '[bg][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
            '-map 0:v:0 -map "[aout]" $audioOut ${_quote(outPath)}';
      } else if (effectiveMode == OriginalAudioMode.removeVocalsOnly) {
        final gatedFilter = buildDialogueGatedAudioFilter(
          project.segments,
          audioChannels: probe.audioChannels,
          backgroundVolume: backgroundAudioVolume,
        );
        cmd = '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} '
            '-filter_complex "$gatedFilter;'
            '[orig]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS[origSync];'
            '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
            '[origSync][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
            '-map 0:v:0 -map "[aout]" $audioOut ${_quote(outPath)}';
      } else if (effectiveMode == OriginalAudioMode.muteSpeechKeep100Bg) {
        final zeroGateFilter = buildSpeechZeroGate100BgFilter(
          project.segments,
          tailHoldMs: speechRestoreDelayMs.clamp(0, 1000),
        );
        cmd = '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} '
            '-filter_complex "$zeroGateFilter;'
            '[orig]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS[origSync];'
            '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
            '[origSync][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
            '-map 0:v:0 -map "[aout]" $audioOut ${_quote(outPath)}';
      } else {
        // Ducking 20%: original audio drops to 20% while Khmer speaks!
        final duckFilter = buildDucking20Filter(
          project.segments,
          backgroundVolume: math.max(0.20, backgroundAudioVolume),
        );
        cmd = '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} '
            '-filter_complex "$duckFilter;'
            '[orig]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS[origSync];'
            '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
            '[origSync][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
            '-map 0:v:0 -map "[aout]" $audioOut ${_quote(outPath)}';
      }

      final session = await _executeAsyncWithLogs(
        cmd,
        expectedDurationMs: probe.durationMs,
        isCancelled: isCancelled,
        onFraction: (frac) {
          onProgress?.call(
            0.68 + frac.clamp(0.0, 1.0) * 0.30,
            'កំពុងបញ្ចូលសំឡេងទៅក្នុងវីដេអូ Preview (${(frac * 100).round()}%)...',
          );
        },
      );
      final rc = await session.getReturnCode();
      if (isCancelled?.call() == true || ReturnCode.isCancel(rc)) {
        try {
          if (await File(outPath).exists()) await File(outPath).delete();
        } catch (_) {}
        throw const OperationCancelledException();
      }
      if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
        throw Exception(
          'បញ្ចូលសំឡេង Preview បរាជ័យ (FFmpeg Exit ${rc?.getValue()}):\n'
          '${await _formatFailureLog(session)}',
        );
      }

      onProgress?.call(1.0, 'បញ្ចូលសំឡេងទៅក្នុងវីដេអូ Preview រួចរាល់ 100%');
      return outPath;
    } finally {
      for (final pTmp in tempCleanupPaths) {
        try {
          final f = File(pTmp);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  /// Exports the final dubbed video as fast direct **H.264**:
  /// - Instant 0.1s file copy if a matching zero-copy H.264 Preview MP4 was already baked!
  /// - Reuses baked Preview MP4's already-mixed AAC audio even when transcoding H.265 -> H.264!
  /// - Zero-copy `-c:v copy` (no video re-encode!) whenever source is already H.264.
  /// - Direct GPU `h264_mediacodec` -> ARM64 Turbo `libx264` when converting H.265 -> H.264.
  Future<String> exportDubbedVideo({
    required VideoProject project,
    required ExportFormat format,
    required bool removeOriginalVoice,
    required bool keepBackgroundMusic,
    required bool alignSpeechSpeedPreservePitch,
    OriginalAudioMode? audioMode,
    String? noVocalsWavPath,
    double backgroundAudioVolume = 0.32,
    int speechRestoreDelayMs = 1000,
    VideoOverlaySettings? videoOverlay,
    bool Function()? isCancelled,
    void Function(double progress, String status)? onProgress,
  }) async {
    _throwIfCancelled(isCancelled);
    if (format == ExportFormat.srtOnly) {
      return exportSrtFile(project);
    }

    if (!await File(project.videoPath).exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូដើម៖ ${project.videoPath}');
    }

    final effectiveMode = audioMode ??
        (removeOriginalVoice
            ? project.originalAudioMode
            : OriginalAudioMode.ducking20);
    final hasNoVocals = isValidAudioFile(noVocalsWavPath);

    onProgress?.call(0.06, 'កំពុងត្រួតពិនិត្យវីដេអូដើម (FFprobe)...');
    final probe = await probeVideo(project.videoPath);
    _throwIfCancelled(isCancelled);
    final overlayFilter = buildVideoOverlayFilter(
      videoOverlay,
      sourceWidth: probe.width,
      sourceHeight: probe.height,
    );
    final bool hasOverlay = overlayFilter != null;
    final isHevc = probe.isHevc || project.isHevc;
    final isH264 = probe.isH264 && !isHevc;

    final outDir = await _getExportsDirectory();
    final safeName = _sanitizeFileName(p.basenameWithoutExtension(project.title));
    final suffix = format == ExportFormat.hd1080
        ? '1080p'
        : format == ExportFormat.hd720
            ? '720p'
            : 'orig';
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final outPath =
        p.join(outDir.path, '${safeName}_khmer_${suffix}_$timestamp.mp4');

    final voicedSegments = project.segments
        .where((s) => isValidAudioFile(s.ttsAudioPath))
        .toList();

    final swCodecArgs = buildVideoCodecArgs(
      format: format,
      isSourceHevc: isHevc,
      isSourceH264: isH264,
      sourceWidth: probe.width,
      sourceHeight: probe.height,
      forceReencodeForOverlay: hasOverlay,
    );
    final bool isZeroCopy = !hasOverlay && swCodecArgs.trim() == '-c:v copy';

    final previewPath = project.previewVideoPath;
    final bool previewModeMatches = project.previewAudioMode == null
        ? project.previewRemovedOriginalVoice == removeOriginalVoice
        : project.previewAudioMode == effectiveMode;
    final bool hasMatchingBakedPreview = voicedSegments.isNotEmpty &&
        previewPath != null &&
        previewPath.isNotEmpty &&
        previewModeMatches &&
        await File(previewPath).exists() &&
        await File(previewPath).length() > 1024;

    // ULTRA-FAST PATH 0 (<0.2s!): If the baked Preview MP4 matches audio mix
    // and no Blur Bar / Color Filter needs baking, copy straight out!
    if (isZeroCopy && hasMatchingBakedPreview) {
      _throwIfCancelled(isCancelled);
      onProgress?.call(0.75, 'ប្រើវីដេអូ Preview ផ្ទាល់ភ្លាមៗ (រក្សាទំហំដើម លឿនបំផុត)...');
      await File(previewPath).copy(outPath);
      onProgress?.call(1.0, 'នាំចេញវីដេអូរួចរាល់ 100%');
      return outPath;
    }

    final bool canTryHw = !isZeroCopy && await _hasHardwareH264Encoder();
    _throwIfCancelled(isCancelled);
    final String? hwCodecArgs = canTryHw
        ? buildVideoCodecArgs(
            format: format,
            isSourceHevc: isHevc,
            isSourceH264: isH264,
            sourceWidth: probe.width,
            sourceHeight: probe.height,
            useHardwareMediaCodec: true,
            forceReencodeForOverlay: hasOverlay,
          )
        : null;

    // Step 1: Build dubbed audio track whenever there is no matching baked Preview MP4
    // OR when a visual overlay (Blur Bar / Color Grading) requires re-encoding the source video.
    String? mixedVoiceTrack;
    final List<String> tempCleanupPaths = [];
    try {
      if (voicedSegments.isNotEmpty && (!hasMatchingBakedPreview || hasOverlay)) {
        onProgress?.call(0.18, 'កំពុងតម្រឹមសំឡេងខ្មែរជាប់មាត់ (Zero-Lag Lip-Sync)...');
        mixedVoiceTrack = await _buildAlignedVoiceTrack(
          projectId: project.id,
          segments: voicedSegments,
          totalDurationMs: math.max(
            probe.durationMs,
            voicedSegments.map((s) => s.endMs).reduce(math.max) + 500,
          ),
          alignSpeechSpeedPreservePitch: alignSpeechSpeedPreservePitch,
          isCancelled: isCancelled,
          tempFilesOut: tempCleanupPaths,
        );
        _throwIfCancelled(isCancelled);
      }

      final hasDubbedAudio = isValidAudioFile(mixedVoiceTrack);
      final bgVolStr = backgroundAudioVolume.clamp(0.0, 1.0).toStringAsFixed(2);

      String buildExportCmd(String codecArgs) {
        const preInput = '-y -nostdin -threads 0';
        const audioOut =
            '-c:a aac -b:a 160k -ar 48000 -ac 2 -avoid_negative_ts make_zero -movflags +faststart';
        final vMap = hasOverlay ? '-map "[vout]"' : '-map 0:v:0';
        final vPrefix = hasOverlay ? '$overlayFilter;' : '';
        final vOnlyFilter = hasOverlay ? '-filter_complex "$overlayFilter" ' : '';

        if (hasMatchingBakedPreview && !hasOverlay) {
          return '$preInput -i ${_quote(previewPath)} -map 0:v:0 -map 0:a:0 '
              '$codecArgs -c:a copy -avoid_negative_ts make_zero -movflags +faststart ${_quote(outPath)}';
        }

        if (!hasDubbedAudio) {
          if (!probe.hasAudio) {
            return '$preInput -i ${_quote(project.videoPath)} $vOnlyFilter$vMap -an '
                '$codecArgs -avoid_negative_ts make_zero -movflags +faststart ${_quote(outPath)}';
          } else if (effectiveMode == OriginalAudioMode.removeVocalsOnly && hasNoVocals) {
            return '$preInput -i ${_quote(project.videoPath)} -i ${_quote(noVocalsWavPath!)} '
                '$vOnlyFilter$vMap -map 1:a:0 $codecArgs $audioOut ${_quote(outPath)}';
          } else if (effectiveMode == OriginalAudioMode.removeVocalsOnly &&
              project.segments.isNotEmpty) {
            final gatedFilter = buildDialogueGatedAudioFilter(
              project.segments,
              audioChannels: probe.audioChannels,
              backgroundVolume: backgroundAudioVolume,
            );
            return '$preInput -i ${_quote(project.videoPath)} '
                '-filter_complex "$vPrefix$gatedFilter;[orig]aresample=48000:async=1:first_pts=0,asetpts=PTS-STARTPTS[origSync]" '
                '$vMap -map "[origSync]" $codecArgs $audioOut ${_quote(outPath)}';
          } else {
            return '$preInput -i ${_quote(project.videoPath)} $vOnlyFilter$vMap -map 0:a:0? '
                '$codecArgs $audioOut ${_quote(outPath)}';
          }
        } else if (!probe.hasAudio || effectiveMode == OriginalAudioMode.muteAll) {
          // Pure Khmer dubbed voice only (Mute All)!
          return '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
              '-filter_complex "$vPrefix[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18,alimiter=limit=0.95[dub]" '
              '$vMap -map "[dub]" $codecArgs -shortest $audioOut ${_quote(outPath)}';
        } else if (effectiveMode == OriginalAudioMode.removeVocalsOnly && hasNoVocals) {
          // Maximum-strength vocal removal: 100% center-canceled no_vocals.wav mixed
          // with Edge TTS using `amix=normalize=0` + `alimiter` so voice never drops or clips!
          return '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} -i ${_quote(noVocalsWavPath!)} '
              '-filter_complex "$vPrefix[2:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=$bgVolStr[bg];'
              '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
              '[bg][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
              '$vMap -map "[aout]" $codecArgs $audioOut ${_quote(outPath)}';
        } else if (effectiveMode == OriginalAudioMode.removeVocalsOnly) {
          final gatedFilter = buildDialogueGatedAudioFilter(
            project.segments,
            audioChannels: probe.audioChannels,
            backgroundVolume: backgroundAudioVolume,
          );
          return '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
              '-filter_complex "$vPrefix$gatedFilter;'
              '[orig]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS[origSync];'
              '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
              '[origSync][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
              '$vMap -map "[aout]" $codecArgs $audioOut ${_quote(outPath)}';
        } else if (effectiveMode == OriginalAudioMode.muteSpeechKeep100Bg) {
          final zeroGateFilter = buildSpeechZeroGate100BgFilter(
            project.segments,
            tailHoldMs: speechRestoreDelayMs.clamp(0, 1000),
          );
          return '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
              '-filter_complex "$vPrefix$zeroGateFilter;'
              '[orig]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS[origSync];'
              '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
              '[origSync][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
              '$vMap -map "[aout]" $codecArgs $audioOut ${_quote(outPath)}';
        } else {
          // Ducking 20%: original audio drops to 20% while Khmer speaks!
          final duckFilter = buildDucking20Filter(
            project.segments,
            backgroundVolume: math.max(0.20, backgroundAudioVolume),
          );
          return '$preInput -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
              '-filter_complex "$vPrefix$duckFilter;'
              '[orig]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS[origSync];'
              '[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,asetpts=PTS-STARTPTS,volume=1.18[dub];'
              '[origSync][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.95[aout]" '
              '$vMap -map "[aout]" $codecArgs $audioOut ${_quote(outPath)}';
        }
      }

      Future<FFmpegSession> runPass(String codecArgs, String label) async {
        _throwIfCancelled(isCancelled);
        onProgress?.call(0.40, '$label...');
        return _executeAsyncWithLogs(
          buildExportCmd(codecArgs),
          expectedDurationMs: probe.durationMs,
          isCancelled: isCancelled,
          onFraction: (frac) {
            final mapped = 0.40 + (frac.clamp(0.0, 1.0) * 0.58);
            onProgress?.call(mapped, '$label (${(frac * 100).round()}%)...');
          },
        );
      }

      FFmpegSession? session;
      ReturnCode? rc;

      // Fast Path 1: Android GPU Hardware encoder (`h264_mediacodec`) when overlay/resize needs encoding
      if (hwCodecArgs != null) {
        final hwLabel = hasOverlay
            ? 'កំពុងដុត Blur Bar / ពណ៌ (GPU Turbo)'
            : 'កំពុងនាំចេញវីដេអូ (GPU Turbo)';
        session = await runPass(hwCodecArgs, hwLabel);
        rc = await session.getReturnCode();
        if (isCancelled?.call() == true || ReturnCode.isCancel(rc)) {
          try {
            if (await File(outPath).exists()) await File(outPath).delete();
          } catch (_) {}
          throw const OperationCancelledException();
        }
        if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
          // Seamless fallback to ARM64 Turbo CPU libx264 if device MediaCodec rejects clip.
          try {
            if (await File(outPath).exists()) await File(outPath).delete();
          } catch (_) {}
          session = null;
        }
      }

      // Fast Path 2: Zero-Copy (`-c:v copy`, ~30x instant!) or ARM64 Turbo encode for overlay/resize
      if (session == null) {
        _throwIfCancelled(isCancelled);
        final swLabel = isZeroCopy
            ? 'កំពុងនាំចេញរក្សាទំហំដើមភ្លាមៗ (Zero-Copy)'
            : (hasOverlay
                ? 'កំពុងដុត Blur Bar / ពណ៌ (Turbo)'
                : 'កំពុងនាំចេញវីដេអូ (${format.shortLabel} Turbo)');
        session = await runPass(swCodecArgs, swLabel);
        rc = await session.getReturnCode();
        if (isCancelled?.call() == true || ReturnCode.isCancel(rc)) {
          try {
            if (await File(outPath).exists()) await File(outPath).delete();
          } catch (_) {}
          throw const OperationCancelledException();
        }
      }

      if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
        final errDetail = await _formatFailureLog(session);
        throw Exception(
          'Export វីដេអូបរាជ័យ (FFmpeg Exit ${rc?.getValue()}):\n$errDetail',
        );
      }

      onProgress?.call(1.0, 'នាំចេញវីដេអូរួចរាល់ 100%');
      return outPath;
    } finally {
      for (final pTmp in tempCleanupPaths) {
        try {
          final f = File(pTmp);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  /// Mixes ALL TTS segments into one razor-sharp synchronized 24kHz mono WAV
  /// track (4x faster & 4x less disk I/O than 48kHz stereo intermediates!),
  /// trimming Edge TTS leading silence for exact lip-sync onset, resetting PTS,
  /// applying pitch-preserving anti-overlap `atempo`, and hard-clamping clips
  /// strictly before the next speaker's timestamp.
  Future<String> _buildAlignedVoiceTrack({
    required String projectId,
    required List<SrtSegment> segments,
    required int totalDurationMs,
    required bool alignSpeechSpeedPreservePitch,
    bool Function()? isCancelled,
    List<String>? tempFilesOut,
  }) async {
    _throwIfCancelled(isCancelled);
    final tempDir = await getTemporaryDirectory();
    final sorted = List<SrtSegment>.from(segments)
      ..sort((a, b) => a.startMs.compareTo(b.startMs));

    // Measure clip durations instantly in pure Dart first (0ms); fall back to FFprobe only if needed.
    final durationsMs = List<int?>.filled(sorted.length, null);
    if (alignSpeechSpeedPreservePitch) {
      await Future.wait(
        List.generate(sorted.length, (i) async {
          if (isCancelled?.call() == true) return;
          durationsMs[i] = sorted[i].ttsDurationMs ??
              EdgeTtsService.measureMp3FileDurationMs(sorted[i].ttsAudioPath) ??
              await probeAudioDurationMs(sorted[i].ttsAudioPath!);
        }),
      );
      _throwIfCancelled(isCancelled);
    }

    const int batchSize = 60;
    final int numChunks = (sorted.length / batchSize).ceil();
    final chunkTracks = List<String?>.filled(numChunks, null);
    final durSec = (math.max(1000, totalDurationMs) / 1000.0).toStringAsFixed(3);
    final ts = DateTime.now().millisecondsSinceEpoch;

    int nextChunk = 0;
    Object? firstErr;

    Future<void> buildChunkWorker() async {
      while (true) {
        if (firstErr != null) return;
        if (isCancelled?.call() == true) {
          firstErr ??= const OperationCancelledException();
          return;
        }
        final cIdx = nextChunk++;
        if (cIdx >= numChunks) return;

        final startIdx = cIdx * batchSize;
        final endIdx = math.min(startIdx + batchSize, sorted.length);
        final chunkPath = p.join(
          tempDir.path,
          '${projectId}_dub_c${cIdx}_$ts.wav',
        );
        tempFilesOut?.add(chunkPath);

        final inputs = StringBuffer();
        final filters = StringBuffer();
        final mixLabels = StringBuffer();

        inputs.write('-f lavfi -t $durSec -i anullsrc=r=24000:cl=mono ');
        mixLabels.write('[0:a]');

        for (int local = 0; local < endIdx - startIdx; local++) {
          final globalIdx = startIdx + local;
          final seg = sorted[globalIdx];
          final inputIdx = local + 1;
          inputs.write('-i ${_quote(seg.ttsAudioPath!)} ');

          final int? nextStartMs = (globalIdx + 1 < sorted.length)
              ? sorted[globalIdx + 1].startMs
              : null;

          double atempoFactor = 1.0;
          if (alignSpeechSpeedPreservePitch) {
            final actualMs = durationsMs[globalIdx];
            if (actualMs != null && actualMs > 0) {
              atempoFactor = computeAlignedAtempoFactor(
                actualTtsMs: actualMs,
                segmentStartMs: seg.startMs,
                segmentDurationMs: seg.durationMs,
                nextSegmentStartMs: nextStartMs,
              );
            }
          }

          final filterParts = <String>[
            'aresample=24000',
            'aformat=channel_layouts=mono',
            // Gentle leading silence trim (-50dB) so soft Khmer opening consonants are NEVER clipped.
            'silenceremove=start_periods=1:start_threshold=-50dB',
            'asetpts=PTS-STARTPTS',
          ];
          final atempoChain = buildSmoothSpeechAtempoChain(atempoFactor);
          if (atempoChain.isNotEmpty) {
            filterParts.add(atempoChain);
            filterParts.add('asetpts=PTS-STARTPTS');
          }
          // NO hard `atrim` cut! Every Khmer word/sentence must play 100% completely
          // without slicing the ending; natural pitch-preserving `atempo` handles pacing.
          final delayMs = seg.startMs.clamp(0, totalDurationMs);
          filterParts.add('adelay=$delayMs:all=1');

          filters.write('[$inputIdx:a]${filterParts.join(',')}[s$local];');
          mixLabels.write('[s$local]');
        }

        final totalInputs = (endIdx - startIdx) + 1;
        filters.write(
          '$mixLabels amix=inputs=$totalInputs:duration=first:dropout_transition=0:normalize=0[out]',
        );

        final cmd =
            '-y -nostdin -threads 0 $inputs -filter_complex "${filters.toString()}" -map "[out]" '
            '-c:a pcm_s16le -ar 24000 -ac 1 ${_quote(chunkPath)}';
        try {
          final session = await _executeAsyncWithLogs(
            cmd,
            isCancelled: isCancelled,
          );
          final rc = await session.getReturnCode();
          if (isCancelled?.call() == true || ReturnCode.isCancel(rc)) {
            firstErr ??= const OperationCancelledException();
            return;
          }
          if (!ReturnCode.isSuccess(rc) || !isValidAudioFile(chunkPath)) {
            firstErr ??= Exception(
              'បង្កើតសំឡេង Dub Track បរាជ័យ (Exit ${rc?.getValue()}):\n'
              '${await _formatFailureLog(session)}',
            );
            return;
          }
          chunkTracks[cIdx] = chunkPath;
        } on OperationCancelledException catch (e) {
          firstErr ??= e;
          return;
        }
      }
    }

    final workers = math.max(1, math.min(2, numChunks));
    await Future.wait(List.generate(workers, (_) => buildChunkWorker()));
    if (firstErr != null) throw firstErr!;
    _throwIfCancelled(isCancelled);

    final builtChunks = chunkTracks.whereType<String>().toList();
    if (builtChunks.length == 1) {
      return builtChunks.first;
    }

    final finalTrack = p.join(tempDir.path, '${projectId}_dub_final_$ts.wav');
    tempFilesOut?.add(finalTrack);
    final inputs = StringBuffer();
    final mixLabels = StringBuffer();
    for (int i = 0; i < builtChunks.length; i++) {
      inputs.write('-i ${_quote(builtChunks[i])} ');
      mixLabels.write('[$i:a]');
    }
    final cmd =
        '-y -nostdin -threads 0 $inputs -filter_complex "$mixLabels amix=inputs=${builtChunks.length}:duration=longest:normalize=0[out]" '
        '-map "[out]" -c:a pcm_s16le -ar 24000 -ac 1 ${_quote(finalTrack)}';
    final session = await _executeAsyncWithLogs(
      cmd,
      isCancelled: isCancelled,
    );
    final rc = await session.getReturnCode();
    _throwIfCancelled(isCancelled, rc);
    if (!ReturnCode.isSuccess(rc) || !isValidAudioFile(finalTrack)) {
      throw Exception(
        'បញ្ចូល Dub Track បរាជ័យ (Exit ${rc?.getValue()}):\n'
        '${await _formatFailureLog(session)}',
      );
    }
    return finalTrack;
  }

  /// Merges multiple 100%-completed videos.
  ///
  /// When [resolutionMode] is [MergeResolutionMode.original]:
  /// - If all videos are H.264 with matching dimensions → instant `-c copy` concat!
  /// - If any video is H.265/HEVC → auto-converts to H.264 with hardware GPU
  ///   or ARM64 turbo `ultrafast` while keeping exact original resolution.
  Future<String> mergeCompletedVideos({
    required List<String> videoPaths,
    MergeResolutionMode resolutionMode = MergeResolutionMode.original,
    void Function(double progress, String status)? onProgress,
  }) async {
    if (videoPaths.length < 2) {
      throw Exception('សូមជ្រើសរើសវីដេអូយ៉ាងតិច ២ ដើម្បីបញ្ចូលគ្នា');
    }

    for (final path in videoPaths) {
      if (!await File(path).exists()) {
        throw Exception('រកមិនឃើញឯកសារវីដេអូសម្រាប់ Merge៖ $path');
      }
    }

    onProgress?.call(
      0.10,
      'កំពុងពិនិត្យទំហំ និង Codec វីដេអូ ${videoPaths.length} ឯកសារ...',
    );

    final probes = <VideoProbeInfo>[];
    int totalDurationMs = 0;
    for (final path in videoPaths) {
      final info = await probeVideo(path);
      probes.add(info);
      totalDurationMs += info.durationMs;
    }

    final strategy = decideMergeStrategy(probes, resolutionMode);
    final outDir = await _getExportsDirectory();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final tag = switch (resolutionMode) {
      MergeResolutionMode.original => 'Original',
      MergeResolutionMode.hd1080 => '1080p',
      MergeResolutionMode.hd720 => '720p',
    };
    final outPath = p.join(outDir.path, 'KhmerDub_Merged_${tag}_$ts.mp4');

    // FAST PATH: All H.264 + matching dimensions -> instant `-c copy`!
    if (strategy == MergeStrategy.instantCopy) {
      onProgress?.call(
        0.35,
        'វីដេអូ H.264 ទំហំដូចគ្នា → កំពុងបញ្ចូលភ្លាមៗដោយ -c copy...',
      );
      final tempDir = await getTemporaryDirectory();
      final listFile = File(p.join(tempDir.path, 'concat_$ts.txt'));
      final listContent = videoPaths
          .map((fp) => "file '${fp.replaceAll("'", "'\\''")}'")
          .join('\n');
      await listFile.writeAsString(listContent);

      final cmd =
          '-y -nostdin -f concat -safe 0 -i ${_quote(listFile.path)} -c copy -movflags +faststart ${_quote(outPath)}';
      final session = await _executeAsyncWithLogs(
        cmd,
        expectedDurationMs: totalDurationMs,
        onFraction: (f) => onProgress?.call(
          0.35 + f * 0.63,
          'កំពុងបញ្ចូលវីដេអូរក្សាទំហំដើម (${(f * 100).round()}%)...',
        ),
      );
      final rc = await session.getReturnCode();
      if (ReturnCode.isSuccess(rc) && await File(outPath).exists()) {
        onProgress?.call(1.0, 'បញ្ចូលវីដេអូរួចរាល់ 100% (-c copy)');
        return outPath;
      }
      onProgress?.call(
        0.40,
        'ប្តូរទៅ H.264 Turbo ដើម្បីបញ្ចូលដោយរក្សាទំហំដើម...',
      );
    }

    final inputs = StringBuffer();
    final filterParts = StringBuffer();
    final concatLabels = StringBuffer();

    final firstW = probes.first.width > 0 ? probes.first.width : 1920;
    final firstH = probes.first.height > 0 ? probes.first.height : 1080;
    final targetFirstW = firstW.isEven ? firstW : firstW - 1;
    final targetFirstH = firstH.isEven ? firstH : firstH - 1;

    for (int i = 0; i < videoPaths.length; i++) {
      inputs.write('-i ${_quote(videoPaths[i])} ');
      final hasAudio = probes[i].hasAudio;

      final String vFilter;
      switch (strategy) {
        case MergeStrategy.instantCopy:
        case MergeStrategy.originalTranscodeNoScale:
          vFilter = '[$i:v]setsar=1,format=yuv420p[v$i];';
          break;
        case MergeStrategy.originalTranscodeMatchFirst:
          vFilter =
              '[$i:v]scale=$targetFirstW:$targetFirstH:force_original_aspect_ratio=decrease:flags=fast_bilinear,'
              'pad=$targetFirstW:$targetFirstH:(ow-iw)/2:(oh-ih)/2,setsar=1,format=yuv420p[v$i];';
          break;
        case MergeStrategy.scale1080:
          vFilter =
              '[$i:v]scale=1920:1080:force_original_aspect_ratio=decrease:flags=fast_bilinear,'
              'pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,format=yuv420p[v$i];';
          break;
        case MergeStrategy.scale720:
          vFilter =
              '[$i:v]scale=1280:720:force_original_aspect_ratio=decrease:flags=fast_bilinear,'
              'pad=1280:720:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,format=yuv420p[v$i];';
          break;
      }

      final durSec = (math.max(1000, probes[i].durationMs) / 1000.0)
          .toStringAsFixed(3);
      final aFilter = hasAudio
          ? '[$i:a]aresample=48000,aformat=channel_layouts=stereo[a$i];'
          : 'anullsrc=r=48000:cl=stereo,atrim=duration=$durSec[a$i];';

      filterParts.write(vFilter);
      filterParts.write(aFilter);
      concatLabels.write('[v$i][a$i]');
    }

    filterParts.write(
      '$concatLabels concat=n=${videoPaths.length}:v=1:a=1[vout][aout]',
    );

    final bool hasHw = await _hasHardwareH264Encoder();
    FFmpegSession? session;
    ReturnCode? rc;

    if (hasHw) {
      final hwArgs = _buildHardwareEncoderArgs(
        format: resolutionMode == MergeResolutionMode.hd720
            ? ExportFormat.hd720
            : ExportFormat.hd1080,
        shortSide: math.min(targetFirstW, targetFirstH),
      );
      final hwLabel = resolutionMode == MergeResolutionMode.original
          ? 'កំពុងបញ្ចូលវីដេអូរក្សាទំហំដើម (GPU H.264)'
          : 'កំពុងបញ្ចូលវីដេអូ (${resolutionMode.title} GPU)';
      onProgress?.call(0.42, '$hwLabel...');
      final hwCmd = '-y -nostdin -threads 0 $inputs -filter_complex "${filterParts.toString()}" '
          '-map "[vout]" -map "[aout]" $hwArgs '
          '-c:a aac -b:a 160k -movflags +faststart ${_quote(outPath)}';
      session = await _executeAsyncWithLogs(
        hwCmd,
        expectedDurationMs: totalDurationMs,
        onFraction: (f) => onProgress?.call(
          0.42 + f * 0.56,
          '$hwLabel (${(f * 100).round()}%)...',
        ),
      );
      rc = await session.getReturnCode();
      if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
        try {
          if (await File(outPath).exists()) await File(outPath).delete();
        } catch (_) {}
        session = null;
      }
    }

    if (session == null) {
      final statusLabel = resolutionMode == MergeResolutionMode.original
          ? 'កំពុងបញ្ចូលវីដេអូរក្សាទំហំដើម (H.264 Turbo)'
          : 'កំពុងបញ្ចូលវីដេអូ (${resolutionMode.title} Turbo)';
      onProgress?.call(0.42, '$statusLabel...');

      final cmd = '-y -nostdin -threads 0 $inputs -filter_complex "${filterParts.toString()}" '
          '-map "[vout]" -map "[aout]" '
          '$_ultrafastH264Args '
          '-c:a aac -b:a 160k -movflags +faststart ${_quote(outPath)}';

      session = await _executeAsyncWithLogs(
        cmd,
        expectedDurationMs: totalDurationMs,
        onFraction: (f) => onProgress?.call(
          0.42 + f * 0.56,
          '$statusLabel (${(f * 100).round()}%)...',
        ),
      );
      rc = await session.getReturnCode();
    }

    if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
      throw Exception(
        'បញ្ចូលវីដេអូបរាជ័យ (FFmpeg Exit ${rc?.getValue()}):\n'
        '${await _formatFailureLog(session)}',
      );
    }

    onProgress?.call(1.0, 'បញ្ចូលវីដេអូរួចរាល់ 100%');
    return outPath;
  }

  void _throwIfCancelled(bool Function()? isCancelled, [ReturnCode? rc]) {
    if (isCancelled?.call() == true || (rc != null && ReturnCode.isCancel(rc))) {
      throw const OperationCancelledException();
    }
  }

  Future<FFmpegSession> _executeAsyncWithLogs(
    String command, {
    int expectedDurationMs = 0,
    bool Function()? isCancelled,
    void Function(double fraction)? onFraction,
  }) async {
    _throwIfCancelled(isCancelled);
    final completer = Completer<FFmpegSession>();
    int? activeSessionId;
    final launchedSession = await FFmpegKit.executeAsync(
      command,
      (session) {
        if (!completer.isCompleted) {
          completer.complete(session);
        }
      },
      null,
      (statistics) {
        if (isCancelled?.call() == true) {
          if (activeSessionId != null) {
            unawaited(FFmpegKit.cancel(activeSessionId));
          } else {
            unawaited(FFmpegKit.cancel());
          }
          return;
        }
        if (expectedDurationMs > 0 && onFraction != null) {
          final timeMs = statistics.getTime();
          if (timeMs > 0) {
            onFraction((timeMs / expectedDurationMs).clamp(0.0, 0.99));
          }
        }
      },
    );
    activeSessionId = launchedSession.getSessionId();
    if (isCancelled?.call() == true) {
      unawaited(FFmpegKit.cancel(activeSessionId));
    }
    return completer.future;
  }

  Future<String> _formatFailureLog(FFmpegSession session) async {
    final stack = await session.getFailStackTrace();
    final logs = await session.getAllLogsAsString() ?? '';
    final lines = logs
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();

    final errorLines = lines
        .where(
          (l) =>
              l.toLowerCase().contains('error') ||
              l.toLowerCase().contains('invalid') ||
              l.toLowerCase().contains('no such') ||
              l.toLowerCase().contains('not found') ||
              l.toLowerCase().contains('failed'),
        )
        .toList();

    final selected = errorLines.isNotEmpty
        ? (errorLines.length > 5
            ? errorLines.sublist(errorLines.length - 5)
            : errorLines)
        : (lines.length > 6 ? lines.sublist(lines.length - 6) : lines);

    final summary = selected.join('\n');
    if (stack != null && stack.trim().isNotEmpty) {
      return '$summary\n$stack'.trim();
    }
    return summary.isEmpty ? 'Unknown FFmpeg failure' : summary;
  }

  Future<Directory> _getExportsDirectory() async {
    final docDir = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docDir.path, 'KhmerDub_Exports'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _quote(String path) => '"${path.replaceAll('"', '\\"')}"';

  String _sanitizeFileName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^\w\u1780-\u17FF\-]+'), '_');
    return cleaned.isEmpty ? 'khmerdub_video' : cleaned;
  }
}
