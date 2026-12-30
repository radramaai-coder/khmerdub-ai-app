import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa_onnx;

import '../models/srt_segment.dart';
import 'srt_segmenter.dart';

class SherpaModelInfo {
  final bool isInstalled;
  final int sizeBytes;
  final String modelDir;
  final String detectedType;
  final bool hasSileroVad;

  const SherpaModelInfo({
    required this.isInstalled,
    required this.sizeBytes,
    required this.modelDir,
    required this.detectedType,
    this.hasSileroVad = false,
  });

  bool get isHighPrecisionSenseVoice => detectedType == 'sense_voice';
}

/// High-Precision Offline Speech-to-Text engine powered by `sherpa_onnx` (`arm64-v8a` native).
///
/// Key accuracy & lip-sync features:
/// - **Tuned Silero VAD (`silero_vad.onnx`)**:
///   - `threshold = 0.30` (captures soft/emotional dialogue without dropping lines)
///   - `minSpeechDuration = 0.16s` (captures short 1–2 word utterances)
///   - `minSilenceDuration = 0.25s` (splits natural pauses into short separate SRT lines)
///   - `maxSpeechDuration = 3.2s` (prevents dragging subtitle blocks)
///   - `vadPadSeconds = 0.10s` (prevents clipping start/end syllables)
/// - **High-Precision ASR**: `SenseVoice-Small HD (INT8)` (zh/en/ja/ko/yue + `<|BGM|>`
///   filtering) with full compatibility for user-imported Whisper / Paraformer models.
/// - **Background Isolate Execution**: keeps all native C++ VAD & ASR completely off
///   the UI thread to prevent freezes and Android ANR crashes.
class SherpaOnnxService {
  // Tuned Silero VAD parameters for continuous 1–2 sentence lip-sync + strict 1–3s pause split:
  // - threshold = 0.28: captures soft/quiet dialogue without dropping lines
  // - minSpeechDuration = 0.15s: captures genuine isolated short replies
  // - minSilenceDuration = 0.65s: keeps continuous 1–2 sentences united, splits cleanly on 1s–3s pauses!
  // - maxSpeechDuration = 7.0s: allows full 40–65 character sentences to decode with full context!
  static const double sileroThreshold = 0.28;
  static const double sileroMinSpeechDuration = 0.15;
  static const double sileroMinSilenceDuration = 0.65;
  static const double sileroMaxSpeechDuration = 7.0;
  static const int sileroWindowSize = 512; // 32ms at 16kHz
  static const double vadPadSeconds = 0.10; // ±0.10s pre/post padding

  static const String sileroVadFileName = 'silero_vad.onnx';
  static const String sileroVadUrl =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx';

  /// High-precision SenseVoice-Small INT8 (~228 MB) + Silero VAD (~643 KB).
  static const Map<String, String> defaultSenseVoiceHdFiles = {
    'sense-voice-model.int8.onnx':
        'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx',
    'sense-voice-tokens.txt':
        'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/tokens.txt',
    sileroVadFileName: sileroVadUrl,
  };

  /// Builds the tuned native [sherpa_onnx.VadModelConfig] using Silero VAD.
  static sherpa_onnx.VadModelConfig buildTunedSileroVadConfig(
    String sileroVadPath, {
    int sampleRate = 16000,
  }) {
    return sherpa_onnx.VadModelConfig(
      sileroVad: sherpa_onnx.SileroVadModelConfig(
        model: sileroVadPath,
        threshold: sileroThreshold,
        minSpeechDuration: sileroMinSpeechDuration,
        minSilenceDuration: sileroMinSilenceDuration,
        maxSpeechDuration: sileroMaxSpeechDuration,
        windowSize: sileroWindowSize,
      ),
      sampleRate: sampleRate,
      numThreads: 2,
      provider: 'cpu',
      debug: false,
    );
  }

  /// Applies ±[vadPadSeconds] (0.10s) padding to a detected speech range
  /// while clamping strictly within `[0, totalSamples]` so exact timeline
  /// offsets are preserved without clipping the start/end of words.
  static (int startSample, int endSample) applySpeechPadding({
    required int rawStartSample,
    required int rawEndSample,
    required int totalSamples,
    required int sampleRate,
    double padSeconds = vadPadSeconds,
  }) {
    final padSamples = (sampleRate * padSeconds).round();
    final paddedStart = math.max(0, rawStartSample - padSamples);
    final paddedEnd = math.min(totalSamples, rawEndSample + padSamples);
    return (paddedStart, paddedEnd);
  }

  /// Anchors final SRT `(startMs, endMs)` tightly to lip movement:
  /// - Decodes padded `[padStartSample, padEndSample]` so consonants are never clipped,
  /// - Emits exact spoken bounds from Sherpa token [timestampsSec] when available,
  ///   or falls back cleanly to the unpadded VAD `[rawStartSample, rawEndSample]`.
  static (int startMs, int endMs) refineWindowTimestamps({
    required int rawStartSample,
    required int rawEndSample,
    required int padStartSample,
    required int padEndSample,
    required int sampleRate,
    List<double> timestampsSec = const [],
  }) {
    final int padStartMs = ((padStartSample / sampleRate) * 1000).round();
    final int padEndMs = ((padEndSample / sampleRate) * 1000).round();
    final int rawStartMs = ((rawStartSample / sampleRate) * 1000).round();
    final int rawEndMs = ((rawEndSample / sampleRate) * 1000).round();

    final validTs = timestampsSec.where((t) => t.isFinite && t >= 0.0).toList();
    if (validTs.isNotEmpty) {
      // Strict lip-onset alignment: start right at the first spoken token (0ms early pull!).
      final firstMs = padStartMs + (validTs.first * 1000).round();
      final lastMs = padStartMs + (validTs.last * 1000).round() + 150;
      final int anchoredStart = firstMs.clamp(padStartMs, math.max(padStartMs, padEndMs - 200)).toInt();
      final int anchoredEnd = math
          .max(anchoredStart + 250, lastMs)
          .clamp(anchoredStart + 200, padEndMs)
          .toInt();
      return (anchoredStart, anchoredEnd);
    }

    final int fallbackEnd = rawEndMs > rawStartMs
        ? rawEndMs
        : rawStartMs + SrtSegmenter.minPhraseMs;
    return (rawStartMs, fallbackEnd);
  }

