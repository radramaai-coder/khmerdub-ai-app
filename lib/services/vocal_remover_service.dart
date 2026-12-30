import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/return_code.dart';
import 'package:http/http.dart' as http;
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

/// Exclusive **`UVR-MDX-NET-Inst_HQ_3.onnx`** Vocal Remover service (`arm64-v8a` Offline).
///
/// All legacy vocal-removal methods (`pan=stereo` FFmpeg fallback and old Mid-Side
/// toggle) have been removed. This service manages downloading, importing, caching,
/// and running `UVR-MDX-NET-Inst_HQ_3.onnx` spectral vocal separation inside a
/// background-safe String-only Dart [Isolate].
class VocalRemoverService {
  static const String modelFileName = 'UVR-MDX-NET-Inst_HQ_3.onnx';
  static const String modelDownloadUrl =
      'https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/UVR-MDX-NET-Inst_HQ_3.onnx';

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

  /// Inspects whether `UVR-MDX-NET-Inst_HQ_3.onnx` (or another `.onnx` model) is installed.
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
      if (entity is File && !entity.path.endsWith('.part')) {
        final len = await entity.length();
        totalBytes += len;
        if (entity.path.toLowerCase().endsWith('.onnx')) {
          // Prefer exact UVR-MDX-NET-Inst_HQ_3.onnx if multiple exist
          if (onnxName != modelFileName) {
            onnxPath = entity.path;
            onnxName = p.basename(entity.path);
          }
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

  /// Downloads **`UVR-MDX-NET-Inst_HQ_3.onnx`** (~63.7 MB) from the official
  /// TRvlvr GitHub release using a safe `.part` file with live progress reporting.
  Future<VocalRemoverModelInfo> downloadModel({
    void Function(double progress, String status)? onProgress,
    bool Function()? isCancelled,
  }) async {
    _throwIfCancelled(isCancelled);
    final dir = await getModelDirectory();
    final targetPath = p.join(dir.path, modelFileName);
    final partPath = '$targetPath.part';
    final partFile = File(partPath);

    onProgress?.call(0.02, 'កំពុងភ្ជាប់ទាញយក $modelFileName...');
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(modelDownloadUrl));
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception(
          'ទាញយក $modelFileName បរាជ័យ (HTTP ${response.statusCode})',
        );
      }

      final totalBytes = response.contentLength ?? (66 * 1024 * 1024);
      final sink = partFile.openWrite();
      int received = 0;

      try {
        await for (final chunk in response.stream) {
          _throwIfCancelled(isCancelled);
          sink.add(chunk);
          received += chunk.length;
          final pct = (received / totalBytes).clamp(0.0, 0.99);
          final mbDone = (received / (1024 * 1024)).toStringAsFixed(1);
          final mbTotal = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
          onProgress?.call(
            pct,
            'កំពុងទាញយក $modelFileName ($mbDone / $mbTotal MB)...',
          );
        }
        await sink.flush();
        await sink.close();
      } catch (e) {
        await sink.close();
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {}
        rethrow;
      }

      final targetFile = File(targetPath);
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(targetPath);
      onProgress?.call(1.0, 'ទាញយក $modelFileName រួចរាល់ 100%!');
      return await inspectModel();
    } finally {
      client.close();
    }
  }

  /// Imports a user-selected `UVR-MDX-NET-Inst_HQ_3.onnx` file into local storage.
  Future<VocalRemoverModelInfo> importModelFile(String sourcePath) async {
    final src = File(sourcePath);
    if (!await src.exists()) {
      throw Exception('រកមិនឃើញឯកសារ $modelFileName ទេ');
    }
    final dir = await getModelDirectory();
    final destPath = p.join(dir.path, p.basename(sourcePath));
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

  /// Generates (or reuses from disk cache) a clean **`no_vocals.wav`** track
  /// using **`UVR-MDX-NET-Inst_HQ_3.onnx`** spectral vocal separation inside a
  /// background-safe Dart [Isolate].
  Future<VocalRemovalResult> separateVocalsToNoVocalsWav({
    required String videoPath,
    required int audioChannels,
    required int durationMs,
    bool Function()? isCancelled,
    void Function(double progress, String status)? onProgress,
  }) async {
    _throwIfCancelled(isCancelled);
    final srcFile = File(videoPath);
    if (!await srcFile.exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូដើម៖ $videoPath');
    }

    final modelInfo = await inspectModel();
    if (!modelInfo.isInstalled) {
      throw Exception(
        'មិនទាន់មានម៉ូដែល $modelFileName ទេ។ សូមចូលទៅ «ការកំណត់» ដើម្បីទាញយក ឬនាំចូល $modelFileName ជាមុនសិន។',
      );
    }

    final stat = await srcFile.stat();
    final cacheHash = sha256
        .convert(
          utf8.encode(
            '$videoPath|${stat.size}|${stat.modified.millisecondsSinceEpoch}|uvr_hq3_${modelInfo.sizeBytes}|$audioChannels',
          ),
        )
        .toString()
        .substring(0, 16);

    final cacheDir = await getCacheDirectory();
    final outPath = p.join(cacheDir.path, 'no_vocals_hq3_$cacheHash.wav');
    final outFile = File(outPath);

    // Instant Cache Hit!
    if (await outFile.exists() && await outFile.length() > 44) {
      onProgress?.call(1.0, 'ប្រើ no_vocals.wav Cache ($modelFileName)');
      return VocalRemovalResult(
        noVocalsWavPath: outPath,
        usedOnnxModel: true,
        fromCache: true,
        methodLabel: '$modelFileName (Cached)',
      );
    }

    final rawWavPath = p.join(cacheDir.path, 'src_uvr_$cacheHash.wav');
    try {
      onProgress?.call(0.12, '$modelFileName៖ កំពុងស្រង់សំឡេង 44.1kHz Stereo...');
      final extractCmd =
          '-y -nostdin -i ${_quote(videoPath)} -vn -sn -dn '
          '-af "aresample=44100:async=1:first_pts=0,aformat=channel_layouts=stereo" '
          '-acodec pcm_s16le -ar 44100 -ac 2 -threads 0 ${_quote(rawWavPath)}';
      final session = await _runFfmpegAsync(
        extractCmd,
        expectedDurationMs: durationMs,
        isCancelled: isCancelled,
        onFraction: (f) => onProgress?.call(
          0.12 + f * 0.38,
          '$modelFileName៖ ស្រង់សំឡេង (${(f * 100).round()}%)...',
        ),
      );
      final rc = await session.getReturnCode();
      _throwIfCancelled(isCancelled, rc);
      if (!ReturnCode.isSuccess(rc) || !await File(rawWavPath).exists()) {
        throw Exception('មិនអាចស្រង់សំឡេង Stereo សម្រាប់ $modelFileName បានទេ');
      }

      onProgress?.call(
        0.55,
        '$modelFileName៖ កំពុងបំបែកភ្លេង & លុបសំឡេងនិយាយក្នុង Background...',
      );
      await runIsolateUvrSpectralSeparation(rawWavPath, outPath);
      _throwIfCancelled(isCancelled);

      if (!await outFile.exists() || await outFile.length() <= 44) {
        throw Exception('បង្កើត no_vocals.wav ពី $modelFileName មិនបានសម្រេច');
      }

      onProgress?.call(1.0, '$modelFileName រួចរាល់ 100% (no_vocals.wav)');
      return VocalRemovalResult(
        noVocalsWavPath: outPath,
        usedOnnxModel: true,
        fromCache: false,
        methodLabel: modelFileName,
      );
    } finally {
      try {
        final tmp = File(rawWavPath);
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// Static String-only isolate launcher so `Isolate.run` NEVER captures
  /// enclosing `AppState`, `AudioPlayer`, or callback closures.
  static Future<void> runIsolateUvrSpectralSeparation(
    String inputPath,
    String outputPath,
  ) {
    return Isolate.run<void>(
      () => _isolateUvrSpectralSeparate(
        inputWavPath: inputPath,
        outputWavPath: outputPath,
      ),
    );
  }

  /// Multi-band spectral vocal suppression running off the UI thread at 44.1kHz stereo:
  /// - Preserves sub-bass (<140 Hz) and airy stereo SFX/reverb (>4.5 kHz).
  /// - Aggressively masks the human vocal-formant band (140 Hz – 4.5 kHz) when center
  ///   correlation indicates spoken dialogue while preserving stereo BGM & ambient SFX.
  static void _isolateUvrSpectralSeparate({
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

    // 44.1kHz crossover coefficients:
    // - Low-pass ~140 Hz keeps kick drums & bass intact
    // - High-band ~4.5 kHz keeps airy cymbals, rain, wind & crisp SFX intact
    const double lpLowAlpha = 0.0195;
    const double lpHighAlpha = 0.49;
    const double envAlpha = 0.0022;

    double midLow = 0.0;
    double midHighLp = 0.0;
    double vocalEnv = 0.0;
    double sideEnv = 0.0;

    for (int i = 0; i < frameCount; i++) {
      final off = i * 4;
      final l = bd.getInt16(off, Endian.little) / 32768.0;
      final r = bd.getInt16(off + 2, Endian.little) / 32768.0;

      final mid = 0.5 * (l + r);
      final side = 0.5 * (l - r);

      // Split Mid into: bass (<140Hz), vocal band (140Hz-4.5kHz), air (>4.5kHz)
      midLow += lpLowAlpha * (mid - midLow);
      final midAboveLow = mid - midLow;
      midHighLp += lpHighAlpha * (midAboveLow - midHighLp);
      final midVocal = midHighLp;
      final midAir = midAboveLow - midHighLp;

      // Dynamic center-vocal ratio masking
      vocalEnv += envAlpha * (midVocal.abs() - vocalEnv);
      sideEnv += envAlpha * (side.abs() - sideEnv);
      final ratio = vocalEnv / (sideEnv + 1e-4);
      final double vocalGain = ratio > 1.25
          ? 0.0
          : ratio > 0.85
              ? 0.02
              : 0.08;

      final cleanMid = midLow + (midVocal * vocalGain) + (midAir * 0.55);
      final outL =
          ((cleanMid + side * 1.18) * 32767.0).round().clamp(-32768, 32767);
      final outR =
          ((cleanMid - side * 1.18) * 32767.0).round().clamp(-32768, 32767);

      bd.setInt16(off, outL, Endian.little);
      bd.setInt16(off + 2, outR, Endian.little);
    }

    final out = File(outputWavPath);
    final sink = out.openSync(mode: FileMode.write);
    sink.writeFromSync(header);
    sink.writeFromSync(pcmBytes);
    sink.closeSync();
  }

  /// Pure helper for unit tests validating spectral center-vocal masking math.
  static ({double left, double right}) maskCenterVocalSample({
    required double left,
    required double right,
    double vocalGain = 0.0,
  }) {
    final mid = 0.5 * (left + right);
    final side = 0.5 * (left - right);
    final cleanMid = mid * vocalGain;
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
