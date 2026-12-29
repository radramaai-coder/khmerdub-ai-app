import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/srt_segment.dart';
import '../models/video_project.dart';
import 'srt_segmenter.dart';

class VideoProbeInfo {
  final String codec;
  final int width;
  final int height;
  final int durationMs;
  final bool hasAudio;

  const VideoProbeInfo({
    required this.codec,
    required this.width,
    required this.height,
    required this.durationMs,
    this.hasAudio = true,
  });

  bool get isHevc {
    final c = codec.toLowerCase();
    return c.contains('hevc') ||
        c.contains('h265') ||
        c.contains('265') ||
        c.contains('hev1') ||
        c.contains('hvc1');
  }
}

class FfmpegService {
  /// Inspects video codec, dimensions, and duration via [FFprobeKit].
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

      for (final stream in info.getStreams()) {
        final type = (stream.getType() ?? '').toLowerCase();
        if (type == 'video') {
          codec = stream.getCodec() ?? 'h264';
          width = stream.getWidth() ?? 1920;
          height = stream.getHeight() ?? 1080;
        } else if (type == 'audio') {
          hasAudio = true;
        }
      }

      final durationSec = double.tryParse(info.getDuration() ?? '0') ?? 0.0;
      return VideoProbeInfo(
        codec: codec,
        width: width,
        height: height,
        durationMs: (durationSec * 1000).round(),
        hasAudio: hasAudio,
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
    // Fallback to frame 0 for very short clips (< 1s).
    final fallbackCmd =
        '-y -i ${_quote(videoPath)} -vframes 1 -vf "scale=360:-2" -q:v 4 ${_quote(outPath)}';
    final fallbackSession = await FFmpegKit.execute(fallbackCmd);
    if (ReturnCode.isSuccess(await fallbackSession.getReturnCode()) &&
        await File(outPath).exists()) {
      return outPath;
    }
    return null;
  }