  static final RegExp _sherpaMetaTagRegex = RegExp(r'<\|[^|>]+\|>');
  static final RegExp _whisperNoiseTagRegex = RegExp(
    r'\[(BLANK_AUDIO|NO_SPEECH|MUSIC|SILENCE|APPLAUSE|LAUGHTER)\]',
    caseSensitive: false,
  );

  /// Returns true when SenseVoice reports a pure non-speech audio event (`BGM`,
  /// `Applause`, `Laughter`, `Cry`, `NoSpeech`) without spoken dialogue.
  static bool isNonSpeechEvent(String eventTag) {
    final upper = eventTag.trim().toUpperCase();
    if (upper.isEmpty) return false;
    if (upper.contains('SPEECH')) return false;
    return upper.contains('BGM') ||
        upper.contains('NOSPEECH') ||
        upper.contains('APPLAUSE') ||
        upper.contains('LAUGHTER') ||
        upper.contains('CRY');
  }

  /// Cleans raw Sherpa-ONNX (SenseVoice / Whisper / Paraformer) output:
  /// - Drops chunks tagged as `<|BGM|>`, `<|NOSPEECH|>`, etc. when no `<|Speech|>` tag is present.
  /// - Strips SenseVoice language/emotion tags (`<|zh|>`, `<|NEUTRAL|>`, `<|Speech|>`).
  /// - Rejects music/singing cues and hallucination repetition loops.
  static String cleanSherpaTranscript(String rawText, {String eventTag = ''}) {
    if (isNonSpeechEvent(eventTag)) return '';
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) return '';

    final upper = trimmed.toUpperCase();
    final hasNonSpeechEventTag = upper.contains('<|BGM|>') ||
        upper.contains('<|NOSPEECH|>') ||
        upper.contains('<|APPLAUSE|>') ||
        upper.contains('<|LAUGHTER|>') ||
        upper.contains('<|CRY|>');
    if (hasNonSpeechEventTag && !upper.contains('<|SPEECH|>')) {
      return '';
    }

    final cleaned = trimmed
        .replaceAll(_sherpaMetaTagRegex, ' ')
        .replaceAll(_whisperNoiseTagRegex, ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    if (cleaned.isEmpty ||
        SrtSegmenter.isNonSpeechCue(cleaned) ||
        SrtSegmenter.isHallucinationRepetition(cleaned)) {
      return '';
    }
    return cleaned;
  }

