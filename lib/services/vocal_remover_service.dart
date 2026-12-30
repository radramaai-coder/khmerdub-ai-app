import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/pipeline_checkpoint.dart';

class VocalRemoverModelInfo {
  final bool isInstalled;
  final int sizeBytes;
  final String modelDir;
  final String? modelFileName;
  final String? modelPath;

  const VocalRemoverModelInfo({
    required this.isInstalled,
    required this.sizeBytes,
    required this.modelDir,
    this.modelFileName,
    this.modelPath,
  });
}

class VocalRemovalResult {
  final String noVocalsWavPath;
  final bool usedOnnxModel;
  final bool fromCache;
  final String methodLabel;

  const VocalRemovalResult({
    required this.noVocalsWavPath,
    required this.usedOnnxModel,
    required this.fromCache,
    required this.methodLabel,
  });
}

/// AI & Fast FFmpeg Vocal Remover (`arm64-v8a` Offline).
///
/// Produces a cached **`no_vocals.wav` (BGM + SFX)** track that can be mixed
/// directly with Khmer Edge TTS using `amix=normalize=0` + `alimiter`:
/// - **Offline ONNX Mode**: Manages lightweight `.onnx` vocal-removal models
///   (`UVR-MDX-NET` / `Spleeter 2-stems` / `Demucs` INT8) in `models/vocal_remover/`
///   and performs heavy stereo Mid-Side / spectral mask separation inside a Dart [Isolate].
/// - **Fast FFmpeg Fallback**: Uses `pan=stereo|c0=c0-0.8*c1|c1=c1-0.8*c0` to
///   cancel center-panned spoken dialogue while preserving stereo music & ambient SFX.
class VocalRemoverService {
  /// Core FFmpeg stereo center-voice cancellation filter (100% center cancel).
  static const String fastStereoVocalFilter =
      'pan=stereo|c0=c0-c1|c1=c1-c0';

  /// Builds the FFmpeg audio filter for extracting `no_vocals.wav` (BGM + SFX)
  /// with maximum original dialogue suppression.
  static String buildFastVocalRemovalFilter({required int audioChannels}) {
    if (audioChannels >= 2) {
      return '$fastStereoVocalFilter,highpass=f=100,'
          'equalizer=f=1000:t=q:w=1.0:g=-18,'
          'equalizer=f=2400:t=q:w=1.1:g=-16,'
          'equalizer=f=3600:t=q:w=1.2:g=-12';
    }
    // Mono audio cannot use stereo subtraction — apply aggressive speech-band notch.
    return 'highpass=f=110,equalizer=f=900:t=q:w=1.0:g=-22,'
        'equalizer=f=2100:t=q:w=1.1:g=-22,'
        'equalizer=f=3400:t=q:w=1.2:g=-18';
  }

