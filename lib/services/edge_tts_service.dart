import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_edge_tts/flutter_edge_tts.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/gemini_key.dart';
import '../models/srt_segment.dart';
import 'gemini_service.dart';

/// Authentic Microsoft Edge Neural TTS Service (`km-KH-PisethNeural` for Male &
/// `km-KH-SreymomNeural` for Female) powered by `flutter_edge_tts` (Sec-MS-GEC v2).
///
/// Features:
/// - Real Microsoft Edge Khmer Neural voices (`km-KH-PisethNeural`, `km-KH-SreymomNeural`)
/// - Native SSML pitch-preserving speed control (`+0%` to `+100%`) & optional pitch variants
/// - Pure-Dart MPEG MP3 frame duration measurement (`ttsDurationMs`) for exact Live Preview & Export sync
/// - SHA-256 disk caching (`edge_v3|...`) so identical phrases are never synthesized twice
/// - Smart concurrency (2–3 parallel workers) with 2x automatic retry + backoff
class EdgeTtsService {
  static const String defaultMaleVoice = 'km-KH-PisethNeural';
  static const String defaultFemaleVoice = 'km-KH-SreymomNeural';

  /// Parses MPEG Layer III frame headers in pure Dart (< 0.1ms, zero FFprobe
  /// overhead!) to compute exact MP3 audio duration in milliseconds. Falls back
  /// cleanly to Edge TTS's 48kbps CBR byte rate (`6000 bytes/sec`) if needed.
  static int measureMp3DurationMs(Uint8List bytes) {
    if (bytes.length < 16) return 0;

    int pos = 0;
    // Skip optional ID3v2 tag header at start of file.
    if (bytes.length >= 10 &&
        bytes[0] == 0x49 && // I
        bytes[1] == 0x44 && // D
        bytes[2] == 0x33) {
      // 3
      final tagSize = ((bytes[6] & 0x7F) << 21) |
          ((bytes[7] & 0x7F) << 14) |
          ((bytes[8] & 0x7F) << 7) |
          (bytes[9] & 0x7F);
      pos = 10 + tagSize;
    }

    const v1Bitrates = [
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
    ];
    const v2Bitrates = [
      0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0,
    ];
    const v1Rates = [44100, 48000, 32000, 0];
    const v2Rates = [22050, 24000, 16000, 0];
    const v25Rates = [11025, 12000, 8000, 0];

    double totalSec = 0.0;
    int frames = 0;

    while (pos + 4 <= bytes.length) {
      if (bytes[pos] != 0xFF || (bytes[pos + 1] & 0xE0) != 0xE0) {
        pos++;
        continue;
      }
      final b1 = bytes[pos + 1];
      final b2 = bytes[pos + 2];

      final versionBits = (b1 >> 3) & 0x03; // 3=MPEG1, 2=MPEG2, 0=MPEG2.5
      final layerBits = (b1 >> 1) & 0x03; // 1=Layer III
      final bitrateIdx = (b2 >> 4) & 0x0F;
      final srIdx = (b2 >> 2) & 0x03;
      final padding = (b2 >> 1) & 0x01;

      if (versionBits == 1 || layerBits != 1 || bitrateIdx == 0 || bitrateIdx == 15 || srIdx == 3) {
        pos++;
        continue;
      }

      final int bitrateKbps =
          versionBits == 3 ? v1Bitrates[bitrateIdx] : v2Bitrates[bitrateIdx];
      final int sampleRate = versionBits == 3
          ? v1Rates[srIdx]
          : (versionBits == 2 ? v2Rates[srIdx] : v25Rates[srIdx]);
      if (bitrateKbps <= 0 || sampleRate <= 0) {
        pos++;
        continue;
      }

      final int samplesPerFrame = versionBits == 3 ? 1152 : 576;
      final int coef = versionBits == 3 ? 144 : 72;
      final int frameLen = ((coef * bitrateKbps * 1000) ~/ sampleRate) + padding;
      if (frameLen < 4 || pos + frameLen > bytes.length) {
        break;
      }

      totalSec += samplesPerFrame / sampleRate;
      frames++;
      pos += frameLen;
    }

    if (frames > 0 && totalSec > 0.05) {
      return (totalSec * 1000).round();
    }
    // Fallback to Edge TTS 48kbps CBR byte rate (6,000 bytes/sec).
    return ((bytes.length / 6000.0) * 1000).round();
  }

  /// Measures an MP3 file's duration in milliseconds using pure Dart.
  static int? measureMp3FileDurationMs(String? filePath) {
    if (filePath == null || filePath.isEmpty) return null;
    try {
      final f = File(filePath);
      if (!f.existsSync()) return null;
      final bytes = f.readAsBytesSync();
      final ms = measureMp3DurationMs(bytes);
      return ms > 0 ? ms : null;
    } catch (_) {
      return null;
    }
  }