  /// Fallback sensitive DSP speech-band VAD tuned to match the Silero VAD
  /// short-phrase parameters (`minSpeech = 0.16s`, `minSilence = 0.25s`,
  /// `maxSpeech = 3.2s`, `pad = 0.10s`) when running offline without `silero_vad.onnx`.
  static List<(int startSample, int endSample)> segmentSpeechWindows(
    Float32List samples, {
    required int sampleRate,
  }) {
    if (samples.isEmpty || sampleRate <= 0) return const [];

    final int frameLen = math.max(1, (sampleRate * 0.025).round()); // 25ms frame
    final int numFrames = (samples.length / frameLen).ceil();
    final frameScores = Float32List(numFrames);

    for (int f = 0; f < numFrames; f++) {
      final start = f * frameLen;
      final end = math.min(start + frameLen, samples.length);
      final count = math.max(1, end - start);

      double sumSq = 0.0;
      double sumPreEmphSq = 0.0;
      int zeroCrossings = 0;
      double prev = samples[start];

      for (int i = start; i < end; i++) {
        final cur = samples[i];
        sumSq += cur * cur;
        final diff = cur - 0.92 * prev;
        sumPreEmphSq += diff * diff;
        if ((cur >= 0 && prev < 0) || (cur < 0 && prev >= 0)) {
          zeroCrossings++;
        }
        prev = cur;
      }

      final rms = math.sqrt(sumSq / count);
      final preEmphRms = math.sqrt(sumPreEmphSq / count);
      final zcr = zeroCrossings / count;
      final speechWeight = (zcr >= 0.012 && zcr <= 0.45) ? 1.0 : 0.45;
      frameScores[f] = ((0.55 * rms) + (0.45 * preEmphRms)) * speechWeight;
    }

    // Sensitive noise-floor threshold so soft/emotional dialogue is captured!
    final sortedScores = List<double>.from(frameScores)..sort();
    final noiseFloor = sortedScores[(sortedScores.length * 0.20).floor()];
    final enterThresh = math.max(0.008, noiseFloor * 1.85).clamp(0.008, 0.06);
    final stayThresh = enterThresh * 0.58;

    final int minSpeechFrames =
        math.max(1, (sileroMinSpeechDuration / 0.025).round()); // 0.16s
    final int silenceEndFrames =
        math.max(1, (sileroMinSilenceDuration / 0.025).round()); // 0.25s
    final int maxSpeechFrames =
        math.max(1, (sileroMaxSpeechDuration / 0.025).round()); // 3.2s
    final int valleySearchStartFrames = math.max(1, (2.0 / 0.025).round());

    final List<(int, int)> rawFrameWindows = [];
    int? activeStartFrame;
    int silenceRun = 0;

    for (int f = 0; f < numFrames; f++) {
      final score = frameScores[f];
      if (activeStartFrame == null) {
        if (score >= enterThresh) {
          activeStartFrame = f;
          silenceRun = 0;
        }
      } else {
        if (score >= stayThresh) {
          silenceRun = 0;
        } else {
          silenceRun++;
        }

        final spanFrames = f - activeStartFrame + 1;
        if (silenceRun >= silenceEndFrames) {
          final endFrame = math.max(activeStartFrame + 1, f - silenceRun + 1);
          if (endFrame - activeStartFrame >= minSpeechFrames) {
            rawFrameWindows.add((activeStartFrame, endFrame));
          }
          activeStartFrame = null;
          silenceRun = 0;
        } else if (spanFrames >= maxSpeechFrames) {
          int bestSplit = f;
          double minEnergy = double.infinity;
          final searchStart = activeStartFrame + valleySearchStartFrames;
          for (int k = searchStart; k <= f; k++) {
            if (frameScores[k] < minEnergy) {
              minEnergy = frameScores[k];
              bestSplit = k;
            }
          }
          if (bestSplit - activeStartFrame >= minSpeechFrames) {
            rawFrameWindows.add((activeStartFrame, bestSplit));
          }
          activeStartFrame = bestSplit < f ? bestSplit + 1 : null;
          silenceRun = 0;
        }
      }
    }

    if (activeStartFrame != null &&
        numFrames - activeStartFrame >= minSpeechFrames) {
      rawFrameWindows.add((activeStartFrame, numFrames));
    }

    final List<(int, int)> sampleWindows = [];
    for (final (sf, ef) in rawFrameWindows) {
      final padded = applySpeechPadding(
        rawStartSample: sf * frameLen,
        rawEndSample: math.min(samples.length, ef * frameLen),
        totalSamples: samples.length,
        sampleRate: sampleRate,
      );
      if (padded.$2 - padded.$1 >= (sampleRate * 0.15).round()) {
        sampleWindows.add(padded);
      }
    }

    if (sampleWindows.isEmpty && samples.isNotEmpty) {
      final step = (sampleRate * 3.0).round();
      for (int s = 0; s < samples.length; s += step) {
        final padded = applySpeechPadding(
          rawStartSample: s,
          rawEndSample: math.min(s + step, samples.length),
          totalSamples: samples.length,
          sampleRate: sampleRate,
        );
        sampleWindows.add(padded);
      }
    }

    return sampleWindows;
  }

  /// Gently peak-normalizes a speech chunk so soft/quiet character lines decode clearly.
  static Float32List _normalizeChunk(Float32List samples, int start, int end) {
    final len = end - start;
    double peak = 0.0;
    for (int i = start; i < end; i++) {
      final a = samples[i].abs();
      if (a > peak) peak = a;
    }
    if (peak < 0.002) {
      return Float32List.sublistView(samples, start, end);
    }
    final gain = (0.85 / peak).clamp(0.5, 4.0);
    if ((gain - 1.0).abs() < 0.08) {
      return Float32List.sublistView(samples, start, end);
    }
    final out = Float32List(len);
    for (int i = 0; i < len; i++) {
      out[i] = (samples[start + i] * gain).clamp(-0.99, 0.99);
    }
    return out;
  }