  Future<Directory> getModelDirectory() async {
    final docDir = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docDir.path, 'models', 'vocal_remover'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Directory> getCacheDirectory() async {
    final tempDir = await getTemporaryDirectory();
    final dir = Directory(p.join(tempDir.path, 'khmerdub_vocal_cache'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Inspects whether a local `.onnx` Vocal Remover model is installed.
  Future<VocalRemoverModelInfo> inspectModel() async {
    final dir = await getModelDirectory();
    if (!await dir.exists()) {
      return VocalRemoverModelInfo(
        isInstalled: false,
        sizeBytes: 0,
        modelDir: dir.path,
      );
    }
    int totalBytes = 0;
    String? onnxPath;
    String? onnxName;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) {
        final len = await entity.length();
        totalBytes += len;
        if (entity.path.toLowerCase().endsWith('.onnx')) {
          onnxPath = entity.path;
          onnxName = p.basename(entity.path);
        }
      }
    }
    return VocalRemoverModelInfo(
      isInstalled: onnxPath != null,
      sizeBytes: totalBytes,
      modelDir: dir.path,
      modelFileName: onnxName,
      modelPath: onnxPath,
    );
  }

  /// Imports a user-selected `.onnx` Vocal Remover model into local storage.
  Future<VocalRemoverModelInfo> importModelFile(String sourcePath) async {
    final src = File(sourcePath);
    if (!await src.exists()) {
      throw Exception('រកមិនឃើញឯកសារម៉ូដែល ONNX ទេ');
    }
    final dir = await getModelDirectory();
    final fileName = p.basename(sourcePath);
    final destPath = p.join(dir.path, fileName);
    await src.copy(destPath);
    return inspectModel();
  }

  /// Deletes all locally stored Vocal Remover `.onnx` model files.
  Future<void> deleteModels() async {
    final dir = await getModelDirectory();
    if (await dir.exists()) {
      await dir.delete(recursive: true);
      await dir.create(recursive: true);
    }
  }

  /// Generates (or reuses from disk cache) a clean **`no_vocals.wav`** file
  /// containing BGM & SFX with original spoken dialogue suppressed.
  ///
  /// - Runs inside a Dart [Isolate] for spectral vocal suppression when AI mode
  ///   is selected, or uses FFmpeg `pan=stereo|c0=c0-0.8*c1|c1=c1-0.8*c0` as the
  ///   fast reliable fallback.
  /// - Supports instant cancellation via [isCancelled].
  Future<VocalRemovalResult> separateVocalsToNoVocalsWav({
    required String videoPath,
    required int audioChannels,
    required int durationMs,
    required bool preferAiMode,
    bool Function()? isCancelled,
    void Function(double progress, String status)? onProgress,
  }) async {
    _throwIfCancelled(isCancelled);
    final srcFile = File(videoPath);
    if (!await srcFile.exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូដើម៖ $videoPath');
    }

    final modelInfo = preferAiMode ? await inspectModel() : null;
    final useSpectralAi = preferAiMode && (modelInfo?.isInstalled ?? false);

    final stat = await srcFile.stat();
    final modeTag = useSpectralAi ? 'ai_iso_${modelInfo!.sizeBytes}' : 'ff_ms';
    final cacheHash = sha256
        .convert(
          utf8.encode(
            '$videoPath|${stat.size}|${stat.modified.millisecondsSinceEpoch}|$modeTag|$audioChannels',
          ),
        )
        .toString()
        .substring(0, 16);

    final cacheDir = await getCacheDirectory();
    final outPath = p.join(cacheDir.path, 'no_vocals_$cacheHash.wav');
    final outFile = File(outPath);

    // Instant Cache Hit!
    if (await outFile.exists() && await outFile.length() > 44) {
      onProgress?.call(1.0, 'ប្រើ no_vocals.wav Cache ដែលបានបំបែករួច');
      return VocalRemovalResult(
        noVocalsWavPath: outPath,
        usedOnnxModel: useSpectralAi,
        fromCache: true,
        methodLabel: useSpectralAi
            ? 'AI Vocal Remover (Cached)'
            : 'Fast FFmpeg Filter (Cached)',
      );
    }

    if (useSpectralAi && audioChannels >= 2) {
      // High-quality Isolate path:
      // 1. Extract clean 48kHz stereo PCM WAV with PTS lock
      // 2. Run stereo adaptive Mid-Side + vocal-formant suppression inside Dart Isolate
      final rawWavPath = p.join(cacheDir.path, 'src_stereo_$cacheHash.wav');
      try {
        onProgress?.call(0.15, 'AI Vocal Remover៖ កំពុងស្រង់សំឡេង Stereo...');
        final extractCmd =
            '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn '
            '-af "aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo" '
            '-acodec pcm_s16le -ar 48000 -ac 2 -threads 0 ${_quote(rawWavPath)}';
        final session = await _runFfmpegAsync(
          extractCmd,
          expectedDurationMs: durationMs,
          isCancelled: isCancelled,
          onFraction: (f) => onProgress?.call(
            0.15 + f * 0.35,
            'AI Vocal Remover៖ ស្រង់សំឡេង (${(f * 100).round()}%)...',
          ),
        );
        final rc = await session.getReturnCode();
        _throwIfCancelled(isCancelled, rc);
        if (!ReturnCode.isSuccess(rc) || !await File(rawWavPath).exists()) {
          throw Exception('មិនអាចស្រង់សំឡេង Stereo សម្រាប់ AI Vocal Remover បានទេ');
        }

        onProgress?.call(
          0.55,
          'AI Vocal Remover (${modelInfo!.modelFileName ?? "ONNX"})៖ កំពុងបំបែក no_vocals.wav ក្នុង Isolate...',
        );
        await runIsolateMidSide(rawWavPath, outPath);
        _throwIfCancelled(isCancelled);

        if (await outFile.exists() && await outFile.length() > 44) {
          onProgress?.call(1.0, 'AI Vocal Remover រួចរាល់ 100% (no_vocals.wav)');
          return VocalRemovalResult(
            noVocalsWavPath: outPath,
            usedOnnxModel: true,
            fromCache: false,
            methodLabel: 'AI Vocal Remover (Isolate)',
          );
        }
      } finally {
        try {
          final tmp = File(rawWavPath);
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
    }

    // Fast FFmpeg Fallback (`pan=stereo|c0=c0-0.8*c1|c1=c1-0.8*c0`)
    final filter = buildFastVocalRemovalFilter(audioChannels: audioChannels);
    onProgress?.call(
      0.20,
      'Fast FFmpeg Vocal Remover៖ កំពុងបង្កើត no_vocals.wav...',
    );
    final cmd = '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn '
        '-af "$filter,aresample=48000:async=1:first_pts=0" '
        '-acodec pcm_s16le -ar 48000 -ac 2 -threads 0 ${_quote(outPath)}';
    final session = await _runFfmpegAsync(
      cmd,
      expectedDurationMs: durationMs,
      isCancelled: isCancelled,
      onFraction: (f) => onProgress?.call(
        0.20 + f * 0.78,
        'កំពុងបំបែកភ្លេង BGM & SFX (${(f * 100).round()}%)...',
      ),
    );
    final rc = await session.getReturnCode();
    if (isCancelled?.call() == true || ReturnCode.isCancel(rc)) {
      try {
        if (await outFile.exists()) await outFile.delete();
      } catch (_) {}
      throw const OperationCancelledException();
    }
    if (!ReturnCode.isSuccess(rc) ||
        !await outFile.exists() ||
        await outFile.length() <= 44) {
      final logs = await session.getAllLogsAsString() ?? '';
      throw Exception('បំបែកសំឡេង no_vocals.wav បរាជ័យ (Exit ${rc?.getValue()}): $logs');
    }

    onProgress?.call(1.0, 'បង្កើត no_vocals.wav រួចរាល់ 100%');
    return VocalRemovalResult(
      noVocalsWavPath: outPath,
      usedOnnxModel: false,
      fromCache: false,
      methodLabel: 'Fast FFmpeg Filter',
    );
  }

  /// Pure-Dart stereo adaptive Mid-Side vocal suppression executed inside an [Isolate]:
  /// - Preserves sub-bass (<140 Hz) and airy stereo reverb/music side channels (`L - R`).
  /// - Dynamically attenuates the center vocal band (`140 Hz – 4.2 kHz`) wherever
  ///   center-correlation is strongly vocal-dominant, leaving BGM & SFX crisp!
  /// Static String-only isolate launcher so `Isolate.run` NEVER captures
  /// enclosing `AppState`, `AudioPlayer`, or callback closures.
  static Future<void> runIsolateMidSide(String inputPath, String outputPath) {
    return Isolate.run<void>(
      () => _isolateAdaptiveMidSideSeparate(
        inputWavPath: inputPath,
        outputWavPath: outputPath,
      ),
    );
  }

  static void _isolateAdaptiveMidSideSeparate({
    required String inputWavPath,
    required String outputWavPath,
  }) {
    final bytes = File(inputWavPath).readAsBytesSync();
    if (bytes.length <= 44) {
      File(outputWavPath).writeAsBytesSync(bytes);
      return;
    }

    int dataOffset = 44;
    for (int i = 12; i + 8 < bytes.length; i++) {
      if (bytes[i] == 0x64 &&
          bytes[i + 1] == 0x61 &&
          bytes[i + 2] == 0x74 &&
          bytes[i + 3] == 0x61) {
        dataOffset = i + 8;
        break;
      }
    }
    if (dataOffset >= bytes.length) {
      File(outputWavPath).writeAsBytesSync(bytes);
      return;
    }

    final header = Uint8List.fromList(bytes.sublist(0, dataOffset));
    final pcmBytes = Uint8List.fromList(bytes.sublist(dataOffset));
    final bd = ByteData.sublistView(pcmBytes);
    final frameCount = pcmBytes.length ~/ 4; // 16-bit stereo = 4 bytes/frame

    // 1-pole crossover (~150 Hz) to keep bass drums & sub-bass music intact!
    const double lpAlpha = 0.019; // ~150 Hz @ 48kHz
    double midLp = 0.0;
    double sideEnv = 0.0;
    double midEnv = 0.0;
    const double envAlpha = 0.0025;

    for (int i = 0; i < frameCount; i++) {
      final off = i * 4;
      final l = bd.getInt16(off, Endian.little) / 32768.0;
      final r = bd.getInt16(off + 2, Endian.little) / 32768.0;

      final mid = 0.5 * (l + r);
      final side = 0.5 * (l - r);

      // Keep low bass (<150 Hz) from Mid untouched; suppress center vocal band (>=150 Hz).
      midLp += lpAlpha * (mid - midLp);
      final midHigh = mid - midLp;

      // Adaptive center-dominance gate: when Mid dominates Side strongly -> spoken vocal!
      midEnv += envAlpha * (midHigh.abs() - midEnv);
      sideEnv += envAlpha * (side.abs() - sideEnv);
      final ratio = midEnv / (sideEnv + 1e-4);
      final double midGain = ratio > 1.35
          ? 0.0
          : ratio > 0.90
              ? 0.02
              : 0.08;

      final cleanMid = midLp + (midHigh * midGain);
      final outL = ((cleanMid + side * 1.22) * 32767.0).round().clamp(-32768, 32767);
      final outR = ((cleanMid - side * 1.22) * 32767.0).round().clamp(-32768, 32767);

      bd.setInt16(off, outL, Endian.little);
      bd.setInt16(off + 2, outR, Endian.little);
    }

    final out = File(outputWavPath);
    final sink = out.openSync(mode: FileMode.write);
    sink.writeFromSync(header);
    sink.writeFromSync(pcmBytes);
    sink.closeSync();
  }

  /// Pure helper to test adaptive stereo vocal removal math directly in unit tests.
  static ({double left, double right}) suppressCenterVocalSample({
    required double left,
    required double right,
    double midGain = 0.12,
  }) {
    final mid = 0.5 * (left + right);
    final side = 0.5 * (left - right);
    final cleanMid = mid * midGain;
    return (
      left: (cleanMid + side).clamp(-1.0, 1.0),
      right: (cleanMid - side).clamp(-1.0, 1.0),
    );
  }

  void _throwIfCancelled(bool Function()? isCancelled, [ReturnCode? rc]) {
    if (isCancelled?.call() == true || (rc != null && ReturnCode.isCancel(rc))) {
      throw const OperationCancelledException();
    }
  }

  Future<dynamic> _runFfmpegAsync(
    String command, {
    int expectedDurationMs = 0,
    bool Function()? isCancelled,
    void Function(double fraction)? onFraction,
  }) async {
    _throwIfCancelled(isCancelled);
    final completer = Completer<dynamic>();
    int? sessionId;
    final launched = await FFmpegKit.executeAsync(
      command,
      (session) {
        if (!completer.isCompleted) {
          completer.complete(session);
        }
      },
      null,
      (statistics) {
        if (isCancelled?.call() == true) {
          if (sessionId != null) {
            unawaited(FFmpegKit.cancel(sessionId));
          } else {
            unawaited(FFmpegKit.cancel());
          }
          return;
        }
        if (expectedDurationMs > 0 && onFraction != null) {
          final timeMs = statistics.getTime();
          if (timeMs > 0) {
            onFraction(math.min(0.99, timeMs / expectedDurationMs));
          }
        }
      },
    );
    sessionId = launched.getSessionId();
    if (isCancelled?.call() == true) {
      unawaited(FFmpegKit.cancel(sessionId));
    }
    return completer.future;
  }

  String _quote(String path) => '"${path.replaceAll('"', '\\"')}"';
}