  /// Parses a Khmer voice option ID (e.g. `km-KH-PisethNeural#deep`) into
  /// its real Microsoft Edge Neural voice name and SSML pitch offset.
  static ({String voiceName, String pitch}) resolveVoiceAndPitch(
    String voiceOptionId,
  ) {
    final trimmed = voiceOptionId.trim();
    if (trimmed.isEmpty) {
      return (voiceName: defaultMaleVoice, pitch: '+0Hz');
    }
    final parts = trimmed.split('#');
    final baseName = parts.first.trim();
    final variant = parts.length > 1 ? parts[1].trim().toLowerCase() : '';

    final String voiceName;
    if (baseName.toLowerCase().contains('sreymom') ||
        baseName.toLowerCase().contains('female')) {
      voiceName = defaultFemaleVoice;
    } else if (baseName.toLowerCase().contains('piseth') ||
        baseName.toLowerCase().contains('male')) {
      voiceName = defaultMaleVoice;
    } else {
      voiceName = baseName;
    }

    final String pitch;
    switch (variant) {
      case 'deep':
        pitch = '-4Hz';
        break;
      case 'bright':
        pitch = '+4Hz';
        break;
      default:
        pitch = '+0Hz';
    }
    return (voiceName: voiceName, pitch: pitch);
  }

  /// Generates the SHA-256 disk cache key for a given `(voice, speed, text)` tuple.
  /// Uses the `edge_v3` namespace so authentic Microsoft Edge TTS MP3 files are
  /// cleanly separated from any legacy cache files.
  static String buildCacheKey({
    required String voiceId,
    required double speed,
    required String text,
  }) {
    final resolved = resolveVoiceAndPitch(voiceId);
    final normalizedSpeed = speed.clamp(0.5, 2.0).toStringAsFixed(2);
    final payload =
        'edge_v3|${resolved.voiceName}|${resolved.pitch}|$normalizedSpeed|${text.trim()}';
    return sha256.convert(utf8.encode(payload)).toString();
  }

  /// Converts a speed multiplier (0.5x–2.0x) into Edge TTS SSML `rate` percentage
  /// (e.g. `1.0` -> `+0%`, `1.3` -> `+30%`). Edge TTS preserves vocal pitch natively.
  static String formatSsmlRate(double speed) {
    final pct = ((speed.clamp(0.5, 2.0) - 1.0) * 100).round();
    return pct >= 0 ? '+$pct%' : '$pct%';
  }

  /// Synthesizes a single Khmer phrase using authentic Microsoft Edge TTS
  /// (`km-KH-PisethNeural` or `km-KH-SreymomNeural`) and returns the `.mp3` path.
  Future<String> synthesizePhrase({
    required String text,
    required String voiceOptionId,
    double speed = 1.0,
    int maxRetries = 2,
    List<GeminiApiKey> geminiKeys = const [],
    bool autoSwitchKey = true,
    KeysUpdatedCallback? onKeysUpdated,
  }) async {
    final cleanedText = text.trim();
    if (cleanedText.isEmpty) {
      throw Exception('អត្ថបទសម្រាប់បង្កើតសំឡេងទទេ');
    }

    final resolved = resolveVoiceAndPitch(voiceOptionId);
    final cacheDir = await _getCacheDirectory();
    final cacheKey = buildCacheKey(
      voiceId: voiceOptionId,
      speed: speed,
      text: cleanedText,
    );

    final cachedMp3 = File(p.join(cacheDir.path, '$cacheKey.mp3'));
    if (await cachedMp3.exists() && await cachedMp3.length() > 512) {
      return cachedMp3.path;
    }

    final rate = formatSsmlRate(speed);
    Object? lastError;

    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      final client = FlutterEdgeTts(
        voice: resolved.voiceName,
        voiceLocale: 'km-KH',
        outputFormat: EdgeTtsOutputFormat.audio24Khz48KbitrateMonoMp3,
        connectionTimeout: const Duration(seconds: 25),
      );
      try {
        final result = await client
            .synthesize(
              cleanedText,
              prosody: EdgeTtsProsody(
                rate: rate,
                pitch: resolved.pitch,
                volume: '+0%',
              ),
            )
            .timeout(const Duration(seconds: 30));

        if (result.audioBytes.length < 256) {
          throw Exception('Edge TTS ត្រឡប់ទិន្នន័យសំឡេងតូចពេក');
        }

        await cachedMp3.writeAsBytes(result.audioBytes, flush: true);
        return cachedMp3.path;
      } catch (e) {
        lastError = e;
        if (attempt < maxRetries) {
          // Gentle backoff before retry (1.2s, 2.4s) to avoid Edge rate-limiting.
          await Future<void>.delayed(
            Duration(milliseconds: 1200 * (attempt + 1)),
          );
        }
      } finally {
        try {
          await client.close();
        } catch (_) {}
      }
    }