  Future<Directory> getModelDirectory() async {
    final docDir = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docDir.path, 'models', 'sherpa_onnx'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Inspects installed Sherpa-ONNX model files on disk, verifying non-empty sizes.
  Future<SherpaModelInfo> inspectModel() async {
    final dir = await getModelDirectory();
    final files = await _listFiles(dir);
    int totalBytes = 0;
    for (final f in files) {
      totalBytes += await f.length();
    }

    final resolved = await _resolveAndValidateModelFiles(files);
    return SherpaModelInfo(
      isInstalled: resolved != null,
      sizeBytes: totalBytes,
      modelDir: dir.path,
      detectedType: resolved?.type ?? 'Not Installed',
      hasSileroVad: resolved?.sileroVadPath != null,
    );
  }

  /// Ensures `silero_vad.onnx` (~643 KB) is present locally so even existing
  /// Whisper/SenseVoice installations get tuned neural Silero VAD automatically.
  Future<String?> _ensureSileroVadAvailable(Directory dir) async {
    final target = File(p.join(dir.path, sileroVadFileName));
    if (await target.exists() && await target.length() > 100000) {
      return target.path;
    }
    final tempTarget = File('${target.path}.part');
    final client = http.Client();
    try {
      final res = await client
          .get(Uri.parse(sileroVadUrl))
          .timeout(const Duration(seconds: 20));
      if (res.statusCode >= 200 &&
          res.statusCode < 300 &&
          res.bodyBytes.length > 100000) {
        await tempTarget.writeAsBytes(res.bodyBytes, flush: true);
        if (await target.exists()) await target.delete();
        await tempTarget.rename(target.path);
        return target.path;
      }
    } catch (_) {
      // Offline without silero_vad.onnx -> fallback DSP VAD takes over seamlessly.
    } finally {
      if (await tempTarget.exists()) {
        try {
          await tempTarget.delete();
        } catch (_) {}
      }
      client.close();
    }
    return null;
  }

  /// Validates that [wavPath] exists and is a valid 16kHz mono 16-bit PCM WAV file.
  static Future<void> validateWav16kMono(String wavPath) async {
    final file = File(wavPath);
    if (!await file.exists()) {
      throw Exception('រកមិនឃើញឯកសារសំឡេង WAV នៅទីតាំង៖ $wavPath');
    }
    final length = await file.length();
    if (length <= 44) {
      throw Exception('ឯកសារសំឡេង WAV ទទេ ឬខូច ($length bytes)');
    }

    final raf = await file.open();
    try {
      final header = await raf.read(44);
      if (header.length < 44) {
        throw Exception('WAV header មិនគ្រប់ 44 bytes');
      }
      final riff = String.fromCharCodes(header.sublist(0, 4));
      final wave = String.fromCharCodes(header.sublist(8, 12));
      if (riff != 'RIFF' || wave != 'WAVE') {
        throw Exception('ឯកសារសំឡេងមិនមែនជាទម្រង់ PCM WAV ទេ');
      }
      final bd = ByteData.sublistView(Uint8List.fromList(header));
      final audioFormat = bd.getUint16(20, Endian.little);
      final channels = bd.getUint16(22, Endian.little);
      final sampleRate = bd.getUint32(24, Endian.little);
      final bitsPerSample = bd.getUint16(34, Endian.little);

      if (audioFormat != 1 ||
          channels != 1 ||
          sampleRate != 16000 ||
          bitsPerSample != 16) {
        throw Exception(
          'Sherpa-ONNX ត្រូវការ WAV 16kHz mono 16-bit PCM '
          '(ទទួលបាន: ${sampleRate}Hz, ${channels}ch, ${bitsPerSample}bit)',
        );
      }
    } finally {
      await raf.close();
    }
  }

  /// Downloads SenseVoice-Small HD INT8 (~228 MB) + Silero VAD (~643 KB)
  /// directly into `<appDocDir>/models/sherpa_onnx/`.
  Future<void> downloadDefaultHighPrecisionModel({
    void Function(double progress, String label)? onProgress,
  }) async {
    disposeWarmWorker();
    final dir = await getModelDirectory();
    final entries = defaultSenseVoiceHdFiles.entries.toList();
    final client = http.Client();

    try {
      for (int i = 0; i < entries.length; i++) {
        final fileName = entries[i].key;
        final url = entries[i].value;
        final target = File(p.join(dir.path, fileName));
        final tempTarget = File('${target.path}.part');

        onProgress?.call(
          i / entries.length,
          'កំពុងទាញយក $fileName (${i + 1}/${entries.length})...',
        );

        final req = http.Request('GET', Uri.parse(url));
        final res = await client.send(req);
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw Exception('ទាញយក $fileName បរាជ័យ (HTTP ${res.statusCode})');
        }

        final total = res.contentLength ?? 0;
        int received = 0;
        final sink = tempTarget.openWrite();
        try {
          await for (final chunk in res.stream) {
            sink.add(chunk);
            received += chunk.length;
            if (total > 0) {
              final filePct = received / total;
              final overall = (i + filePct) / entries.length;
              onProgress?.call(
                overall.clamp(0.0, 0.99),
                'កំពុងទាញយក $fileName ${(filePct * 100).round()}%',
              );
            }
          }
          await sink.flush();
        } finally {
          await sink.close();
        }

        if (received == 0 || (total > 0 && received < total)) {
          if (await tempTarget.exists()) await tempTarget.delete();
          throw Exception('ការទាញយក $fileName មិនពេញលេញ ($received/$total bytes)');
        }
        if (await target.exists()) await target.delete();
        await tempTarget.rename(target.path);
      }

      // Clean up legacy low-accuracy Whisper Tiny files after SenseVoice HD succeeds.
      for (final legacyName in const [
        'tiny-encoder.int8.onnx',
        'tiny-decoder.int8.onnx',
        'tiny-tokens.txt',
      ]) {
        final legacyFile = File(p.join(dir.path, legacyName));
        if (await legacyFile.exists()) {
          await legacyFile.delete();
        }
      }

      onProgress?.call(1.0, 'ទាញយក SenseVoice HD + Silero VAD រួចរាល់ 100%');
    } finally {
      client.close();
    }
  }

  /// Backward-compatible alias that downloads the upgraded SenseVoice HD + Silero VAD model.
  Future<void> downloadDefaultWhisperModel({
    void Function(double progress, String label)? onProgress,
  }) =>
      downloadDefaultHighPrecisionModel(onProgress: onProgress);

  // Warm reusable background isolate so Batch Mode & back-to-back runs skip
  // reloading the 228 MB SenseVoice ONNX model (~2–5s saved per video!).
  Isolate? _warmIsolate;
  SendPort? _warmCommandPort;
  String? _warmModelSignature;
  Timer? _warmIdleTimer;
  ReceivePort? _warmErrorPort;
  ReceivePort? _warmExitPort;
  Completer<void>? _activeJobLock;

  static const Duration _warmIdleTimeout = Duration(seconds: 90);

