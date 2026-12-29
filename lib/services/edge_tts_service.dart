import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/srt_segment.dart';

/// High-speed Parallel Microsoft Edge TTS client for Khmer voices
/// (`km-KH-PisethNeural` & `km-KH-SreymomNeural`) with:
/// - **4–6 parallel workers** (configurable, default 5)
/// - **SHA-256 disk caching** so identical phrases are never re-synthesized
/// - **Pitch-preserving SSML rate control** (`<prosody rate="+XX%" pitch="+0Hz">`)
class EdgeTtsService {
  static const String _trustedClientToken = '6A5AA1D4EAFF4E9FB37E23D68491D6F4';
  static const String _chromiumFullVersion = '130.0.2849.68';
  static const String _secMsGecVersion = '1-$_chromiumFullVersion';

  /// Generates the SHA-256 cache key for a given (voice, speed, text) tuple.
  static String buildCacheKey({
    required String voiceId,
    required double speed,
    required String text,
  }) {
    final normalizedSpeed = speed.clamp(1.0, 2.0).toStringAsFixed(2);
    final payload = '$voiceId|$normalizedSpeed|${text.trim()}';
    return sha256.convert(utf8.encode(payload)).toString();
  }

  /// Converts a speed multiplier (1.0x–2.0x) into Edge TTS SSML percentage
  /// (e.g., `1.25` → `"+25%"`) while preserving vocal pitch.
  static String formatSsmlRate(double speed) {
    final pct = ((speed.clamp(0.5, 2.0) - 1.0) * 100).round();
    return pct >= 0 ? '+$pct%' : '$pct%';
  }

  /// Synthesizes a single phrase to an MP3 file, returning immediately from
  /// SHA-256 disk cache if previously generated.
  Future<String> synthesizePhrase({
    required String text,
    required String voiceOptionId,
    double speed = 1.0,
    int maxRetries = 2,
  }) async {
    final cleanedText = text.trim();
    if (cleanedText.isEmpty) {
      throw Exception('អត្ថបទសម្រាប់បង្កើតសំឡេងទទេ');
    }

    final cacheDir = await _getCacheDirectory();
    final cacheKey = buildCacheKey(
      voiceId: voiceOptionId,
      speed: speed,
      text: cleanedText,
    );
    final cachedFile = File(p.join(cacheDir.path, '$cacheKey.mp3'));

    // Cache hit check!
    if (await cachedFile.exists() && await cachedFile.length() > 512) {
      return cachedFile.path;
    }

    final parsedVoice = _parseVoiceOption(voiceOptionId);
    final rateStr = formatSsmlRate(speed);

    Exception? lastError;
    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      try {
        final audioBytes = await _synthesizeViaEdgeWebSocket(
          text: cleanedText,
          voiceName: parsedVoice.voiceName,
          rate: rateStr,
          pitch: parsedVoice.pitch,
        );
        if (audioBytes.length < 256) {
          throw Exception('ទទួលបានទិន្នន័យសំឡេងតូចពេកពី Edge TTS');
        }
        await cachedFile.writeAsBytes(audioBytes, flush: true);
        return cachedFile.path;
      } catch (e) {
        lastError = Exception(e.toString());
        if (attempt < maxRetries) {
          await Future<void>.delayed(Duration(milliseconds: 350 * (attempt + 1)));
        }
      }
    }

