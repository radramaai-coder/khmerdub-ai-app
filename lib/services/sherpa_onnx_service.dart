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

  const SherpaModelInfo({
    required this.isInstalled,
    required this.sizeBytes,
    required this.modelDir,
    required this.detectedType,
  });

  bool get isHighPrecisionSenseVoice => detectedType == 'sense_voice';
}

/// High-Precision Offline Speech-to-Text engine powered by `sherpa_onnx` (`arm64-v8a` native).
///
/// Key accuracy upgrades:
/// - **Default High-Precision Model**: `SenseVoice-Small HD (INT8)` (zh/en/ja/ko/yue,
///   5x+ more accurate than Whisper Tiny on dramas/anime with BGM, plus native
///   `<|BGM|>` / `<|Speech|>` filtering).
/// - **Adaptive Noise-Floor Speech-Band VAD**: hysteresis thresholding, valley-splitting
///   up to 8.0s (never chops mid-word at 2.9s), 200ms pre/post syllable padding, and
///   chunk peak normalization.
/// - **Background Isolate Execution**: keeps all native C++ loading & inference
///   completely off the UI thread to prevent freezes and Android ANR crashes.
class SherpaOnnxService {
  /// High-precision SenseVoice-Small INT8 model (~228 MB, zh/en/ja/ko/yue + BGM event detection).
  static const Map<String, String> defaultSenseVoiceHdFiles = {
    'sense-voice-model.int8.onnx':
        'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx',
    'sense-voice-tokens.txt':
        'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/tokens.txt',
  };

  static final RegExp _sherpaMetaTagRegex = RegExp(r'<\|[^|>]+\|>');
  static final RegExp _whisperNoiseTagRegex = RegExp(
    r'\[(BLANK_AUDIO|NO_SPEECH|MUSIC|SILENCE|APPLAUSE|LAUGHTER)\]',
    caseSensitive: false,
  );

  /// Cleans raw Sherpa-ONNX (SenseVoice / Whisper / Paraformer) output:
  /// - Automatically drops chunks tagged as `<|BGM|>`, `<|NOSPEECH|>`, etc.
  ///   when no `<|Speech|>` tag is present.
  /// - Strips SenseVoice language/emotion tags (`<|zh|>`, `<|NEUTRAL|>`, `<|Speech|>`).
  /// - Rejects music/singing cues and hallucination repetition loops.
  static String cleanSherpaTranscript(String rawText) {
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

    var cleaned = trimmed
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

  /// High-precision adaptive noise-floor VAD with speech-band emphasis,
  /// hysteresis gating, natural pause valley-splitting (up to 8s utterances),
  /// and 200ms pre/post syllable padding so words are never clipped mid-syllable.
  static List<(int startSample, int endSample)> segmentSpeechWindows(
    Float32List samples, {
    required int sampleRate,
  }) {
    if (samples.isEmpty || sampleRate <= 0) return const [];

    final int frameLen = math.max(1, (sampleRate * 0.03).round()); // 30ms frame
    final int numFrames = (samples.length / frameLen).ceil();
    final frameScores = Float32List(numFrames);

    // 1. Compute speech-band emphasized RMS with ZCR gating per 30ms frame.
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

      // Human speech energy has balanced mid-frequency ZCR (0.015..0.42);
      // attenuate pure sub-bass rumble (very low ZCR) or pure static hiss (very high ZCR).
      final speechWeight = (zcr >= 0.012 && zcr <= 0.45) ? 1.0 : 0.45;
      frameScores[f] = ((0.55 * rms) + (0.45 * preEmphRms)) * speechWeight;
    }

    // 2. Adaptive noise floor from the 20th-percentile energy frame.
    final sortedScores = List<double>.from(frameScores)..sort();
    final noiseFloor = sortedScores[(sortedScores.length * 0.20).floor()];
    final enterThresh = math.max(0.011, noiseFloor * 2.35).clamp(0.011, 0.09);
    final stayThresh = enterThresh * 0.62;

    // 3. Hysteresis speech segmentation with natural pause detection.
    final int minSpeechFrames = math.max(1, (0.35 / 0.03).round()); // 350ms min utterance
    final int silenceEndFrames = math.max(1, (0.36 / 0.03).round()); // 360ms natural pause
    final int maxSpeechFrames = math.max(1, (8.0 / 0.03).round()); // 8.0s max natural context
    final int valleySearchStartFrames = math.max(1, (4.5 / 0.03).round());
    final int padSamples = (sampleRate * 0.20).round(); // 200ms pre/post syllable padding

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
          // Never blind-chop mid-word: find lowest-energy valley between 4.5s and 8.0s!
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
        numFrames - activeStartFrame >= minSpeechFrames ~/ 2) {
      rawFrameWindows.add((activeStartFrame, numFrames));
    }