  /// Cleanly frees the warm native ONNX worker Isolate and releases RAM.
  void disposeWarmWorker() {
    _warmIdleTimer?.cancel();
    _warmIdleTimer = null;
    try {
      _warmCommandPort?.send(const {'cmd': 'shutdown'});
    } catch (_) {}
    _warmCommandPort = null;
    _warmModelSignature = null;
    _warmErrorPort?.close();
    _warmErrorPort = null;
    _warmExitPort?.close();
    _warmExitPort = null;
    final iso = _warmIsolate;
    _warmIsolate = null;
    if (iso != null) {
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        try {
          iso.kill(priority: Isolate.immediate);
        } catch (_) {}
      });
    }
  }

  void _resetWarmIdleTimer() {
    _warmIdleTimer?.cancel();
    _warmIdleTimer = Timer(_warmIdleTimeout, disposeWarmWorker);
  }

  /// Copies user-picked `.onnx` / `tokens.txt` files into the Sherpa model directory.
  Future<void> importModelFiles(List<String> sourcePaths) async {
    disposeWarmWorker();
    final dir = await getModelDirectory();
    for (final src in sourcePaths) {
      final f = File(src);
      if (await f.exists() && await f.length() > 0) {
        final dest = p.join(dir.path, p.basename(src));
        await f.copy(dest);
      }
    }
  }

  /// Deletes all locally stored Sherpa-ONNX model weights.
  Future<void> deleteModel() async {
    disposeWarmWorker();
    final dir = await getModelDirectory();
    if (await dir.exists()) {
      await for (final entity in dir.list()) {
        await entity.delete(recursive: true);
      }
    }
  }

  /// Ensures a warm background Isolate with the matching ONNX model is ready.
  Future<SendPort> _ensureWarmWorker({
    required _ResolvedSherpaFiles resolved,
    required String sileroVadPath,
    void Function(double progress, String status)? onProgress,
  }) async {
    final signature =
        '${resolved.type}|${resolved.tokens}|${resolved.encoder ?? ''}|${resolved.decoder ?? ''}|${resolved.singleModel ?? ''}|$sileroVadPath';

    if (_warmIsolate != null &&
        _warmCommandPort != null &&
        _warmModelSignature == signature) {
      _warmIdleTimer?.cancel();
      onProgress?.call(
        0.16,
        'ប្រើម៉ូដែល Sherpa-ONNX ក្នុង RAM ភ្លាមៗ (Warm Cache)...',
      );
      return _warmCommandPort!;
    }

    disposeWarmWorker();
    onProgress?.call(
      0.08,
      'កំពុងផ្ទុក Sherpa-ONNX (${resolved.type}) + Silero VAD ក្នុង Background Isolate...',
    );

    final initPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final readyCompleter = Completer<SendPort>();

    StreamSubscription<dynamic>? initSub;
    StreamSubscription<dynamic>? errSub;
    StreamSubscription<dynamic>? exitSub;

    initSub = initPort.listen((dynamic message) {
      if (message is Map<String, dynamic>) {
        final kind = message['type'] as String?;
        if (kind == 'progress') {
          final pct = (message['progress'] as num?)?.toDouble() ?? 0.12;
          final label = message['status'] as String? ?? '';
          onProgress?.call(pct, label);
        } else if (kind == 'ready') {
          final cmdPort = message['commandPort'] as SendPort?;
          if (cmdPort != null && !readyCompleter.isCompleted) {
            readyCompleter.complete(cmdPort);
          }
        } else if (kind == 'init_error') {
          final errMsg =
              message['message'] as String? ?? 'Sherpa-ONNX init error';
          if (!readyCompleter.isCompleted) {
            readyCompleter.completeError(Exception(errMsg));
          }
        }
      }
    });

    errSub = errorPort.listen((dynamic err) {
      disposeWarmWorker();
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(
          Exception('Sherpa-ONNX Background Isolate មានបញ្ហា៖ $err'),
        );
      }
    });

    exitSub = exitPort.listen((_) {
      _warmCommandPort = null;
      _warmIsolate = null;
      _warmModelSignature = null;
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(
          Exception(
            'Sherpa-ONNX ត្រូវបានបិទភ្លាមៗ (អាចខ្វះ RAM ឬឯកសារ Model ខូច)។ '
            'សូមទាញយក Model ម្តងទៀត ឬប្រើ Gemini AI (Online)។',
          ),
        );
      }
    });

    try {
      final iso = await Isolate.spawn(
        _sherpaWarmIsolateEntry,
        <String, dynamic>{
          'initPort': initPort.sendPort,
          'type': resolved.type,
          'tokens': resolved.tokens,
          'encoder': resolved.encoder ?? '',
          'decoder': resolved.decoder ?? '',
          'singleModel': resolved.singleModel ?? '',
        },
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
      );

      final cmdPort = await readyCompleter.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () => throw Exception('ផ្ទុកម៉ូដែល Sherpa-ONNX លើសពេលកំណត់'),
      );

      _warmIsolate = iso;
      _warmCommandPort = cmdPort;
      _warmModelSignature = signature;
      _warmErrorPort = errorPort;
      _warmExitPort = exitPort;
      return cmdPort;
    } catch (_) {
      await errSub.cancel();
      await exitSub.cancel();
      errorPort.close();
      exitPort.close();
      rethrow;
    } finally {
      await initSub.cancel();
      initPort.close();
    }
  }

  /// Runs offline transcription on a 16kHz mono 16-bit PCM WAV file inside a
  /// warm background [Isolate] with tuned Silero VAD + token-level lip-sync.
  Future<List<SrtSegment>> transcribeWav16k({
    required String wavPath,
    void Function(double progress, String status)? onProgress,
  }) async {
    // Serialize concurrent calls safely against the warm isolate.
    while (_activeJobLock != null) {
      await _activeJobLock!.future;
    }
    final lock = Completer<void>();
    _activeJobLock = lock;

    try {
      // 1. Validate audio format strictly before touching native code.
      await validateWav16kMono(wavPath);

      // 2. Validate model files exist and are non-empty on disk.
      final dir = await getModelDirectory();
      final files = await _listFiles(dir);
      final resolved = await _resolveAndValidateModelFiles(files);

      if (resolved == null) {
        throw Exception(
          'មិនទាន់បានដំឡើង ឬឯកសារម៉ូដែល Sherpa-ONNX មិនពេញលេញទេ។ '
          'សូមចូល «ការកំណត់ → គ្រប់គ្រង Local AI Models» ដើម្បីទាញយក SenseVoice HD ឬប្តូរទៅ Gemini AI (Online)។',
        );
      }

      // Auto-fetch lightweight Silero VAD (643 KB) if missing so Whisper/SenseVoice
      // gets tuned neural speech detection automatically.
      final sileroVadPath =
          resolved.sileroVadPath ?? await _ensureSileroVadAvailable(dir);

      final cmdPort = await _ensureWarmWorker(
        resolved: resolved,
        sileroVadPath: sileroVadPath ?? '',
        onProgress: onProgress,
      );

      final replyPort = ReceivePort();
      final completer = Completer<List<SrtSegment>>();
      StreamSubscription<dynamic>? replySub;

      try {
        replySub = replyPort.listen((dynamic message) {
          if (message is Map<String, dynamic>) {
            final kind = message['type'] as String?;
            if (kind == 'progress') {
              final pct = (message['progress'] as num?)?.toDouble() ?? 0.25;
              final label = message['status'] as String? ?? '';
              onProgress?.call(pct, label);
            } else if (kind == 'done') {
              final rawList = message['segments'] as List<dynamic>? ?? const [];
              final parsed = rawList
                  .whereType<Map>()
                  .map((m) => SrtSegment.fromJson(Map<String, dynamic>.from(m)))
                  .toList();
              if (!completer.isCompleted) {
                completer.complete(SrtSegmenter.enforceShortPhrases(parsed));
              }
            } else if (kind == 'error') {
              final errMsg =
                  message['message'] as String? ?? 'Sherpa-ONNX Isolate error';
              if (!completer.isCompleted) {
                completer.completeError(Exception(errMsg));
              }
            }
          }
        });

        cmdPort.send(<String, dynamic>{
          'cmd': 'transcribe',
          'wavPath': wavPath,
          'sileroVadPath': sileroVadPath ?? '',
          'replyPort': replyPort.sendPort,
        });

        final result = await completer.future.timeout(
          const Duration(minutes: 10),
          onTimeout: () {
            disposeWarmWorker();
            throw Exception('Sherpa-ONNX ដំណើរការលើសពេលកំណត់ (Timeout)');
          },
        );
        _resetWarmIdleTimer();
        onProgress?.call(1.0, 'ស្រង់អត្ថបទ Offline រួចរាល់');
        return result;
      } catch (e) {
        // If the worker crashed or errored fatally, reset it cleanly for next run.
        if (_warmCommandPort == null) {
          disposeWarmWorker();
        } else {
          _resetWarmIdleTimer();
        }
        rethrow;
      } finally {
        await replySub?.cancel();
        replyPort.close();
      }
    } finally {
      _activeJobLock = null;
      if (!lock.isCompleted) lock.complete();
    }
  }

  Future<List<File>> _listFiles(Directory dir) async {
    if (!await dir.exists()) return const [];
    final List<File> out = [];
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) out.add(entity);
    }
    return out;
  }

  Future<_ResolvedSherpaFiles?> _resolveAndValidateModelFiles(
    List<File> files,
  ) async {
    String? senseVoiceTokens;
    String? senseVoiceModel;
    String? genericTokens;
    String? encoder;
    String? decoder;
    String? singleModel;
    String? sileroVadPath;

    for (final f in files) {
      if (!await f.exists()) continue;
      final size = await f.length();
      if (size <= 0) continue;

      final name = p.basename(f.path).toLowerCase();
      if (name.endsWith('.part')) continue;

      // Capture Silero VAD separately so it is NEVER mistaken for an ASR model!
      if (name.contains('vad') && name.endsWith('.onnx') && size > 100000) {
        sileroVadPath = f.path;
        continue;
      }

      if (name.contains('sense') &&
          name.contains('tokens') &&
          name.endsWith('.txt')) {
        senseVoiceTokens = f.path;
      } else if (name.contains('sense') &&
          name.endsWith('.onnx') &&
          size > 1024) {
        senseVoiceModel = f.path;
      } else if (name.contains('tokens') && name.endsWith('.txt')) {
        genericTokens = f.path;
      } else if (name.contains('encoder') &&
          name.endsWith('.onnx') &&
          size > 1024) {
        encoder = f.path;
      } else if (name.contains('decoder') &&
          name.endsWith('.onnx') &&
          size > 1024) {
        decoder = f.path;
      } else if (name.endsWith('.onnx') && size > 1024) {
        singleModel ??= f.path;
      }
    }

    // 1. Prioritize High-Precision SenseVoice HD whenever installed!
    final resolvedSvTokens = senseVoiceTokens ?? genericTokens;
    if (senseVoiceModel != null && resolvedSvTokens != null) {
      return _ResolvedSherpaFiles(
        type: 'sense_voice',
        tokens: resolvedSvTokens,
        singleModel: senseVoiceModel,
        sileroVadPath: sileroVadPath,
      );
    }

    // 2. Whisper encoder/decoder pair
    if (genericTokens != null && encoder != null && decoder != null) {
      return _ResolvedSherpaFiles(
        type: 'whisper',
        tokens: genericTokens,
        encoder: encoder,
        decoder: decoder,
        sileroVadPath: sileroVadPath,
      );
    }

    // 3. Single custom .onnx (SenseVoice or Paraformer)
    if (genericTokens != null && singleModel != null) {
      final base = p.basename(singleModel).toLowerCase();
      final isSenseVoice = base.contains('sense') || base == 'model.int8.onnx';
      return _ResolvedSherpaFiles(
        type: isSenseVoice ? 'sense_voice' : 'paraformer',
        tokens: genericTokens,
        singleModel: singleModel,
        sileroVadPath: sileroVadPath,
      );
    }
    return null;
  }
}

