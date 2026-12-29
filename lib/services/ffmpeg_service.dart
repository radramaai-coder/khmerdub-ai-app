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

import '../models/srt_segment.dart';
import '../models/video_project.dart';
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

  const VideoProbeInfo({
    required this.codec,
    required this.width,
    required this.height,
    required this.durationMs,
    this.hasAudio = true,
    this.audioChannels = 2,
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
}

class FfmpegService {
  static const String _ultrafastH264Args =
      '-c:v libx264 -preset ultrafast -tune fastdecode -crf 24 -threads 0 -pix_fmt yuv420p';

  /// Inspects video codec, dimensions, duration, and audio channels via [FFprobeKit].
  Future<VideoProbeInfo> probeVideo(String videoPath) async {
    try {
      final session = await FFprobeKit.getMediaInformation(videoPath);
      final info = session.getMediaInformation();
      if (info == null) {
        return const VideoProbeInfo(
          codec: 'h264',
          width: 1920,
          height: 1080,
          durationMs: 0,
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
      );
    } catch (_) {
      return const VideoProbeInfo(
        codec: 'h264',
        width: 1920,
        height: 1080,
        durationMs: 0,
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
  Future<String> extractAudioWav16k(String videoPath, String projectId) async {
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
    final outPath = p.join(wavDir.path, 'asr_v3_${cacheHash}_16k.wav');
    final outFile = File(outPath);

    // Cache hit: reuse existing pre-normalized 16kHz WAV immediately!
    if (await outFile.exists() && await outFile.length() > 44) {
      return outPath;
    }

    final enhancedCmd =
        '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn -af "$asrVoiceClarityFilter" '
        '-acodec pcm_s16le -ar 16000 -ac 1 -threads 0 ${_quote(outPath)}';
    var session = await _executeAsyncWithLogs(enhancedCmd);
    var rc = await session.getReturnCode();

    // Seamless fallback to plain extraction if any exotic input stream rejects the filter.
    if (!ReturnCode.isSuccess(rc) ||
        !await outFile.exists() ||
        await outFile.length() <= 44) {
      final plainCmd =
          '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn -acodec pcm_s16le -ar 16000 -ac 1 -threads 0 ${_quote(outPath)}';
      session = await _executeAsyncWithLogs(plainCmd);
      rc = await session.getReturnCode();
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

  /// Resolves FFmpeg video codec & scale arguments for a target [ExportFormat].
  ///
  /// - [ExportFormat.original] omits `-vf` scaling completely to preserve exact
  ///   original width/height and aspect ratio.
  /// - Whenever source is H.265/HEVC, auto-transcodes with
  ///   `-c:v libx264 -preset ultrafast -crf 23 -pix_fmt yuv420p` for fast
  ///   mobile `arm64-v8a` encoding without hanging.
  static String buildVideoCodecArgs({
    required ExportFormat format,
    required bool isSourceHevc,
  }) {
    switch (format) {
      case ExportFormat.hd1080:
        return '-vf "scale=-2:1080:force_original_aspect_ratio=decrease,pad=ceil(iw/2)*2:ceil(ih/2)*2" '
            '$_ultrafastH264Args';
      case ExportFormat.hd720:
        return '-vf "scale=-2:720:force_original_aspect_ratio=decrease,pad=ceil(iw/2)*2:ceil(ih/2)*2" '
            '$_ultrafastH264Args';
      case ExportFormat.original:
        if (isSourceHevc) {
          // Auto-convert H.265 -> H.264 ultrafast while keeping exact original resolution (no -vf scale).
          return _ultrafastH264Args;
        }
        return '-c:v copy';
      case ExportFormat.srtOnly:
        return '';
    }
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
    final allH264 = probes.every((p) => p.isH264 && !p.isHevc);

    if (allSameDimensions && allH264) {
      return MergeStrategy.instantCopy;
    }
    if (allSameDimensions) {
      return MergeStrategy.originalTranscodeNoScale;
    }
    return MergeStrategy.originalTranscodeMatchFirst;
  }

  /// Builds a dialogue-gated FFmpeg audio filter graph (`[orig]` output pad)
  /// that mutes the original video audio **100% (`volume=0`) ONLY during spoken
  /// character dialogue segments PLUS a [tailHoldMs] (`1000ms` = 1 full second)
  /// hold after dialogue ends**, then immediately restores original music,
  /// ambient sound effects, and singing to **100% (`volume=1.0`)**!
  ///
  /// - Overlapping or near-adjacent windows (`<= mergeGapMs`) are merged into
  ///   clean continuous mute spans so there are no micro-clicks between phrases.
  /// - Windows are batched (`maxWindowsPerFilter` per chained `volume` filter)
  ///   so even long movies with hundreds of lines never overflow FFmpeg's
  ///   expression parser.
  static String buildDialogueGatedAudioFilter(
    List<SrtSegment> segments, {
    int tailHoldMs = 1000,
    int mergeGapMs = 50,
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

    final batchFilters = <String>[];
    final step = maxWindowsPerFilter.clamp(1, 50);
    for (int i = 0; i < merged.length; i += step) {
      final batch = merged.sublist(i, math.min(i + step, merged.length));
      final expr = batch
          .map(
            (w) =>
                'between(t,${(w.$1 / 1000.0).toStringAsFixed(3)},${(w.$2 / 1000.0).toStringAsFixed(3)})',
          )
          .join('+');
      batchFilters.add("volume=0:enable='$expr'");
    }

    return '[0:a]${batchFilters.join(',')}[orig]';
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

  /// Exports the final dubbed video with Khmer Edge TTS audio overlay,
  /// dialogue-gated 100% original speech muting (keeping music, ambient SFX &
  /// singing 100% untouched), pitch-preserving speed alignment, live FFmpeg
  /// progress updates, and fast `ultrafast` H.265 → H.264.
  Future<String> exportDubbedVideo({
    required VideoProject project,
    required ExportFormat format,
    required bool removeOriginalVoice,
    required bool keepBackgroundMusic,
    required bool alignSpeechSpeedPreservePitch,
    void Function(double progress, String status)? onProgress,
  }) async {
    if (format == ExportFormat.srtOnly) {
      return exportSrtFile(project);
    }

    if (!await File(project.videoPath).exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូដើម៖ ${project.videoPath}');
    }

    onProgress?.call(0.06, 'កំពុងត្រួតពិនិត្យ Codec វីដេអូ (FFprobe)...');
    final probe = await probeVideo(project.videoPath);
    final isHevc = probe.isHevc || project.isHevc;

    final outDir = await _getExportsDirectory();
    final safeName = _sanitizeFileName(p.basenameWithoutExtension(project.title));
    final suffix = format == ExportFormat.hd1080
        ? '1080p_h264'
        : format == ExportFormat.hd720
            ? '720p_h264'
            : (isHevc ? 'orig_h264' : 'orig');
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final outPath =
        p.join(outDir.path, '${safeName}_khmer_${suffix}_$timestamp.mp4');

    final voicedSegments = project.segments
        .where((s) => isValidAudioFile(s.ttsAudioPath))
        .toList();

    final videoCodecArgs = buildVideoCodecArgs(
      format: format,
      isSourceHevc: isHevc,
    );

    // Step 1: Build dubbed audio track ONLY if valid TTS segments exist.
    String? mixedVoiceTrack;
    if (voicedSegments.isNotEmpty) {
      onProgress?.call(0.18, 'កំពុងតម្រឹមសំឡេងខ្មែរត្រូវមាត់ (រក្សា Pitch)...');
      mixedVoiceTrack = await _buildAlignedVoiceTrack(
        projectId: project.id,
        segments: voicedSegments,
        totalDurationMs: math.max(
          probe.durationMs,
          voicedSegments.map((s) => s.endMs).reduce(math.max) + 1000,
        ),
        alignSpeechSpeedPreservePitch: alignSpeechSpeedPreservePitch,
      );
    }

    // Explicitly verify dubbed audio file exists BEFORE adding `-i "$dubbedAudio"`.
    final hasDubbedAudio = isValidAudioFile(mixedVoiceTrack);

    final statusPrefix = isHevc
        ? 'កំពុងបម្លែង H.265 → H.264 (ultrafast)'
        : 'កំពុងនាំចេញវីដេអូ (${format.shortLabel})';
    onProgress?.call(0.40, '$statusPrefix...');

    final String cmd;
    if (!hasDubbedAudio) {
      // No dubbed audio file on disk -> NEVER pass a second `-i` input!
      if (!probe.hasAudio) {
        cmd = '-y -i ${_quote(project.videoPath)} -map 0:v:0 -an '
            '$videoCodecArgs -movflags +faststart ${_quote(outPath)}';
      } else if (removeOriginalVoice && project.segments.isNotEmpty) {
        // Mute original audio 100% ONLY during spoken dialogue segments;
        // music, ambient SFX, and singing stay 100% untouched!
        final gatedFilter = buildDialogueGatedAudioFilter(project.segments);
        cmd = '-y -i ${_quote(project.videoPath)} '
            '-filter_complex "$gatedFilter" '
            '-map 0:v:0 -map "[orig]" $videoCodecArgs '
            '-c:a aac -b:a 192k -ar 48000 -ac 2 -movflags +faststart '
            '${_quote(outPath)}';
      } else {
        cmd = '-y -i ${_quote(project.videoPath)} -map 0:v:0 -map 0:a:0? '
            '$videoCodecArgs -c:a aac -b:a 192k -ar 48000 -ac 2 -movflags +faststart '
            '${_quote(outPath)}';
      }
    } else if (!probe.hasAudio) {
      cmd = '-y -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
          '-map 0:v:0 -map 1:a:0 $videoCodecArgs '
          '-c:a aac -b:a 192k -ar 48000 -ac 2 -shortest -movflags +faststart '
          '${_quote(outPath)}';
    } else if (removeOriginalVoice) {
      // Dialogue-gated 100% mute during spoken dialogue, 100% original audio
      // everywhere else (music, ambient SFX, singing)!
      final gatedFilter = buildDialogueGatedAudioFilter(project.segments);
      cmd = '-y -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
          '-filter_complex "$gatedFilter;'
          '[1:a]volume=1.18[dub];'
          '[orig][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0[aout]" '
          '-map 0:v:0 -map "[aout]" $videoCodecArgs '
          '-c:a aac -b:a 192k -ar 48000 -ac 2 -movflags +faststart '
          '${_quote(outPath)}';
    } else {
      // Keep original audio softly ducked under Khmer dubbing.
      final origVolume = keepBackgroundMusic ? 0.28 : 0.35;
      cmd = '-y -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack!)} '
          '-filter_complex "[0:a]volume=$origVolume[orig];'
          '[1:a]volume=1.18[dub];'
          '[orig][dub]amix=inputs=2:duration=first:dropout_transition=0:normalize=0[aout]" '
          '-map 0:v:0 -map "[aout]" $videoCodecArgs '
          '-c:a aac -b:a 192k -ar 48000 -ac 2 -movflags +faststart '
          '${_quote(outPath)}';
    }

    final session = await _executeAsyncWithLogs(
      cmd,
      expectedDurationMs: probe.durationMs,
      onFraction: (frac) {
        final mapped = 0.40 + (frac.clamp(0.0, 1.0) * 0.58);
        onProgress?.call(
          mapped,
          '$statusPrefix (${(frac * 100).round()}%)...',
        );
      },
    );

    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
      final errDetail = await _formatFailureLog(session);
      throw Exception(
        'Export វីដេអូបរាជ័យ (FFmpeg Exit ${rc?.getValue()}):\n$errDetail',
      );
    }

    onProgress?.call(1.0, 'នាំចេញវីដេអូរួចរាល់ 100%');
    return outPath;
  }

  /// Mixes TTS segments into one synchronized 48kHz stereo WAV track,
  /// applying pitch-preserving `atempo` when needed.
  Future<String> _buildAlignedVoiceTrack({
    required String projectId,
    required List<SrtSegment> segments,
    required int totalDurationMs,
    required bool alignSpeechSpeedPreservePitch,
  }) async {
    final tempDir = await getTemporaryDirectory();
    const int batchSize = 30;
    final List<String> chunkTracks = [];

    for (int offset = 0; offset < segments.length; offset += batchSize) {
      final batch = segments.sublist(
        offset,
        math.min(offset + batchSize, segments.length),
      );
      final chunkPath = p.join(
        tempDir.path,
        '${projectId}_dub_chunk_${offset}_.wav',
      );

      final inputs = StringBuffer();
      final filters = StringBuffer();
      final mixLabels = StringBuffer();

      final durSec = (math.max(1000, totalDurationMs) / 1000.0).toStringAsFixed(3);
      inputs.write('-f lavfi -t $durSec -i anullsrc=r=48000:cl=stereo ');
      mixLabels.write('[0:a]');

      for (int i = 0; i < batch.length; i++) {
        final seg = batch[i];
        final inputIdx = i + 1;
        inputs.write('-i ${_quote(seg.ttsAudioPath!)} ');

        double atempoFactor = 1.0;
        if (alignSpeechSpeedPreservePitch) {
          final actualMs =
              seg.ttsDurationMs ?? await probeAudioDurationMs(seg.ttsAudioPath!);
          if (actualMs != null && actualMs > seg.durationMs) {
            atempoFactor = (actualMs / seg.durationMs).clamp(1.0, 1.85);
          }
        }

        final filterParts = <String>[
          'aresample=48000',
          'aformat=channel_layouts=stereo',
        ];
        final atempoChain = buildAtempoFilterChain(atempoFactor);
        if (atempoChain.isNotEmpty) {
          filterParts.add(atempoChain);
        }
        final delayMs = seg.startMs.clamp(0, totalDurationMs);
        filterParts.add('adelay=$delayMs|$delayMs');

        filters.write('[$inputIdx:a]${filterParts.join(',')}[s$i];');
        mixLabels.write('[s$i]');
      }

      final totalInputs = batch.length + 1;
      filters.write(
        '$mixLabels amix=inputs=$totalInputs:duration=first:dropout_transition=0:normalize=0[out]',
      );

      final cmd =
          '-y $inputs -filter_complex "${filters.toString()}" -map "[out]" '
          '-c:a pcm_s16le -ar 48000 -ac 2 ${_quote(chunkPath)}';
      final session = await _executeAsyncWithLogs(cmd);
      final rc = await session.getReturnCode();
      if (!ReturnCode.isSuccess(rc) || !isValidAudioFile(chunkPath)) {
        throw Exception(
          'បង្កើតសំឡេង Dub Track បរាជ័យ (Exit ${rc?.getValue()}):\n'
          '${await _formatFailureLog(session)}',
        );
      }
      chunkTracks.add(chunkPath);
    }

    if (chunkTracks.length == 1) {
      return chunkTracks.first;
    }

    final finalTrack = p.join(tempDir.path, '${projectId}_dub_final.wav');
    final inputs = StringBuffer();
    final mixLabels = StringBuffer();
    for (int i = 0; i < chunkTracks.length; i++) {
      inputs.write('-i ${_quote(chunkTracks[i])} ');
      mixLabels.write('[$i:a]');
    }
    final cmd =
        '-y $inputs -filter_complex "$mixLabels amix=inputs=${chunkTracks.length}:duration=longest:normalize=0[out]" '
        '-map "[out]" -c:a pcm_s16le -ar 48000 -ac 2 ${_quote(finalTrack)}';
    final session = await _executeAsyncWithLogs(cmd);
    final rc = await session.getReturnCode();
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
  /// - If any video is H.265/HEVC → auto-converts to H.264 with `-preset ultrafast`
  ///   while keeping exact original resolution (no `-vf scale` resize).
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
          '-y -f concat -safe 0 -i ${_quote(listFile.path)} -c copy -movflags +faststart ${_quote(outPath)}';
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
      // If container parameters differed subtly for `-c copy`, seamlessly fall back to ultrafast H.264 without resizing!
      onProgress?.call(
        0.40,
        'ប្តូរទៅ H.264 ultrafast ដើម្បីបញ្ចូលដោយរក្សាទំហំដើម...',
      );
    }

    final inputs = StringBuffer();
    final filterParts = StringBuffer();
    final concatLabels = StringBuffer();

    final firstW = probes.first.width > 0 ? probes.first.width : 1920;
    final firstH = probes.first.height > 0 ? probes.first.height : 1080;
    // Ensure even dimensions for yuv420p H.264 compatibility.
    final targetFirstW = firstW.isEven ? firstW : firstW - 1;
    final targetFirstH = firstH.isEven ? firstH : firstH - 1;

    for (int i = 0; i < videoPaths.length; i++) {
      inputs.write('-i ${_quote(videoPaths[i])} ');
      final hasAudio = probes[i].hasAudio;

      final String vFilter;
      switch (strategy) {
        case MergeStrategy.instantCopy:
        case MergeStrategy.originalTranscodeNoScale:
          // Preserve exact original resolution — NO `-vf scale` resizing!
          vFilter = '[$i:v]setsar=1,format=yuv420p[v$i];';
          break;
        case MergeStrategy.originalTranscodeMatchFirst:
          // Match first video's original resolution without forcing 1080p.
          vFilter =
              '[$i:v]scale=$targetFirstW:$targetFirstH:force_original_aspect_ratio=decrease,'
              'pad=$targetFirstW:$targetFirstH:(ow-iw)/2:(oh-ih)/2,setsar=1,format=yuv420p[v$i];';
          break;
        case MergeStrategy.scale1080:
          vFilter =
              '[$i:v]scale=1920:1080:force_original_aspect_ratio=decrease,'
              'pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,format=yuv420p[v$i];';
          break;
        case MergeStrategy.scale720:
          vFilter =
              '[$i:v]scale=1280:720:force_original_aspect_ratio=decrease,'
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

    final statusLabel = resolutionMode == MergeResolutionMode.original
        ? 'កំពុងបញ្ចូលវីដេអូរក្សាទំហំដើម (H.264 ultrafast)'
        : 'កំពុងបញ្ចូលវីដេអូ (${resolutionMode.title})';
    onProgress?.call(0.42, '$statusLabel...');

    final cmd = '-y $inputs -filter_complex "${filterParts.toString()}" '
        '-map "[vout]" -map "[aout]" '
        '$_ultrafastH264Args '
        '-c:a aac -b:a 192k -movflags +faststart ${_quote(outPath)}';

    final session = await _executeAsyncWithLogs(
      cmd,
      expectedDurationMs: totalDurationMs,
      onFraction: (f) => onProgress?.call(
        0.42 + f * 0.56,
        '$statusLabel (${(f * 100).round()}%)...',
      ),
    );
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
      throw Exception(
        'បញ្ចូលវីដេអូបរាជ័យ (FFmpeg Exit ${rc?.getValue()}):\n'
        '${await _formatFailureLog(session)}',
      );
    }

    onProgress?.call(1.0, 'បញ្ចូលវីដេអូរួចរាល់ 100%');
    return outPath;
  }

  Future<FFmpegSession> _executeAsyncWithLogs(
    String command, {
    int expectedDurationMs = 0,
    void Function(double fraction)? onFraction,
  }) {
    final completer = Completer<FFmpegSession>();
    FFmpegKit.executeAsync(
      command,
      (session) {
        if (!completer.isCompleted) {
          completer.complete(session);
        }
      },
      null,
      (statistics) {
        if (expectedDurationMs > 0 && onFraction != null) {
          final timeMs = statistics.getTime();
          if (timeMs > 0) {
            onFraction((timeMs / expectedDurationMs).clamp(0.0, 0.99));
          }
        }
      },
    );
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