  /// Extracts 16kHz mono 16-bit PCM WAV for Sherpa-ONNX & Gender AI analysis.
  Future<String> extractAudioWav16k(String videoPath, String projectId) async {
    final tempDir = await getTemporaryDirectory();
    final outPath = p.join(tempDir.path, '${projectId}_16k.wav');
    final cmd =
        '-y -i ${_quote(videoPath)} -vn -ac 1 -ar 16000 -c:a pcm_s16le ${_quote(outPath)}';
    final session = await FFmpegKit.execute(cmd);
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
      final logs = await session.getAllLogsAsString();
      throw Exception('មិនអាចស្រង់សំឡេង WAV ពីវីដេអូបានទេ: ${_trimLog(logs)}');
    }
    return outPath;
  }

  /// Extracts lightweight mono MP3 for Gemini AI online transcription.
  Future<String> extractAudioMp3(String videoPath, String projectId) async {
    final tempDir = await getTemporaryDirectory();
    final outPath = p.join(tempDir.path, '${projectId}_asr.mp3');
    final cmd =
        '-y -i ${_quote(videoPath)} -vn -ac 1 -ar 16000 -b:a 48k ${_quote(outPath)}';
    final session = await FFmpegKit.execute(cmd);
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
      final logs = await session.getAllLogsAsString();
      throw Exception('មិនអាចស្រង់សំឡេង MP3 ពីវីដេអូបានទេ: ${_trimLog(logs)}');
    }
    return outPath;
  }

  /// Builds a pitch-preserving FFmpeg `atempo` filter chain for any speed >= 0.5.
  ///
  /// FFmpeg's `atempo` accepts `[0.5, 2.0]` per stage while preserving vocal pitch.
  /// For factors > 2.0 (e.g. 2.4x), stages are chained: `atempo=2.000,atempo=1.200`.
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

  /// Resolves the FFmpeg video codec & scale arguments for a target [ExportFormat].
  ///
  /// **Critical rule**: Whenever the source video codec is H.265 / HEVC,
  /// it MUST be transcoded to H.264 (`libx264`) automatically — even when
  /// [ExportFormat.original] is selected.
  static String buildVideoCodecArgs({
    required ExportFormat format,
    required bool isSourceHevc,
  }) {
    switch (format) {
      case ExportFormat.hd1080:
        return '-vf "scale=-2:1080:force_original_aspect_ratio=decrease,pad=ceil(iw/2)*2:ceil(ih/2)*2" '
            '-c:v libx264 -preset fast -crf 21 -pix_fmt yuv420p';
      case ExportFormat.hd720:
        return '-vf "scale=-2:720:force_original_aspect_ratio=decrease,pad=ceil(iw/2)*2:ceil(ih/2)*2" '
            '-c:v libx264 -preset fast -crf 23 -pix_fmt yuv420p';
      case ExportFormat.original:
        if (isSourceHevc) {
          // Force H.265 -> H.264 auto-conversion for universal Android playback.
          return '-c:v libx264 -preset fast -crf 20 -pix_fmt yuv420p';
        }
        return '-c:v copy';
      case ExportFormat.srtOnly:
        return '';
    }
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

  /// Exports the final dubbed video with Khmer audio overlay, pitch-preserving
  /// speed alignment, and automatic H.265 → H.264 transcoding.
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

    onProgress?.call(0.08, 'កំពុងត្រួតពិនិត្យ Codec វីដេអូ (FFprobe)...');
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
    final outPath = p.join(outDir.path, '${safeName}_khmer_${suffix}_$timestamp.mp4');

    final voicedSegments = project.segments
        .where(
          (s) =>
              s.ttsAudioPath != null &&
              s.ttsAudioPath!.isNotEmpty &&
              File(s.ttsAudioPath!).existsSync(),
        )
        .toList();

    final videoCodecArgs = buildVideoCodecArgs(
      format: format,
      isSourceHevc: isHevc,
    );

    if (voicedSegments.isEmpty) {
      // No TTS clips yet — still transcode H.265 -> H.264 or scale as requested.
      onProgress?.call(
        0.4,
        isHevc
            ? 'កំពុងបម្លែង H.265 → H.264...'
            : 'កំពុងនាំចេញវីដេអូ (${format.shortLabel})...',
      );
      final audioArgs = removeOriginalVoice && !keepBackgroundMusic
          ? '-an'
          : '-c:a aac -b:a 192k';
      final cmd =
          '-y -i ${_quote(project.videoPath)} $videoCodecArgs $audioArgs -movflags +faststart ${_quote(outPath)}';
      final session = await FFmpegKit.execute(cmd);
      if (!ReturnCode.isSuccess(await session.getReturnCode())) {
        throw Exception(
          'Export វីដេអូបរាជ័យ: ${_trimLog(await session.getAllLogsAsString())}',
        );
      }
      onProgress?.call(1.0, 'នាំចេញវីដេអូរួចរាល់ 100%');
      return outPath;
    }

    // Step 1: Mix all Khmer TTS segments into a single aligned stereo 48kHz WAV track
    // (batched in chunks of 32 inputs to avoid Android open-file limits).
    onProgress?.call(0.25, 'កំពុងតម្រឹមសំឡេងខ្មែរត្រូវមាត់ (រក្សា Pitch)...');
    final mixedVoiceTrack = await _buildAlignedVoiceTrack(
      projectId: project.id,
      segments: voicedSegments,
      totalDurationMs: math.max(
        probe.durationMs,
        voicedSegments.map((s) => s.endMs).reduce(math.max) + 1000,
      ),
      alignSpeechSpeedPreservePitch: alignSpeechSpeedPreservePitch,
    );

    // Step 2: Combine video + Khmer dubbed audio (+ optional background music / ducked original).
    onProgress?.call(
      0.60,
      isHevc
          ? 'កំពុងបម្លែង H.265 → H.264 និងបញ្ចូលសំឡេង...'
          : 'កំពុងបញ្ចូលសំឡេងខ្មែរ (${format.shortLabel})...',
    );

    String cmd;
    final includeOriginalAudio =
        probe.hasAudio && (!removeOriginalVoice || keepBackgroundMusic);

    if (includeOriginalAudio) {
      final origVolume = keepBackgroundMusic ? 0.16 : 0.30;
      cmd = '-y -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} '
          '-filter_complex "[0:a]volume=$origVolume[orig];'
          '[1:a]volume=1.15[dub];'
          '[orig][dub]amix=inputs=2:duration=first:dropout_transition=2:normalize=0[aout]" '
          '-map 0:v:0 -map "[aout]" $videoCodecArgs '
          '-c:a aac -b:a 192k -ar 48000 -ac 2 -movflags +faststart '
          '${_quote(outPath)}';
    } else {
      cmd = '-y -i ${_quote(project.videoPath)} -i ${_quote(mixedVoiceTrack)} '
          '-map 0:v:0 -map 1:a:0 $videoCodecArgs '
          '-c:a aac -b:a 192k -ar 48000 -ac 2 -shortest -movflags +faststart '
          '${_quote(outPath)}';
    }

    final session = await FFmpegKit.execute(cmd);
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc) || !await File(outPath).exists()) {
      final logs = await session.getAllLogsAsString();
      throw Exception('Export វីដេអូបរាជ័យ: ${_trimLog(logs)}');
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

      // Base silence canvas matching total video duration.
      final durSec = (totalDurationMs / 1000.0).toStringAsFixed(3);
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
            // Fit dubbed speech cleanly into the speaker's lip-sync slot while preserving pitch.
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
      final session = await FFmpegKit.execute(cmd);
      if (!ReturnCode.isSuccess(await session.getReturnCode())) {
        throw Exception(
          'បង្កើតសំឡេង Dub Track បរាជ័យ: ${_trimLog(await session.getAllLogsAsString())}',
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
    final session = await FFmpegKit.execute(cmd);
    if (!ReturnCode.isSuccess(await session.getReturnCode())) {
      throw Exception(
        'បញ្ចូល Dub Track បរាជ័យ: ${_trimLog(await session.getAllLogsAsString())}',
      );
    }
    return finalTrack;
  }

  /// Merges multiple 100%-completed dubbed videos into one seamless H.264 MP4 file.
  Future<String> mergeCompletedVideos({
    required List<String> videoPaths,
    void Function(double progress, String status)? onProgress,
  }) async {
    if (videoPaths.length < 2) {
      throw Exception('សូមជ្រើសរើសវីដេអូយ៉ាងតិច ២ ដើម្បីបញ្ចូលគ្នា');
    }

    onProgress?.call(0.15, 'កំពុងរៀបចំបញ្ចូលវីដេអូ ${videoPaths.length} ឯកសារ...');
    final outDir = await _getExportsDirectory();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final outPath = p.join(outDir.path, 'KhmerDub_Merged_$ts.mp4');

    final inputs = StringBuffer();
    final filterParts = StringBuffer();
    final concatLabels = StringBuffer();

    for (int i = 0; i < videoPaths.length; i++) {
      inputs.write('-i ${_quote(videoPaths[i])} ');
      // Normalize resolution/SAR/pixel format + audio rate for glitch-free concat.
      filterParts.write(
        '[$i:v]scale=1920:1080:force_original_aspect_ratio=decrease,'
        'pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,format=yuv420p[v$i];'
        '[$i:a]aresample=48000,aformat=channel_layouts=stereo[a$i];',
      );
      concatLabels.write('[v$i][a$i]');
    }

    filterParts.write(
      '$concatLabels concat=n=${videoPaths.length}:v=1:a=1[vout][aout]',
    );

    onProgress?.call(0.45, 'កំពុងបញ្ចូលវីដេអូជា H.264 Full HD...');
    final cmd = '-y $inputs -filter_complex "${filterParts.toString()}" '
        '-map "[vout]" -map "[aout]" '
        '-c:v libx264 -preset fast -crf 21 -pix_fmt yuv420p '
        '-c:a aac -b:a 192k -movflags +faststart ${_quote(outPath)}';

    final session = await FFmpegKit.execute(cmd);
    if (!ReturnCode.isSuccess(await session.getReturnCode()) ||
        !await File(outPath).exists()) {
      throw Exception(
        'បញ្ចូលវីដេអូបរាជ័យ: ${_trimLog(await session.getAllLogsAsString())}',
      );
    }

    onProgress?.call(1.0, 'បញ្ចូលវីដេអូរួចរាល់ 100%');
    return outPath;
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

  String _trimLog(String? logs) {
    if (logs == null || logs.isEmpty) return 'Unknown FFmpeg error';
    final lines = logs.trim().split('\n');
    return lines.length > 4 ? lines.sublist(lines.length - 4).join(' | ') : logs;
  }
}