/// Top-level warm background Isolate entry point for Sherpa-ONNX Silero VAD + ASR.
/// Loads the native ONNX recognizer ONCE and serves back-to-back transcription
/// jobs instantaneously until shut down cleanly after idle timeout.
void _sherpaWarmIsolateEntry(Map<String, dynamic> args) {
  final initPort = args['initPort'] as SendPort;
  final modelType = args['type'] as String;
  final tokensPath = args['tokens'] as String;
  final encoderPath = args['encoder'] as String;
  final decoderPath = args['decoder'] as String;
  final singleModelPath = args['singleModel'] as String;

  sherpa_onnx.OfflineRecognizer? recognizer;
  final commandPort = ReceivePort();

  try {
    if (!File(tokensPath).existsSync()) {
      throw Exception('រកមិនឃើញឯកសារ tokens.txt លើឧបករណ៍');
    }
    if (modelType == 'whisper') {
      if (!File(encoderPath).existsSync() || !File(decoderPath).existsSync()) {
        throw Exception('រកមិនឃើញឯកសារ Whisper encoder/decoder .onnx');
      }
    } else if (!File(singleModelPath).existsSync()) {
      throw Exception('រកមិនឃើញឯកសារ .onnx model');
    }

    initPort.send({
      'type': 'progress',
      'progress': 0.12,
      'status': 'កំពុងចាប់ផ្តើម Native Sherpa-ONNX ($modelType)...',
    });

    sherpa_onnx.initBindings();

    // Tuned for arm64-v8a mobile SoCs: use up to 6 performance threads cleanly.
    final threads = math.min(6, math.max(2, Platform.numberOfProcessors - 2));
    final sherpa_onnx.OfflineRecognizerConfig config;
    if (modelType == 'whisper') {
      config = sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          whisper: sherpa_onnx.OfflineWhisperModelConfig(
            encoder: encoderPath,
            decoder: decoderPath,
            task: 'transcribe',
          ),
          tokens: tokensPath,
          modelType: 'whisper',
          numThreads: threads,
        ),
      );
    } else if (modelType == 'sense_voice') {
      config = sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          senseVoice: sherpa_onnx.OfflineSenseVoiceModelConfig(
            model: singleModelPath,
            language: 'auto',
            useInverseTextNormalization: true,
          ),
          tokens: tokensPath,
          numThreads: threads,
        ),
      );
    } else {
      config = sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          paraformer: sherpa_onnx.OfflineParaformerModelConfig(
            model: singleModelPath,
          ),
          tokens: tokensPath,
          numThreads: threads,
        ),
      );
    }

    initPort.send({
      'type': 'progress',
      'progress': 0.18,
      'status': 'កំពុងផ្ទុកម៉ូដែល $modelType ($threads threads) ចូល RAM...',
    });
    recognizer = sherpa_onnx.OfflineRecognizer(config);

    initPort.send({
      'type': 'ready',
      'commandPort': commandPort.sendPort,
    });
  } catch (e) {
    initPort.send({
      'type': 'init_error',
      'message':
          'Sherpa-ONNX ផ្ទុកម៉ូដែលបរាជ័យ៖ ${e.toString().replaceFirst("Exception: ", "")}',
    });
    commandPort.close();
    try {
      recognizer?.free();
    } catch (_) {}
    return;
  }

  commandPort.listen((dynamic rawCmd) {
    if (rawCmd is! Map) return;
    final cmd = rawCmd['cmd'] as String?;
    if (cmd == 'shutdown') {
      try {
        recognizer?.free();
      } catch (_) {}
      commandPort.close();
      return;
    }
    if (cmd != 'transcribe') return;

    final wavPath = rawCmd['wavPath'] as String? ?? '';
    final sileroVadPath = rawCmd['sileroVadPath'] as String? ?? '';
    final replyPort = rawCmd['replyPort'] as SendPort;

    sherpa_onnx.VoiceActivityDetector? vad;
    try {
      if (!File(wavPath).existsSync()) {
        throw Exception('រកមិនឃើញឯកសារ WAV លើឧបករណ៍');
      }

      replyPort.send({
        'type': 'progress',
        'progress': 0.22,
        'status': 'កំពុងអានសំឡេង Pre-Normalized WAV 16kHz...',
      });
      final wave = sherpa_onnx.readWave(wavPath);
      if (wave.samples.isEmpty) {
        replyPort.send({'type': 'done', 'segments': const <Map<String, dynamic>>[]});
        return;
      }

      // Keep BOTH exact raw VAD bounds (for tight lip-sync) AND padded ±0.10s
      // bounds (fed to ASR so first/last consonants are never clipped!).
      final List<_VadWindowBounds> windows = [];
      if (sileroVadPath.isNotEmpty && File(sileroVadPath).existsSync()) {
        replyPort.send({
          'type': 'progress',
          'progress': 0.26,
          'status': 'កំពុងចាប់សំឡេងនិយាយដោយ Silero VAD (0.28 / 0.45s / 7.0s)...',
        });
        try {
          vad = sherpa_onnx.VoiceActivityDetector(
            config: SherpaOnnxService.buildTunedSileroVadConfig(
              sileroVadPath,
              sampleRate: wave.sampleRate,
            ),
            bufferSizeInSeconds: 60.0,
          );
          const int winSize = SherpaOnnxService.sileroWindowSize;
          final totalLen = wave.samples.length;

          void drainVad() {
            while (!vad!.isEmpty()) {
              final seg = vad.front();
              vad.pop();
              if (seg.samples.isNotEmpty) {
                final rawStart = seg.start;
                final rawEnd = math.min(totalLen, seg.start + seg.samples.length);
                final padded = SherpaOnnxService.applySpeechPadding(
                  rawStartSample: rawStart,
                  rawEndSample: rawEnd,
                  totalSamples: totalLen,
                  sampleRate: wave.sampleRate,
                );
                windows.add(
                  _VadWindowBounds(
                    rawStart: rawStart,
                    rawEnd: rawEnd,
                    padStart: padded.$1,
                    padEnd: padded.$2,
                  ),
                );
              }
            }
          }

          for (int offset = 0; offset < totalLen; offset += winSize) {
            final end = math.min(offset + winSize, totalLen);
            final Float32List frame;
            if (end - offset == winSize) {
              frame = Float32List.sublistView(wave.samples, offset, end);
            } else {
              frame = Float32List(winSize);
              frame.setRange(0, end - offset, wave.samples, offset);
            }
            vad.acceptWaveform(frame);
            drainVad();
          }
          vad.flush();
          drainVad();
        } catch (_) {
          windows.clear();
        }
      }

      if (windows.isEmpty) {
        replyPort.send({
          'type': 'progress',
          'progress': 0.26,
          'status': 'កំពុងវិភាគសំឡេងនិយាយ (Tuned Speech VAD)...',
        });
        final fallback = SherpaOnnxService.segmentSpeechWindows(
          wave.samples,
          sampleRate: wave.sampleRate,
        );
        for (final (s, e) in fallback) {
          windows.add(
            _VadWindowBounds(rawStart: s, rawEnd: e, padStart: s, padEnd: e),
          );
        }
      }

      final List<Map<String, dynamic>> segmentMaps = [];
      int segIdx = 1;
      final totalWins = windows.length;
      final progressStride = math.max(1, totalWins ~/ 25);

      for (int i = 0; i < totalWins; i++) {
        final win = windows[i];
        if (i == 0 || i == totalWins - 1 || i % progressStride == 0) {
          replyPort.send({
            'type': 'progress',
            'progress': 0.30 + 0.66 * ((i + 1) / math.max(1, totalWins)),
            'status': 'Sherpa-ONNX កំពុងស្រង់ឃ្លា ${i + 1}/$totalWins...',
          });
        }

        final chunk = SherpaOnnxService._normalizeChunk(
          wave.samples,
          win.padStart,
          win.padEnd,
        );
        final stream = recognizer!.createStream();
        try {
          stream.acceptWaveform(samples: chunk, sampleRate: wave.sampleRate);
          recognizer.decode(stream);
          final result = recognizer.getResult(stream);
          final text = SherpaOnnxService.cleanSherpaTranscript(
            result.text,
            eventTag: result.event,
          );
          if (text.isNotEmpty) {
            final (startMs, endMs) = SherpaOnnxService.refineWindowTimestamps(
              rawStartSample: win.rawStart,
              rawEndSample: win.rawEnd,
              padStartSample: win.padStart,
              padEndSample: win.padEnd,
              sampleRate: wave.sampleRate,
              timestampsSec: result.timestamps,
            );
            segmentMaps.add(
              SrtSegment(
                id: 'seg_${segIdx}_$startMs',
                index: segIdx,
                startMs: startMs,
                endMs: endMs > startMs ? endMs : startMs + SrtSegmenter.minPhraseMs,
                originalText: text,
                khmerText: '',
              ).toJson(),
            );
            segIdx++;
          }
        } finally {
          stream.free();
        }
      }

      replyPort.send({'type': 'done', 'segments': segmentMaps});
    } catch (e) {
      replyPort.send({
        'type': 'error',
        'message':
            'Sherpa-ONNX បរាជ័យ៖ ${e.toString().replaceFirst("Exception: ", "")}',
      });
    } finally {
      try {
        vad?.free();
      } catch (_) {}
    }
  });
}

class _VadWindowBounds {
  final int rawStart;
  final int rawEnd;
  final int padStart;
  final int padEnd;

  const _VadWindowBounds({
    required this.rawStart,
    required this.rawEnd,
    required this.padStart,
    required this.padEnd,
  });
}

class _ResolvedSherpaFiles {
  final String type;
  final String tokens;
  final String? encoder;
  final String? decoder;
  final String? singleModel;
  final String? sileroVadPath;

  const _ResolvedSherpaFiles({
    required this.type,
    required this.tokens,
    this.encoder,
    this.decoder,
    this.singleModel,
    this.sileroVadPath,
  });
}
