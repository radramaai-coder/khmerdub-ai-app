import 'dart:io';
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
/// Supports Whisper ONNX (`encoder*.onnx`, `decoder*.onnx`, `tokens.txt`),
/// SenseVoice ONNX (`model*.onnx`, `tokens.txt`), or Paraformer ONNX models
/// placed in the app's local `models/sherpa_onnx/` directory.
class SherpaOnnxService {
  static bool _bindingsInitialized = false;

  // Lightweight multilingual SenseVoice int8 model bundle hosted on GitHub Releases / HuggingFace.
  static const Map<String, String> defaultWhisperTinyFiles = {
    'tiny-encoder.int8.onnx':
        'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main/tiny-encoder.int8.onnx',
    'tiny-decoder.int8.onnx':
        'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main/tiny-decoder.int8.onnx',
    'tiny-tokens.txt':
        'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/main/tiny-tokens.txt',
  };

  void _ensureBindings() {
    if (!_bindingsInitialized) {
      sherpa_onnx.initBindings();
      _bindingsInitialized = true;
    }
  }

  Future<Directory> getModelDirectory() async {
    final docDir = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docDir.path, 'models', 'sherpa_onnx'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Inspects installed Sherpa-ONNX model files on disk.
  Future<SherpaModelInfo> inspectModel() async {
    final dir = await getModelDirectory();
    final files = await _listFiles(dir);
    int totalBytes = 0;
    for (final f in files) {
      totalBytes += await f.length();
    }

    final resolved = _resolveModelFiles(files);
    return SherpaModelInfo(
      isInstalled: resolved != null,
      sizeBytes: totalBytes,
      modelDir: dir.path,
      detectedType: resolved?.type ?? 'Not Installed',
    );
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
        final sink = target.openWrite();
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
        await sink.close();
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
      if (await f.exists()) {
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

  /// Runs offline transcription on a 16kHz mono PCM WAV file using `sherpa_onnx`,
  /// segmenting speech into short 1–3 second phrases for tight lip-sync dubbing.
  Future<List<SrtSegment>> transcribeWav16k({
    required String wavPath,
    void Function(double progress, String status)? onProgress,
  }) async {
    final dir = await getModelDirectory();
    final files = await _listFiles(dir);
    final resolved = _resolveModelFiles(files);

    if (resolved == null) {
      throw Exception(
        'មិនទាន់បានដំឡើងម៉ូដែល Sherpa-ONNX ទេ។ សូមចូលទៅ «ការកំណត់ → គ្រប់គ្រង Local AI Models» ដើម្បីទាញយក ឬប្តូរទៅ Gemini AI (Online)។',
      );
    }

    onProgress?.call(0.1, 'កំពុងផ្ទុក Sherpa-ONNX (${resolved.type})...');
    _ensureBindings();

    final config = _buildRecognizerConfig(resolved);
    final recognizer = await sherpa_onnx.OfflineRecognizer.createAsync(config);

    try {
      final wave = sherpa_onnx.readWave(wavPath);
      if (wave.samples.isEmpty) {
        return [];
      }

      // Segment the waveform into speech windows of 1.0–3.0 seconds using energy VAD.
      final windows = _segmentSpeechWindows(
        wave.samples,
        sampleRate: wave.sampleRate,
      );

      final List<SrtSegment> segments = [];
      int segIdx = 1;

      for (int i = 0; i < windows.length; i++) {
        final w = windows[i];
        onProgress?.call(
          0.15 + 0.80 * ((i + 1) / windows.length),
          'Sherpa-ONNX កំពុងស្រង់ឃ្លា ${i + 1}/${windows.length}...',
        );

        final chunk = Float32List.sublistView(wave.samples, w.startSample, w.endSample);
        final stream = recognizer.createStream();
        try {
          stream.acceptWaveform(samples: chunk, sampleRate: wave.sampleRate);
          recognizer.decode(stream);
          final result = recognizer.getResult(stream);
          final text = result.text.trim();
          if (text.isNotEmpty) {
            final startMs = ((w.startSample / wave.sampleRate) * 1000).round();
            final endMs = ((w.endSample / wave.sampleRate) * 1000).round();
            segments.add(
              SrtSegment(
                id: 'seg_${segIdx}_$startMs',
                index: segIdx,
                startMs: startMs,
                endMs: endMs > startMs ? endMs : startMs + 1200,
                originalText: text,
                khmerText: '',
              ),
            );
            segIdx++;
          }
        } finally {
          stream.free();
        }
      }

      onProgress?.call(1.0, 'ស្រង់អត្ថបទ Offline រួចរាល់');
      return SrtSegmenter.enforceShortPhrases(segments);
    } finally {
      recognizer.free();
    }
  }

  sherpa_onnx.OfflineRecognizerConfig _buildRecognizerConfig(
    _ResolvedSherpaFiles files,
  ) {
    if (files.type == 'whisper') {
      return sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          whisper: sherpa_onnx.OfflineWhisperModelConfig(
            encoder: files.encoder!,
            decoder: files.decoder!,
            task: 'transcribe',
          ),
          tokens: files.tokens,
          modelType: 'whisper',
          numThreads: 4,
        ),
      );
    }

    if (files.type == 'sense_voice') {
      return sherpa_onnx.OfflineRecognizerConfig(
        model: sherpa_onnx.OfflineModelConfig(
          senseVoice: sherpa_onnx.OfflineSenseVoiceModelConfig(
            model: files.singleModel!,
            useInverseTextNormalization: true,
          ),
          tokens: files.tokens,
          numThreads: 4,
        ),
      );
    }

    return sherpa_onnx.OfflineRecognizerConfig(
      model: sherpa_onnx.OfflineModelConfig(
        paraformer: sherpa_onnx.OfflineParaformerModelConfig(
          model: files.singleModel!,
        ),
        tokens: files.tokens,
        numThreads: 4,
      ),
    );
  }

  /// Energy-based speech segmenter producing 1–3 second chunks for lip-sync SRT lines.
  List<_AudioWindow> _segmentSpeechWindows(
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

    if (activeStart != null && samples.length - activeStart >= minWindowSamples ~/ 2) {
      windows.add(_AudioWindow(activeStart, samples.length));
    }

    // Fallback: slice fixed 2.5s windows if audio was very quiet.
    if (windows.isEmpty && samples.isNotEmpty) {
      final step = (sampleRate * 2.5).round();
      for (int s = 0; s < samples.length; s += step) {
        windows.add(_AudioWindow(s, math.min(s + step, samples.length)));
      }
    }
    return windows;
  }

  Future<List<File>> _listFiles(Directory dir) async {
    if (!await dir.exists()) return const [];
    final List<File> out = [];
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) out.add(entity);
    }
    return out;
  }

  _ResolvedSherpaFiles? _resolveModelFiles(List<File> files) {
    String? tokens;
    String? encoder;
    String? decoder;
    String? singleModel;

    for (final f in files) {
      final name = p.basename(f.path).toLowerCase();
      if (name.contains('tokens') && name.endsWith('.txt')) {
        tokens = f.path;
      } else if (name.contains('encoder') && name.endsWith('.onnx')) {
        encoder = f.path;
      } else if (name.contains('decoder') && name.endsWith('.onnx')) {
        decoder = f.path;
      } else if (name.endsWith('.onnx')) {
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
      final isSenseVoice = p.basename(singleModel).toLowerCase().contains('sense');
      return _ResolvedSherpaFiles(
        type: isSenseVoice ? 'sense_voice' : 'paraformer',
        tokens: tokens,
        singleModel: singleModel,
      );
    }
    return null;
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

class _AudioWindow {
  final int startSample;
  final int endSample;

  const _AudioWindow(this.startSample, this.endSample);
}
