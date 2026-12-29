import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/srt_segment.dart';

/// High-reliability Microsoft Edge TTS client for Khmer voices
/// (`km-KH-PisethNeural` & `km-KH-SreymomNeural`) with:
/// - Clean WebSocket URL without invalid `:0` port
/// - Current Edge `Sec-MS-GEC-Version` (`1-143.0.3650.75`) & exact Windows FILETIME SHA-256 `Sec-MS-GEC`
/// - Full Edge browser headers (`Origin`, `User-Agent`, `Accept-Encoding`, `Accept-Language`, `Pragma`, `Cache-Control`)
/// - Persistent keep-alive WebSocket channels reused across multiple phrases per worker
/// - Smart concurrency (2–3 parallel channels) with backoff retry on HTTP 403/429
/// - SHA-256 disk caching so identical phrases return instantaneously
class EdgeTtsService {
  static const String trustedClientToken = '6A5AA1D4EAFF4E9FB37E23D68491D6F4';
  static const String chromiumFullVersion = '143.0.3650.75';
  static const String secMsGecVersion = '1-$chromiumFullVersion';
  static const String _wsBaseUrl =
      'wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1';

  /// Builds the exact Edge TTS WebSocket URI with NO invalid `:0` port.
  static Uri buildWebSocketUri({
    String? connectionId,
    DateTime? nowUtc,
  }) {
    final connId = connectionId ?? _generateHexId(32);
    final secMsGec = generateSecMsGec(nowUtc: nowUtc);
    final base = Uri.parse(_wsBaseUrl);
    return Uri(
      scheme: base.scheme,
      host: base.host,
      path: base.path,
      queryParameters: <String, String>{
        'TrustedClientToken': trustedClientToken,
        'Sec-MS-GEC': secMsGec,
        'Sec-MS-GEC-Version': secMsGecVersion,
        'ConnectionId': connId,
      },
    );
  }

  /// Full Edge-like headers required to avoid HTTP 403 rejection.
  static Map<String, dynamic> buildRequestHeaders() => <String, dynamic>{
        'Pragma': 'no-cache',
        'Cache-Control': 'no-cache',
        'Origin': 'chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold',
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/$chromiumFullVersion Safari/537.36 '
            'Edg/$chromiumFullVersion',
        'Accept-Encoding': 'gzip, deflate, br',
        'Accept-Language': 'en-US,en;q=0.9',
      };

  /// Computes Microsoft's `Sec-MS-GEC` token using exact integer Windows FILETIME
  /// rounded down to 5-minute intervals + `TrustedClientToken`, hashed with uppercase SHA-256.
  static String generateSecMsGec({DateTime? nowUtc}) {
    const int winEpochOffsetSeconds = 11644473600;
    final utc = (nowUtc ?? DateTime.now().toUtc());
    final int unixSeconds = utc.millisecondsSinceEpoch ~/ 1000;
    int ticksSeconds = unixSeconds + winEpochOffsetSeconds;
    ticksSeconds -= ticksSeconds % 300; // Round down to nearest 5 minutes
    final int ticks100ns = ticksSeconds * 10000000;
    final strToHash = '$ticks100ns$trustedClientToken';
    return sha256.convert(utf8.encode(strToHash)).toString().toUpperCase();
  }

  /// Generates the SHA-256 disk cache key for a given `(voice, speed, text)` tuple.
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
  /// SHA-256 disk cache if previously generated. Retries up to 2 times with
  /// backoff on 403/429 or transient socket failures.
  Future<String> synthesizePhrase({
    required String text,
    required String voiceOptionId,
    double speed = 1.0,
    int maxRetries = 2,
  }) {
    return _synthesizePhraseInternal(
      text: text,
      voiceOptionId: voiceOptionId,
      speed: speed,
      maxRetries: maxRetries,
    );
  }

