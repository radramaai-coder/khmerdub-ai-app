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
}

/// Offline Speech-to-Text engine powered by `sherpa_onnx` (`arm64-v8a` native).
///
/// Runs native model initialization, WAV loading, VAD chunking, and decoding
/// completely inside a background Dart [Isolate] to prevent UI freezing and
/// Android ANR crashes.
class SherpaOnnxService {
  // Lightweight multilingual Whisper Tiny INT8 model files.
  static const Map<String, String> defaultWhisperTinyFiles = {
    'tiny-encoder.int8.onnx':
        'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main/tiny-encoder.int8.onnx',
    'tiny-decoder.int8.onnx':
        'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main/tiny-decoder.int8.onnx',
    'tiny-tokens.txt':
        'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main/tiny-tokens.txt',
  };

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

  /// Downloads the lightweight Whisper Tiny INT8 ONNX model (~40 MB total)
  /// directly into `<appDocDir>/models/sherpa_onnx/`.
  Future<void> downloadDefaultWhisperModel({
    void Function(double progress, String label)? onProgress,
  }) async {
    final dir = await getModelDirectory();
    final entries = defaultWhisperTinyFiles.entries.toList();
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
      onProgress?.call(1.0, 'ទាញយក Sherpa-ONNX រួចរាល់ 100%');
    } finally {
      client.close();
    }
  }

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
        'សូមចូល «ការកំណត់ → គ្រប់គ្រង Local AI Models» ដើម្បីទាញយកម្តងទៀត ឬប្តូរទៅ Gemini AI (Online)។',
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
    String? tokens;
    String? encoder;
    String? decoder;
    String? singleModel;

    for (final f in files) {
      if (!await f.exists()) continue;
      final size = await f.length();
      if (size <= 0) continue;

      final name = p.basename(f.path).toLowerCase();
      if (name.endsWith('.part')) continue;

      if (name.contains('tokens') && name.endsWith('.txt')) {
        tokens = f.path;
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

    if (tokens == null) return null;
    if (encoder != null && decoder != null) {
      return _ResolvedSherpaFiles(
        type: 'whisper',
        tokens: tokens,
        encoder: encoder,
        decoder: decoder,
      );
    }
    if (singleModel != null) {
      final isSenseVoice =
          p.basename(singleModel).toLowerCase().contains('sense');
      return _ResolvedSherpaFiles(
        type: isSenseVoice ? 'sense_voice' : 'paraformer',
        tokens: tokens,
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
    // Re-verify files exist on disk inside isolate before calling native FFI.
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
      'status': 'កំពុងចាប់ផ្តើម Native Sherpa-ONNX...',
    });

    // FFI bindings are per-isolate and MUST be initialized in this worker isolate.
    sherpa_onnx.initBindings();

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
          numThreads: 2, // Safer RAM & thermal footprint on mobile arm64-v8a
        ),
      );
    } else if (modelType == 'sense_voice') {
      config = sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          senseVoice: sherpa_onnx.OfflineSenseVoiceModelConfig(
            model: singleModelPath,
            useInverseTextNormalization: true,
          ),
          tokens: tokensPath,
          numThreads: 2,
        ),
      );
    } else {
      config = sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          paraformer: sherpa_onnx.OfflineParaformerModelConfig(
            model: singleModelPath,
          ),
          tokens: tokensPath,
          numThreads: 2,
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
      'status': 'កំពុងអានសំឡេង 16kHz WAV...',
    });
    final wave = sherpa_onnx.readWave(wavPath);
    if (wave.samples.isEmpty) {
      sendPort.send({'type': 'done', 'segments': const <Map<String, dynamic>>[]});
      return;
    }

    final windows = _segmentSpeechWindowsIsolate(
      wave.samples,
      sampleRate: wave.sampleRate,
    );

    final List<Map<String, dynamic>> segmentMaps = [];
    int segIdx = 1;

    for (int i = 0; i < windows.length; i++) {
      final w = windows[i];
      sendPort.send({
        'type': 'progress',
        'progress': 0.30 + 0.65 * ((i + 1) / math.max(1, windows.length)),
        'status': 'Sherpa-ONNX កំពុងស្រង់ឃ្លា ${i + 1}/${windows.length}...',
      });

      final chunk = Float32List.sublistView(
        wave.samples,
        w.startSample,
        w.endSample,
      );
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(samples: chunk, sampleRate: wave.sampleRate);
        recognizer.decode(stream);
        final result = recognizer.getResult(stream);
        final text = result.text.trim();
        if (text.isNotEmpty) {
          final startMs = ((w.startSample / wave.sampleRate) * 1000).round();
          final endMs = ((w.endSample / wave.sampleRate) * 1000).round();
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

List<_AudioWindow> _segmentSpeechWindowsIsolate(
  Float32List samples, {
  required int sampleRate,
}) {
  final int frameLen = (sampleRate * 0.05).round(); // 50ms frame
  final int maxWindowSamples = (sampleRate * 2.9).round(); // ~2.9s max phrase
  final int minWindowSamples = (sampleRate * 0.9).round(); // ~0.9s min phrase
  final int silenceSplitFrames = 6; // 300ms pause splits phrase

  final List<_AudioWindow> windows = [];
  int? activeStart;
  int silenceCount = 0;

  for (int pos = 0; pos < samples.length; pos += frameLen) {
    final end = math.min(pos + frameLen, samples.length);
    double sumSq = 0.0;
    for (int i = pos; i < end; i++) {
      sumSq += samples[i] * samples[i];
    }
    final rms = math.sqrt(sumSq / math.max(1, end - pos));
    final isSpeech = rms > 0.012;

    if (isSpeech) {
      activeStart ??= pos;
      silenceCount = 0;
      if (end - activeStart >= maxWindowSamples) {
        windows.add(_AudioWindow(activeStart, end));
        activeStart = null;
      }
    } else if (activeStart != null) {
      silenceCount++;
      if (silenceCount >= silenceSplitFrames) {
        final splitEnd = math.min(pos, samples.length);
        if (splitEnd - activeStart >= minWindowSamples) {
          windows.add(_AudioWindow(activeStart, splitEnd));
        }
        activeStart = null;
        silenceCount = 0;
      }
    }
  }

  if (activeStart != null &&
      samples.length - activeStart >= minWindowSamples ~/ 2) {
    windows.add(_AudioWindow(activeStart, samples.length));
  }

  if (windows.isEmpty && samples.isNotEmpty) {
    final step = (sampleRate * 2.5).round();
    for (int s = 0; s < samples.length; s += step) {
      windows.add(_AudioWindow(s, math.min(s + step, samples.length)));
    }
  }
  return windows;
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

class _AudioWindow {
  final int startSample;
  final int endSample;

  const _AudioWindow(this.startSample, this.endSample);
}