    // 4. Convert frames -> padded sample windows, keeping tiny overlaps bounded.
    final List<(int, int)> sampleWindows = [];
    for (final (sf, ef) in rawFrameWindows) {
      final sSample = math.max(0, sf * frameLen - padSamples);
      final eSample = math.min(samples.length, ef * frameLen + padSamples);
      if (eSample - sSample >= (sampleRate * 0.30).round()) {
        sampleWindows.add((sSample, eSample));
      }
    }

    // Fallback if entire track is very quiet continuous audio: use overlapping 6s windows.
    if (sampleWindows.isEmpty && samples.isNotEmpty) {
      final step = (sampleRate * 6.0).round();
      for (int s = 0; s < samples.length; s += step) {
        final e = math.min(s + step + padSamples, samples.length);
        sampleWindows.add((s, e));
      }
    }

    return sampleWindows;
  }

  /// Gently peak-normalizes a speech chunk so quiet speakers decode clearly.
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
    );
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

  /// Downloads the high-precision SenseVoice-Small HD INT8 model (~228 MB)
  /// directly into `<appDocDir>/models/sherpa_onnx/`, removing any older
  /// low-accuracy Whisper Tiny files so Sherpa-ONNX uses SenseVoice HD immediately.
  Future<void> downloadDefaultHighPrecisionModel({
    void Function(double progress, String label)? onProgress,
  }) async {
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
                'កំពុងទាញយក SenseVoice HD ${(filePct * 100).round()}%',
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

      onProgress?.call(1.0, 'ទាញយក SenseVoice HD រួចរាល់ 100%');
    } finally {
      client.close();
    }
  }

  /// Backward-compatible alias that downloads the upgraded SenseVoice HD model.
  Future<void> downloadDefaultWhisperModel({
    void Function(double progress, String label)? onProgress,
  }) =>
      downloadDefaultHighPrecisionModel(onProgress: onProgress);

  /// Copies user-picked `.onnx` / `tokens.txt` files into the Sherpa model directory.
  Future<void> importModelFiles(List<String> sourcePaths) async {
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
    final dir = await getModelDirectory();
    if (await dir.exists()) {
      await for (final entity in dir.list()) {
        await entity.delete(recursive: true);
      }
    }
  }

  /// Runs offline transcription on a 16kHz mono 16-bit PCM WAV file inside a
  /// dedicated background [Isolate], preventing UI freezing and ANR crashes.
  Future<List<SrtSegment>> transcribeWav16k({
    required String wavPath,
    void Function(double progress, String status)? onProgress,
  }) async {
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

    onProgress?.call(
      0.08,
      'កំពុងផ្ទុក Sherpa-ONNX (${resolved.type}) ក្នុង Background Isolate...',
    );

    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final completer = Completer<List<SrtSegment>>();

    Isolate? workerIsolate;
    StreamSubscription<dynamic>? messageSub;
    StreamSubscription<dynamic>? errorSub;
    StreamSubscription<dynamic>? exitSub;

    try {
      messageSub = receivePort.listen((dynamic message) {
        if (message is Map<String, dynamic>) {
          final kind = message['type'] as String?;
          if (kind == 'progress') {
            final pct = (message['progress'] as num?)?.toDouble() ?? 0.1;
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

      errorSub = errorPort.listen((dynamic err) {
        if (!completer.isCompleted) {
          completer.completeError(
            Exception('Sherpa-ONNX Background Isolate មានបញ្ហា៖ $err'),
          );
        }
      });

      exitSub = exitPort.listen((_) {
        if (!completer.isCompleted) {
          completer.completeError(
            Exception(
              'Sherpa-ONNX ត្រូវបានបិទភ្លាមៗ (អាចខ្វះ RAM ឬឯកសារ Model ខូច)។ '
              'សូមទាញយក Model ម្តងទៀត ឬប្រើ Gemini AI (Online)។',
            ),
          );
        }
      });

      workerIsolate = await Isolate.spawn(
        _sherpaIsolateEntry,
        <String, dynamic>{
          'sendPort': receivePort.sendPort,
          'wavPath': wavPath,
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

      final result = await completer.future.timeout(
        const Duration(minutes: 10),
        onTimeout: () => throw Exception(
          'Sherpa-ONNX ដំណើរការលើសពេលកំណត់ (Timeout)',
        ),
      );
      onProgress?.call(1.0, 'ស្រង់អត្ថបទ Offline រួចរាល់');
      return result;
    } finally {
      await messageSub?.cancel();
      await errorSub?.cancel();
      await exitSub?.cancel();
      receivePort.close();
      errorPort.close();
      exitPort.close();
      workerIsolate?.kill(priority: Isolate.immediate);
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

    for (final f in files) {
      if (!await f.exists()) continue;
      final size = await f.length();
      if (size <= 0) continue;

      final name = p.basename(f.path).toLowerCase();
      if (name.endsWith('.part')) continue;

      if (name.contains('sense') && name.contains('tokens') && name.endsWith('.txt')) {
        senseVoiceTokens = f.path;
      } else if (name.contains('sense') && name.endsWith('.onnx') && size > 1024) {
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
      );
    }

    // 2. Whisper encoder/decoder pair
    if (genericTokens != null && encoder != null && decoder != null) {
      return _ResolvedSherpaFiles(
        type: 'whisper',
        tokens: genericTokens,
        encoder: encoder,
        decoder: decoder,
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
      );
    }
    return null;
  }
}

/// Top-level background Isolate entry point for Sherpa-ONNX inference.
/// Keeps all native C++ loading and decoding completely off the UI thread.
void _sherpaIsolateEntry(Map<String, dynamic> args) {
  final sendPort = args['sendPort'] as SendPort;
  final wavPath = args['wavPath'] as String;
  final modelType = args['type'] as String;
  final tokensPath = args['tokens'] as String;
  final encoderPath = args['encoder'] as String;
  final decoderPath = args['decoder'] as String;
  final singleModelPath = args['singleModel'] as String;

  sherpa_onnx.OfflineRecognizer? recognizer;

  try {
    if (!File(wavPath).existsSync() || !File(tokensPath).existsSync()) {
      throw Exception('រកមិនឃើញឯកសារ WAV ឬ tokens.txt លើឧបករណ៍');
    }
    if (modelType == 'whisper') {
      if (!File(encoderPath).existsSync() || !File(decoderPath).existsSync()) {
        throw Exception('រកមិនឃើញឯកសារ Whisper encoder/decoder .onnx');
      }
    } else if (!File(singleModelPath).existsSync()) {
      throw Exception('រកមិនឃើញឯកសារ .onnx model');
    }

    sendPort.send({
      'type': 'progress',
      'progress': 0.12,
      'status': 'កំពុងចាប់ផ្តើម Native Sherpa-ONNX ($modelType)...',
    });

    sherpa_onnx.initBindings();

    final threads = math.min(4, math.max(2, Platform.numberOfProcessors ~/ 2));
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

    sendPort.send({
      'type': 'progress',
      'progress': 0.20,
      'status': 'កំពុងផ្ទុកម៉ូដែល $modelType ចូល RAM...',
    });
    recognizer = sherpa_onnx.OfflineRecognizer(config);

    sendPort.send({
      'type': 'progress',
      'progress': 0.28,
      'status': 'កំពុងវិភាគសំឡេងនិយាយ (Adaptive Speech VAD)...',
    });
    final wave = sherpa_onnx.readWave(wavPath);
    if (wave.samples.isEmpty) {
      sendPort.send({'type': 'done', 'segments': const <Map<String, dynamic>>[]});
      return;
    }

    final windows = SherpaOnnxService.segmentSpeechWindows(
      wave.samples,
      sampleRate: wave.sampleRate,
    );

    final List<Map<String, dynamic>> segmentMaps = [];
    int segIdx = 1;

    for (int i = 0; i < windows.length; i++) {
      final (startSample, endSample) = windows[i];
      sendPort.send({
        'type': 'progress',
        'progress': 0.30 + 0.65 * ((i + 1) / math.max(1, windows.length)),
        'status': 'Sherpa-ONNX កំពុងស្រង់ឃ្លា ${i + 1}/${windows.length}...',
      });

      final chunk = SherpaOnnxService._normalizeChunk(
        wave.samples,
        startSample,
        endSample,
      );
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(samples: chunk, sampleRate: wave.sampleRate);
        recognizer.decode(stream);
        final result = recognizer.getResult(stream);
        final text = SherpaOnnxService.cleanSherpaTranscript(result.text);
        if (text.isNotEmpty) {
          final startMs = ((startSample / wave.sampleRate) * 1000).round();
          final endMs = ((endSample / wave.sampleRate) * 1000).round();
          segmentMaps.add(
            SrtSegment(
              id: 'seg_${segIdx}_$startMs',
              index: segIdx,
              startMs: startMs,
              endMs: endMs > startMs ? endMs : startMs + 1200,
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

    sendPort.send({'type': 'done', 'segments': segmentMaps});
  } catch (e) {
    sendPort.send({
      'type': 'error',
      'message': 'Sherpa-ONNX បរាជ័យ៖ ${e.toString().replaceFirst("Exception: ", "")}',
    });
  } finally {
    try {
      recognizer?.free();
    } catch (_) {}
  }
}

class _ResolvedSherpaFiles {
  final String type;
  final String tokens;
  final String? encoder;
  final String? decoder;
  final String? singleModel;

  const _ResolvedSherpaFiles({
    required this.type,
    required this.tokens,
    this.encoder,
    this.decoder,
    this.singleModel,
  });
}