  Future<String> _synthesizePhraseInternal({
    required String text,
    required String voiceOptionId,
    double speed = 1.0,
    int maxRetries = 2,
    _PersistentEdgeChannel? channel,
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

    final ownChannel = channel == null;
    final activeChannel = channel ?? _PersistentEdgeChannel();

    Exception? lastError;
    try {
      for (int attempt = 0; attempt <= maxRetries; attempt++) {
        try {
          final audioBytes = await activeChannel.synthesize(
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
          // Reset keep-alive channel on error so next attempt gets fresh Sec-MS-GEC + socket.
          await activeChannel.reset();
          if (attempt < maxRetries) {
            final msg = e.toString();
            final isRateOrAuth =
                msg.contains('403') || msg.contains('429') || msg.contains('Handshake');
            final backoffMs = isRateOrAuth
                ? 1600 * (attempt + 1)
                : 1200 * (attempt + 1);
            await Future<void>.delayed(Duration(milliseconds: backoffMs));
          }
        }
      }
      throw lastError ?? Exception('Edge TTS បរាជ័យ');
    } finally {
      if (ownChannel) {
        await activeChannel.close();
      }
    }
  }

  /// Synthesizes all pending [segments] using a persistent keep-alive WebSocket
  /// worker pool (smart concurrency **2–3 parallel channels**, default 3).
  ///
  /// Segments that already have a valid cached/existing `ttsAudioPath` are
  /// skipped automatically (supports instant checkpoint resume!).
  Future<List<SrtSegment>> synthesizeBatchParallel({
    required List<SrtSegment> segments,
    required String maleVoice,
    required String femaleVoice,
    int concurrency = 3,
    bool Function()? isCancelled,
    void Function(int completed, int total, SrtSegment updated)? onSegmentDone,
  }) async {
    if (segments.isEmpty) return [];

    // Keep smart concurrency in [2, 3] so Microsoft Edge never rate-limits / 403s.
    final workerCount = concurrency.clamp(2, 3);
    final results = List<SrtSegment>.from(segments);
    int nextIndex = 0;
    int completedCount = 0;

    Future<void> runWorker() async {
      final channel = _PersistentEdgeChannel();
      try {
        while (true) {
          if (isCancelled?.call() == true) return;
          if (nextIndex >= results.length) return;
          final currentIdx = nextIndex++;
          final seg = results[currentIdx];
          final text = seg.displayText.trim();

          // Checkpoint resume: skip already-synthesized lines whose file still exists!
          if (seg.ttsAudioPath != null &&
              seg.ttsAudioPath!.isNotEmpty &&
              File(seg.ttsAudioPath!).existsSync() &&
              File(seg.ttsAudioPath!).lengthSync() > 512) {
            completedCount++;
            onSegmentDone?.call(completedCount, results.length, seg);
            continue;
          }

          if (text.isEmpty) {
            completedCount++;
            onSegmentDone?.call(completedCount, results.length, seg);
            continue;
          }

          final voiceId =
              seg.gender == SpeakerGender.female ? femaleVoice : maleVoice;
          try {
            final mp3Path = await _synthesizePhraseInternal(
              text: text,
              voiceOptionId: voiceId,
              speed: seg.speed,
              maxRetries: 2,
              channel: channel,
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
      } finally {
        await channel.close();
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

/// Reusable keep-alive WebSocket channel for Edge TTS.
///
/// Opens a single TLS WebSocket connection, configures `speech.config` once,
/// and serves multiple sequential SSML turns over the same connection to reduce
/// TLS handshake overhead and prevent 403/429 connection throttling.
class _PersistentEdgeChannel {
  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  DateTime? _connectedAt;
  int _turnsOnCurrentSocket = 0;

  Completer<Uint8List>? _activeCompleter;
  BytesBuilder? _activeAudio;

  Future<void> _ensureConnected() async {
    final stale = _connectedAt != null &&
        DateTime.now().difference(_connectedAt!) > const Duration(minutes: 3);
    final tooManyTurns = _turnsOnCurrentSocket >= 25;

    if (_socket != null &&
        _socket!.readyState == WebSocket.open &&
        !stale &&
        !tooManyTurns) {
      return;
    }

    await reset();

    final uri = EdgeTtsService.buildWebSocketUri();
    final ws = await WebSocket.connect(
      uri.toString(),
      headers: EdgeTtsService.buildRequestHeaders(),
    ).timeout(const Duration(seconds: 20));
    ws.pingInterval = const Duration(seconds: 20);

    _socket = ws;
    _connectedAt = DateTime.now();
    _turnsOnCurrentSocket = 0;

    _subscription = ws.listen(
      (dynamic message) {
        final completer = _activeCompleter;
        if (completer == null || completer.isCompleted) return;

        if (message is String) {
          if (message.contains('Path:turn.end')) {
            final bytes = _activeAudio?.takeBytes() ?? Uint8List(0);
            _activeCompleter = null;
            _activeAudio = null;
            completer.complete(bytes);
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
              _activeAudio?.add(bytes.sublist(dataStart));
            }
          }
        }
      },
      onError: (Object err) {
        final completer = _activeCompleter;
        _activeCompleter = null;
        _activeAudio = null;
        if (completer != null && !completer.isCompleted) {
          completer.completeError(err);
        }
      },
      onDone: () {
        final completer = _activeCompleter;
        final leftover = _activeAudio?.takeBytes() ?? Uint8List(0);
        _activeCompleter = null;
        _activeAudio = null;
        if (completer != null && !completer.isCompleted) {
          if (leftover.length > 256) {
            completer.complete(leftover);
          } else {
            completer.completeError(
              Exception('Edge TTS WebSocket closed before turn.end'),
            );
          }
        }
      },
    );

    // Send speech.config once per persistent connection.
    final timestamp = _formatEdgeTimestamp();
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
    ws.add(
      'X-Timestamp:$timestamp\r\n'
      'Content-Type:application/json; charset=utf-8\r\n'
      'Path:speech.config\r\n\r\n'
      '$configPayload',
    );
  }

  Future<Uint8List> synthesize({
    required String text,
    required String voiceName,
    required String rate,
    required String pitch,
  }) async {
    await _ensureConnected();

    final ws = _socket!;
    final requestId = EdgeTtsService._generateHexId(32);
    final timestamp = _formatEdgeTimestamp();
    final escapedText = EdgeTtsService._escapeXml(text);

    final completer = Completer<Uint8List>();
    _activeCompleter = completer;
    _activeAudio = BytesBuilder(copy: false);
    _turnsOnCurrentSocket++;

    final ssml =
        "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='km-KH'>"
        "<voice name='$voiceName'>"
        "<prosody pitch='$pitch' rate='$rate' volume='+0%'>$escapedText</prosody>"
        '</voice></speak>';

    ws.add(
      'X-RequestId:$requestId\r\n'
      'Content-Type:application/ssml+xml\r\n'
      'X-Timestamp:$timestamp\r\n'
      'Path:ssml\r\n\r\n'
      '$ssml',
    );

    return completer.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () {
        _activeCompleter = null;
        _activeAudio = null;
        throw TimeoutException('Edge TTS timeout');
      },
    );
  }

  Future<void> reset() async {
    final completer = _activeCompleter;
    _activeCompleter = null;
    _activeAudio = null;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(Exception('Edge TTS channel reset'));
    }
    try {
      await _subscription?.cancel();
    } catch (_) {}
    _subscription = null;
    try {
      await _socket?.close();
    } catch (_) {}
    _socket = null;
    _connectedAt = null;
    _turnsOnCurrentSocket = 0;
  }

  Future<void> close() => reset();

  static String _formatEdgeTimestamp() {
    // Format matching Edge JS Date.toUTCString() style accepted by Microsoft servers.
    return DateTime.now().toUtc().toIso8601String();
  }
}