    throw Exception(
      'Edge TTS (${resolved.voiceName}) បរាជ័យ៖ '
      '${lastError.toString().replaceFirst('Exception: ', '')}',
    );
  }

  /// Synthesizes all pending [segments] in parallel (2–3 concurrent workers),
  /// skipping segments whose authentic `edge_v3` cache file already exists,
  /// and records exact [SrtSegment.ttsDurationMs] for millisecond-locked sync.
  Future<List<SrtSegment>> synthesizeBatchParallel({
    required List<SrtSegment> segments,
    required String maleVoice,
    required String femaleVoice,
    int concurrency = 3,
    List<GeminiApiKey> geminiKeys = const [],
    bool autoSwitchKey = true,
    KeysUpdatedCallback? onKeysUpdated,
    bool Function()? isCancelled,
    void Function(int completed, int total, SrtSegment updated)? onSegmentDone,
  }) async {
    if (segments.isEmpty) return [];

    final workerCount = concurrency.clamp(1, 3);
    final results = List<SrtSegment>.from(segments);
    int nextIndex = 0;
    int completedCount = 0;

    Future<void> runWorker() async {
      while (true) {
        if (isCancelled?.call() == true) return;
        if (nextIndex >= results.length) return;
        final currentIdx = nextIndex++;
        final seg = results[currentIdx];
        final text = seg.displayText.trim();

        if (text.isEmpty) {
          completedCount++;
          onSegmentDone?.call(completedCount, results.length, seg);
          continue;
        }

        final voiceId =
            seg.gender == SpeakerGender.female ? femaleVoice : maleVoice;
        final expectedKey = buildCacheKey(
          voiceId: voiceId,
          speed: seg.speed,
          text: text,
        );

        // Checkpoint resume: skip ONLY if the segment already points to a valid
        // authentic Edge TTS (`edge_v3`) audio file matching current text/voice/speed!
        if (seg.ttsAudioPath != null &&
            seg.ttsAudioPath!.isNotEmpty &&
            p.basenameWithoutExtension(seg.ttsAudioPath!) == expectedKey &&
            File(seg.ttsAudioPath!).existsSync() &&
            File(seg.ttsAudioPath!).lengthSync() > 512) {
          final durMs = seg.ttsDurationMs ?? measureMp3FileDurationMs(seg.ttsAudioPath);
          final refreshed = durMs != null && durMs != seg.ttsDurationMs
              ? seg.copyWith(ttsDurationMs: durMs)
              : seg;
          results[currentIdx] = refreshed;
          completedCount++;
          onSegmentDone?.call(completedCount, results.length, refreshed);
          continue;
        }

        try {
          final audioPath = await synthesizePhrase(
            text: text,
            voiceOptionId: voiceId,
            speed: seg.speed,
            maxRetries: 2,
          );
          final durMs = measureMp3FileDurationMs(audioPath);
          final updated = seg.copyWith(
            ttsAudioPath: audioPath,
            ttsDurationMs: durMs,
            isGeneratingTts: false,
            clearError: true,
          );
          results[currentIdx] = updated;
          completedCount++;
          onSegmentDone?.call(completedCount, results.length, updated);
        } catch (e) {
          final updated = seg.copyWith(
            isGeneratingTts: false,
            errorMessage: e.toString().replaceFirst('Exception: ', ''),
          );
          results[currentIdx] = updated;
          completedCount++;
          onSegmentDone?.call(completedCount, results.length, updated);
        }
      }
    }

    final workers = List.generate(
      math.min(workerCount, results.length),
      (_) => runWorker(),
    );
    await Future.wait(workers);
    return results;
  }

  /// Clears cached Edge TTS MP3 files and returns number of deleted files.
  Future<int> clearCache() async {
    final dir = await _getCacheDirectory();
    if (!await dir.exists()) return 0;
    int removed = 0;
    await for (final entity in dir.list()) {
      if (entity is File) {
        await entity.delete();
        removed++;
      }
    }
    return removed;
  }

  /// Computes total disk usage of the Edge TTS cache in bytes.
  Future<int> getCacheSizeBytes() async {
    final dir = await _getCacheDirectory();
    if (!await dir.exists()) return 0;
    int total = 0;
    await for (final entity in dir.list()) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  Future<Directory> _getCacheDirectory() async {
    final cacheBase = await getTemporaryDirectory();
    final dir = Directory(p.join(cacheBase.path, 'khmerdub_tts_cache'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }
}