    throw lastError ?? Exception('Edge TTS បរាជ័យ');
  }

  /// Synthesizes all [segments] in parallel using a bounded worker pool
  /// (`concurrency` clamped to 4–6) with SHA-256 caching.
  Future<List<SrtSegment>> synthesizeBatchParallel({
    required List<SrtSegment> segments,
    required String maleVoice,
    required String femaleVoice,
    int concurrency = 5,
    bool Function()? isCancelled,
    void Function(int completed, int total, SrtSegment updated)? onSegmentDone,
  }) async {
    if (segments.isEmpty) return [];

    final workerCount = concurrency.clamp(4, 6);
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
        try {
          final mp3Path = await synthesizePhrase(
            text: text,
            voiceOptionId: voiceId,
            speed: seg.speed,
          );
          final updated = seg.copyWith(
            ttsAudioPath: mp3Path,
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

  /// Computes total disk usage of the TTS cache in bytes.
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

  Future<Uint8List> _synthesizeViaEdgeWebSocket({
    required String text,
    required String voiceName,
    required String rate,
    required String pitch,
  }) async {
    final connectionId = _generateHexId(32);
    final secMsGec = _generateSecMsGec();
    final wsUrl =
        'wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1'
        '?TrustedClientToken=$_trustedClientToken'
        '&Sec-MS-GEC=$secMsGec'
        '&Sec-MS-GEC-Version=$_secMsGecVersion'
        '&ConnectionId=$connectionId';

    final socket = await WebSocket.connect(
      wsUrl,
      headers: {
        'Pragma': 'no-cache',
        'Cache-Control': 'no-cache',
        'Origin': 'chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold',
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/$_chromiumFullVersion Safari/537.36 '
            'Edg/$_chromiumFullVersion',
      },
    ).timeout(const Duration(seconds: 20));

    final audioBuilder = BytesBuilder(copy: false);
    final completer = Completer<Uint8List>();
    final requestId = _generateHexId(32);
    final timestamp = DateTime.now().toUtc().toIso8601String();

    final subscription = socket.listen(
      (dynamic message) {
        if (message is String) {
          if (message.contains('Path:turn.end')) {
            if (!completer.isCompleted) {
              completer.complete(audioBuilder.takeBytes());
            }
          }
        } else if (message is List<int>) {
          final bytes = Uint8List.fromList(message);
          if (bytes.length < 2) return;
          final headerLen = (bytes[0] << 8) | bytes[1];
          final dataStart = 2 + headerLen;
          if (dataStart < bytes.length) {
            final headerText = utf8.decode(
              bytes.sublist(2, dataStart),
              allowMalformed: true,
            );
            if (headerText.contains('Path:audio')) {
              audioBuilder.add(bytes.sublist(dataStart));
            }
          }
        }
      },
      onError: (Object err) {
        if (!completer.isCompleted) {
          completer.completeError(err);
        }
      },
      onDone: () {
        if (!completer.isCompleted) {
          final data = audioBuilder.takeBytes();
          if (data.isNotEmpty) {
            completer.complete(data);
          } else {
            completer.completeError(
              Exception('Edge TTS WebSocket closed before audio arrived'),
            );
          }
        }
      },
    );

    try {
      // 1. Speech config frame
      final configPayload = jsonEncode({
        'context': {
          'synthesis': {
            'audio': {
              'metadataoptions': {
                'sentenceBoundaryEnabled': 'false',
                'wordBoundaryEnabled': 'false',
              },
              'outputFormat': 'audio-24khz-48kbitrate-mono-mp3',
            },
          },
        },
      });
      socket.add(
        'X-Timestamp:$timestamp\r\n'
        'Content-Type:application/json; charset=utf-8\r\n'
        'Path:speech.config\r\n\r\n'
        '$configPayload',
      );

      // 2. SSML synthesis frame (rate changes preserve pitch by default)
      final escapedText = _escapeXml(text);
      final ssml =
          "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='km-KH'>"
          "<voice name='$voiceName'>"
          "<prosody pitch='$pitch' rate='$rate' volume='+0%'>$escapedText</prosody>"
          '</voice></speak>';

      socket.add(
        'X-RequestId:$requestId\r\n'
        'Content-Type:application/ssml+xml\r\n'
        'X-Timestamp:${timestamp}Z\r\n'
        'Path:ssml\r\n\r\n'
        '$ssml',
      );

      return await completer.future.timeout(const Duration(seconds: 25));
    } finally {
      await subscription.cancel();
      await socket.close();
    }
  }

  /// Computes Microsoft's `Sec-MS-GEC` SHA-256 timestamp token required by Edge TTS.
  static String _generateSecMsGec() {
    const double winEpochOffsetSeconds = 11644473600.0;
    double ticks =
        (DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0) +
            winEpochOffsetSeconds;
    // Round down to nearest 5 minutes (300s) and convert to 100-nanosecond intervals.
    ticks -= ticks % 300;
    final int ticks100ns = (ticks * 1e7).round();
    final strToHash = '$ticks100ns$_trustedClientToken';
    return sha256.convert(utf8.encode(strToHash)).toString().toUpperCase();
  }

  static ({String voiceName, String pitch}) _parseVoiceOption(String optionId) {
    if (optionId.contains('#deep')) {
      return (voiceName: optionId.split('#').first, pitch: '-4Hz');
    }
    if (optionId.contains('#bright')) {
      return (voiceName: optionId.split('#').first, pitch: '+4Hz');
    }
    return (voiceName: optionId.split('#').first, pitch: '+0Hz');
  }

  static String _escapeXml(String input) {
    return input
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  static String _generateHexId(int length) {
    final rng = math.Random.secure();
    const chars = '0123456789abcdef';
    return List.generate(length, (_) => chars[rng.nextInt(16)]).join();
  }
}
