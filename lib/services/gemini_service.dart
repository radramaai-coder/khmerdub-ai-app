import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/app_settings.dart';
import '../models/gemini_key.dart';
import '../models/srt_segment.dart';
import 'srt_segmenter.dart';

typedef KeysUpdatedCallback = void Function(List<GeminiApiKey> updatedKeys);
typedef TranscribeChunkProgressCallback = void Function(
  int currentChunk,
  int totalChunks,
  int chunkStartMs,
  int chunkEndMs,
);

/// Represents one exact time-sliced PCM WAV chunk (default 60 seconds = 1 minute)
/// extracted from the full audio track with its exact global timeline offset.
class WavAudioChunk {
  final int index;
  final int offsetMs;
  final int durationMs;
  final Uint8List wavBytes;

  const WavAudioChunk({
    required this.index,
    required this.offsetMs,
    required this.durationMs,
    required this.wavBytes,
  });
}

class GeminiService {
  static const String modelId = AppSettings.geminiModel; // gemini-3.1-flash-lite
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';
  static const int defaultTranscribeChunkSeconds = 60; // Exact 1-minute chunks!

  final http.Client _client;

  GeminiService({http.Client? client}) : _client = client ?? http.Client();

  /// Wraps raw PCM audio bytes in a standard 44-byte RIFF/WAVE header.
  static Uint8List buildWavBytes(
    Uint8List pcmBytes, {
    int sampleRate = 16000,
    int channels = 1,
    int bitsPerSample = 16,
  }) {
    final byteRate = sampleRate * channels * (bitsPerSample ~/ 8);
    final blockAlign = channels * (bitsPerSample ~/ 8);
    final dataSize = pcmBytes.length;
    final header = ByteData(44);
    header.setUint8(0, 0x52); // R
    header.setUint8(1, 0x49); // I
    header.setUint8(2, 0x46); // F
    header.setUint8(3, 0x46); // F
    header.setUint32(4, 36 + dataSize, Endian.little);
    header.setUint8(8, 0x57); // W
    header.setUint8(9, 0x41); // A
    header.setUint8(10, 0x56); // V
    header.setUint8(11, 0x45); // E
    header.setUint8(12, 0x66); // f
    header.setUint8(13, 0x6D); // m
    header.setUint8(14, 0x74); // t
    header.setUint8(15, 0x20); // ' '
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little); // PCM
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, byteRate, Endian.little);
    header.setUint16(32, blockAlign, Endian.little);
    header.setUint16(34, bitsPerSample, Endian.little);
    header.setUint8(36, 0x64); // d
    header.setUint8(37, 0x61); // a
    header.setUint8(38, 0x74); // t
    header.setUint8(39, 0x61); // a
    header.setUint32(40, dataSize, Endian.little);

    final out = Uint8List(44 + dataSize);
    out.setRange(0, 44, header.buffer.asUint8List());
    out.setRange(44, 44 + dataSize, pcmBytes);
    return out;
  }

  /// Splits a PCM WAV file into exact 1-minute (`chunkSeconds = 60`) WAV chunks
  /// in pure Dart (zero FFmpeg overhead) with exact millisecond offsets.
  ///
  /// Example: a 3-minute video produces exactly 3 chunks (`1/3`, `2/3`, `3/3`):
  /// `00:00–01:00`, `01:00–02:00`, `02:00–03:00`. Tiny trailing tails < 5s are
  /// merged into the previous chunk so no noisy 1–2s orphan chunk is created.
  static List<WavAudioChunk> splitWavIntoChunks(
    Uint8List wavBytes, {
    int chunkSeconds = defaultTranscribeChunkSeconds,
    int minTailSeconds = 5,
  }) {
    if (wavBytes.length <= 44) {
      throw Exception('ឯកសារសំឡេង WAV ទទេ ឬមិនត្រឹមត្រូវ');
    }

    final riff = String.fromCharCodes(wavBytes.sublist(0, 4));
    final wave = String.fromCharCodes(wavBytes.sublist(8, 12));
    if (riff != 'RIFF' || wave != 'WAVE') {
      // Non-WAV fallback: return as a single chunk.
      return [
        WavAudioChunk(
          index: 0,
          offsetMs: 0,
          durationMs: chunkSeconds * 1000,
          wavBytes: wavBytes,
        ),
      ];
    }

    int channels = 1;
    int sampleRate = 16000;
    int bitsPerSample = 16;
    int dataOffset = 44;
    int dataSize = wavBytes.length - 44;

    // Walk RIFF chunks cleanly so extra metadata chunks (LIST/INFO/JUNK) never shift offsets.
    final bd = ByteData.sublistView(wavBytes);
    int pos = 12;
    while (pos + 8 <= wavBytes.length) {
      final id = String.fromCharCodes(wavBytes.sublist(pos, pos + 4));
      final size = bd.getUint32(pos + 4, Endian.little);
      final bodyStart = pos + 8;
      if (id == 'fmt ' && bodyStart + 16 <= wavBytes.length) {
        channels = bd.getUint16(bodyStart + 2, Endian.little);
        sampleRate = bd.getUint32(bodyStart + 4, Endian.little);
        bitsPerSample = bd.getUint16(bodyStart + 14, Endian.little);
      } else if (id == 'data') {
        dataOffset = bodyStart;
        dataSize = math.min(size, wavBytes.length - bodyStart);
        break;
      }
      // RIFF chunks are word-aligned (padded to even byte boundary).
      pos = bodyStart + size + (size.isOdd ? 1 : 0);
    }

    final frameBytes = math.max(1, channels * (bitsPerSample ~/ 8));
    final bytesPerSecond = math.max(1, sampleRate * frameBytes);
    final alignedDataSize = (dataSize ~/ frameBytes) * frameBytes;
    if (alignedDataSize <= 0) {
      throw Exception('ឯកសារសំឡេង WAV មិនមានទិន្នន័យសំឡេងទេ');
    }

    final chunkBytes = chunkSeconds * bytesPerSecond;
    final minTailBytes = minTailSeconds * bytesPerSecond;
    final List<WavAudioChunk> chunks = [];

    int offsetBytes = 0;
    int chunkIdx = 0;
    while (offsetBytes < alignedDataSize) {
      int endBytes = math.min(offsetBytes + chunkBytes, alignedDataSize);
      final remainingAfter = alignedDataSize - endBytes;
      // Merge tiny trailing remainder (< 5s) into this chunk to avoid orphan slivers.
      if (remainingAfter > 0 && remainingAfter < minTailBytes) {
        endBytes = alignedDataSize;
      }

      final slice = Uint8List.sublistView(
        wavBytes,
        dataOffset + offsetBytes,
        dataOffset + endBytes,
      );
      final offsetMs = ((offsetBytes / bytesPerSecond) * 1000).round();
      final durationMs = (((endBytes - offsetBytes) / bytesPerSecond) * 1000).round();

      chunks.add(
        WavAudioChunk(
          index: chunkIdx,
          offsetMs: offsetMs,
          durationMs: math.max(100, durationMs),
          wavBytes: buildWavBytes(
            slice,
            sampleRate: sampleRate,
            channels: channels,
            bitsPerSample: bitsPerSample,
          ),
        ),
      );
      offsetBytes = endBytes;
      chunkIdx++;
    }

    return chunks;
  }

  /// Parses Gemini timestamps in either `"MM:SS.mmm"` / `"HH:MM:SS.mmm"` /
  /// `"SS.mmm"` string format OR numeric milliseconds/seconds safely.
  static int? parseTimestampMs(dynamic raw, {int? maxChunkMs}) {
    if (raw == null) return null;
    if (raw is num) {
      final d = raw.toDouble();
      if (d < 0) return 0;
      // Detect accidental float seconds (e.g. 12.4 instead of 12400) cleanly.
      final hasDecimal = (d - d.truncateToDouble()).abs() > 1e-6;
      if (hasDecimal && maxChunkMs != null && d <= (maxChunkMs / 1000.0) + 2.0) {
        return (d * 1000).round();
      }
      return d.round();
    }
    if (raw is String) {
      final s = raw.trim().replaceAll(',', '.');
      if (s.isEmpty) return null;
      if (s.contains(':')) {
        final parts = s.split(':');
        if (parts.length == 2) {
          final m = int.tryParse(parts[0].trim()) ?? 0;
          final sec = double.tryParse(parts[1].trim()) ?? 0.0;
          return ((m * 60.0 + sec) * 1000).round();
        } else if (parts.length == 3) {
          final h = int.tryParse(parts[0].trim()) ?? 0;
          final m = int.tryParse(parts[1].trim()) ?? 0;
          final sec = double.tryParse(parts[2].trim()) ?? 0.0;
          return ((h * 3600.0 + m * 60.0 + sec) * 1000).round();
        }
      }
      final asDouble = double.tryParse(s);
      if (asDouble != null) {
        return parseTimestampMs(asDouble, maxChunkMs: maxChunkMs);
      }
    }
    return null;
  }

  static String _formatClockMs(int ms) {
    final safe = math.max(0, ms);
    final totalSec = safe ~/ 1000;
    final mins = (totalSec ~/ 60).toString().padLeft(2, '0');
    final secs = (totalSec % 60).toString().padLeft(2, '0');
    final millis = (safe % 1000).toString().padLeft(3, '0');
    return '$mins:$secs.$millis';
  }

  /// Calls Gemini API (`gemini-3.1-flash-lite`) with automatic multi-key
  /// failover on HTTP 429, 403, or 5xx when [autoSwitchKey] is enabled.
  Future<String> generateContentWithFailover({
    required List<GeminiApiKey> keys,
    required bool autoSwitchKey,
    required Map<String, dynamic> requestBody,
    required KeysUpdatedCallback onKeysUpdated,
  }) async {
    if (keys.isEmpty) {
      throw Exception(
        'មិនទាន់មាន Gemini API Key ទេ។ សូមបន្ថែម Key នៅក្នុងផ្ទាំង «ការកំណត់»។',
      );
    }

    var workingKeys = List<GeminiApiKey>.from(keys);
    final attemptedIds = <String>{};

    while (true) {
      final candidateIdx = _selectNextKeyIndex(workingKeys, attemptedIds);
      if (candidateIdx == -1) {
        throw Exception(
          'Gemini API Key ទាំងអស់បានអស់ Credit ឬមានបញ្ហា (429/403/5xx)។ សូមបន្ថែម Key ថ្មី ឬ Reset ស្ថានភាព Key ក្នុង «ការកំណត់»។',
        );
      }

      final currentKey = workingKeys[candidateIdx];
      attemptedIds.add(currentKey.id);

      // Mark active candidate as "In Use" and demote any other non-exhausted inUse key to "Active".
      workingKeys = [
        for (int i = 0; i < workingKeys.length; i++)
          if (i == candidateIdx)
            workingKeys[i].copyWith(
              status: ApiKeyStatus.inUse,
              lastUsedAt: DateTime.now(),
              clearError: true,
            )
          else if (workingKeys[i].status == ApiKeyStatus.inUse)
            workingKeys[i].copyWith(status: ApiKeyStatus.active)
          else
            workingKeys[i],
      ];
      onKeysUpdated(workingKeys);

      final uri = Uri.parse(
        '$_baseUrl/$modelId:generateContent?key=${Uri.encodeQueryComponent(currentKey.apiKey.trim())}',
      );

      try {
        final response = await _client
            .post(
              uri,
              headers: const {'Content-Type': 'application/json'},
              body: jsonEncode(requestBody),
            )
            .timeout(const Duration(seconds: 90));

        if (response.statusCode >= 200 && response.statusCode < 300) {
          final bodyText = utf8.decode(response.bodyBytes);
          final decoded = jsonDecode(bodyText) as Map<String, dynamic>;
          final candidates = decoded['candidates'] as List<dynamic>? ?? const [];
          if (candidates.isEmpty) {
            throw Exception('Gemini មិនបានត្រឡប់លទ្ធផលទេ');
          }
          final content =
              (candidates.first as Map<String, dynamic>)['content']
                  as Map<String, dynamic>?;
          final parts = content?['parts'] as List<dynamic>? ?? const [];
          final text = parts
              .map((p) => (p as Map<String, dynamic>)['text'] as String? ?? '')
              .join()
              .trim();
          if (text.isEmpty) {
            throw Exception('លទ្ធផលពី Gemini ទទេ');
          }
          return text;
        }

        final isSwitchableError = response.statusCode == 429 ||
            response.statusCode == 403 ||
            response.statusCode >= 500;

        if (isSwitchableError) {
          workingKeys[candidateIdx] = workingKeys[candidateIdx].copyWith(
            status: ApiKeyStatus.exhausted,
            lastError: 'HTTP ${response.statusCode}',
          );
          onKeysUpdated(List<GeminiApiKey>.from(workingKeys));

          if (autoSwitchKey) {
            continue; // Try the next active key seamlessly.
          }
          throw Exception(
            'Gemini API Key "${currentKey.label}" មានបញ្ហា HTTP ${response.statusCode} (Auto-Switch Key ត្រូវបានបិទ)',
          );
        }

        // Non-retryable client error (e.g. 400 invalid argument).
        String detail = 'HTTP ${response.statusCode}';
        try {
          final errJson =
              jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
          detail =
              (errJson['error'] as Map<String, dynamic>?)?['message']
                  as String? ??
              detail;
        } catch (_) {}
        throw Exception('Gemini API Error: $detail');
      } on SocketException catch (e) {
        throw Exception('គ្មានការភ្ជាប់អ៊ីនធឺណិតសម្រាប់ Gemini API: ${e.message}');
      }
    }
  }

  int _selectNextKeyIndex(
    List<GeminiApiKey> keys,
    Set<String> attemptedIds,
  ) {
    // 1. Prefer key currently marked In Use if not yet attempted.
    for (int i = 0; i < keys.length; i++) {
      if (keys[i].status == ApiKeyStatus.inUse &&
          !attemptedIds.contains(keys[i].id) &&
          keys[i].apiKey.trim().isNotEmpty) {
        return i;
      }
    }
    // 2. Otherwise pick next Active key.
    for (int i = 0; i < keys.length; i++) {
      if (keys[i].status == ApiKeyStatus.active &&
          !attemptedIds.contains(keys[i].id) &&
          keys[i].apiKey.trim().isNotEmpty) {
        return i;
      }
    }
    return -1;
  }

  /// Transcribes a 16kHz mono WAV audio file in exact **1-minute (60s) chunks**
  /// with `gemini-3.1-flash-lite` so timestamps never drift, every spoken line
  /// from start to finish is captured completely, and lip-sync stays razor-sharp!
  ///
  /// Example: a 3-minute video reports live chunk progress `1/3`, `2/3`, `3/3`.
  Future<List<SrtSegment>> transcribeAudio({
    required String audioPath,
    required List<GeminiApiKey> keys,
    required bool autoSwitchKey,
    required KeysUpdatedCallback onKeysUpdated,
    int chunkSeconds = defaultTranscribeChunkSeconds,
    bool Function()? isCancelled,
    TranscribeChunkProgressCallback? onChunkProgress,
  }) async {
    final file = File(audioPath);
    if (!await file.exists()) {
      throw Exception('រកមិនឃើញឯកសារសំឡេង WAV សម្រាប់ Transcribe');
    }
    final fullBytes = await file.readAsBytes();
    final chunks = splitWavIntoChunks(fullBytes, chunkSeconds: chunkSeconds);
    final totalChunks = chunks.length;

    var latestKeys = List<GeminiApiKey>.from(keys);
    void forwardKeysUpdated(List<GeminiApiKey> updated) {
      latestKeys = updated;
      onKeysUpdated(updated);
    }

    final List<SrtSegment> collectedSegments = [];
    int runningId = 1;

    for (int cIdx = 0; cIdx < totalChunks; cIdx++) {
      if (isCancelled?.call() == true) {
        throw Exception('បានបោះបង់ដំណើរការ');
      }

      final chunk = chunks[cIdx];
      onChunkProgress?.call(
        cIdx + 1,
        totalChunks,
        chunk.offsetMs,
        chunk.offsetMs + chunk.durationMs,
      );

      final chunkEndClock = _formatClockMs(chunk.durationMs);
      final base64Audio = base64Encode(chunk.wavBytes);

      final prompt = '''
You are a precision lip-sync subtitle transcriber.
This audio clip is EXACTLY $chunkEndClock long (from 00:00.000 to $chunkEndClock).
Transcribe EVERY SINGLE human spoken dialogue phrase inside this clip with exact lip-sync start and end timestamps.
CRITICAL RULES:
1. EXACT LIP-SYNC TIMING: Listen carefully to the EXACT moment each spoken phrase starts and ends within 00:00.000 to $chunkEndClock. Do NOT guess uniform intervals — align every timestamp tightly to when the speaker's voice actually begins and finishes.
2. COMPLETE COVERAGE: Transcribe ALL spoken dialogue from 00:00.000 all the way to $chunkEndClock — NEVER stop early or skip soft/short 1–2 word utterances.
3. STRICTLY SKIP NON-SPEECH & SINGING: Do NOT output background music, singing/song lyrics, sound effects, sighs, laughter, crying, or silence. If this entire clip has only music/silence with no speech, return an empty JSON array [].
4. SHORT LIP-SYNC PHRASES: Keep each line short (about 0.5s to 3.0s) split at natural speech pauses.
5. NEVER hallucinate or repeat the same word over and over.
6. Detect speaker gender ("male" or "female") for each line.
7. Return ONLY a strict JSON array using exact "MM:SS.mmm" timestamps within 00:00.000–$chunkEndClock:
[
  {"start": "00:01.250", "end": "00:03.100", "text": "Spoken dialogue only", "gender": "male"}
]
''';

      final body = {
        'contents': [
          {
            'parts': [
              {
                'inlineData': {
                  'mimeType': 'audio/wav',
                  'data': base64Audio,
                },
              },
              {'text': prompt},
            ],
          },
        ],
        'generationConfig': {
          'temperature': 0.05,
          'maxOutputTokens': 8192,
          'responseMimeType': 'application/json',
        },
      };

      // Per-chunk auto-retry (up to 2 retries) so a transient blip on chunk 2/3
      // never discards chunk 1/3!
      List<Map<String, dynamic>> parsed = const [];
      Object? lastChunkErr;
      for (int attempt = 0; attempt <= 2; attempt++) {
        if (isCancelled?.call() == true) {
          throw Exception('បានបោះបង់ដំណើរការ');
        }
        try {
          final rawText = await generateContentWithFailover(
            keys: latestKeys,
            autoSwitchKey: autoSwitchKey,
            requestBody: body,
            onKeysUpdated: forwardKeysUpdated,
          );
          parsed = _extractJsonList(rawText);
          lastChunkErr = null;
          break;
        } catch (e) {
          lastChunkErr = e;
          if (attempt < 2) {
            await Future<void>.delayed(
              Duration(milliseconds: 1200 * (attempt + 1)),
            );
          }
        }
      }
      if (lastChunkErr != null) {
        throw Exception(
          'Gemini ស្រង់សំឡេងភាគ ${cIdx + 1}/$totalChunks បរាជ័យ៖ '
          '${lastChunkErr.toString().replaceFirst('Exception: ', '')}',
        );
      }

      for (final item in parsed) {
        final text = (item['text'] as String? ?? '').trim();
        if (text.isEmpty ||
            SrtSegmenter.isNonSpeechCue(text) ||
            SrtSegmenter.isHallucinationRepetition(text)) {
          continue;
        }

        final rawStart = parseTimestampMs(
          item['start'] ?? item['start_ms'],
          maxChunkMs: chunk.durationMs,
        );
        final rawEnd = parseTimestampMs(
          item['end'] ?? item['end_ms'],
          maxChunkMs: chunk.durationMs,
        );
        if (rawStart == null) continue;

        final int localStart =
            rawStart.clamp(0, math.max(0, chunk.durationMs - 150)).toInt();
        final int fallbackEnd = math.min(chunk.durationMs, localStart + 1800);
        final int localEnd = (rawEnd != null && rawEnd > localStart)
            ? rawEnd.clamp(localStart + 250, chunk.durationMs).toInt()
            : fallbackEnd;

        final int globalStartMs = chunk.offsetMs + localStart;
        final int globalEndMs = chunk.offsetMs + localEnd;
        if (globalEndMs <= globalStartMs) continue;

        collectedSegments.add(
          SrtSegment(
            id: 'seg_${runningId}_$globalStartMs',
            index: runningId,
            startMs: globalStartMs,
            endMs: globalEndMs,
            originalText: text,
            khmerText: '',
            gender: SpeakerGender.fromString(item['gender'] as String?),
          ),
        );
        runningId++;
      }
    }

    // Sort strictly chronologically & remove any slight timestamp overlaps.
    collectedSegments.sort((a, b) => a.startMs.compareTo(b.startMs));
    final List<SrtSegment> monotonic = [];
    for (final seg in collectedSegments) {
      if (monotonic.isNotEmpty && seg.startMs < monotonic.last.endMs) {
        final prev = monotonic.last;
        final adjustedStart = math.min(seg.startMs, prev.endMs);
        if (prev.endMs > seg.startMs && seg.startMs > prev.startMs + 250) {
          monotonic[monotonic.length - 1] = prev.copyWith(endMs: seg.startMs);
          monotonic.add(seg);
        } else if (seg.endMs > prev.endMs + 200) {
          monotonic.add(seg.copyWith(startMs: prev.endMs));
        } else if (adjustedStart < seg.endMs) {
          monotonic.add(seg);
        }
      } else {
        monotonic.add(seg);
      }
    }

    return SrtSegmenter.enforceShortPhrases(monotonic);
  }

  /// Translates ALL pending SRT segments into natural spoken Khmer in reliable
  /// 20-line JSON batches using `gemini-3.1-flash-lite`, with automatic
  /// missing-line catch-up passes so NO spoken dialogue line is ever left
  /// untranslated (`បកប្រែអស់ 100% គ្រប់ឃ្លា`).
  Future<List<SrtSegment>> translateSegmentsToKhmer({
    required List<SrtSegment> segments,
    required List<GeminiApiKey> keys,
    required bool autoSwitchKey,
    required KeysUpdatedCallback onKeysUpdated,
    void Function(int completed, int total, List<SrtSegment> partial)?
        onBatchCompleted,
  }) async {
    final cleanedInput = SrtSegmenter.filterNonSpeechSegments(segments);
    if (cleanedInput.isEmpty) return [];

    final List<SrtSegment> translated = List<SrtSegment>.from(cleanedInput);
    // Track indices explicitly marked by Gemini as non-speech/music ("") so
    // catch-up passes never loop on intentionally dropped cues.
    final Set<int> droppedListIndices = {};

    List<int> findUntranslatedIndices() => [
          for (int i = 0; i < translated.length; i++)
            if (!droppedListIndices.contains(i) &&
                translated[i].originalText.trim().isNotEmpty &&
                (translated[i].khmerText.trim().isEmpty ||
                    SrtSegmenter.isHallucinationRepetition(
                      translated[i].khmerText,
                    )))
              i,
        ];

    if (findUntranslatedIndices().isEmpty) {
      onBatchCompleted?.call(translated.length, translated.length, translated);
      return translated;
    }

    // Pass 0: main translation in 20-line batches (safe from output truncation).
    // Passes 1–2: automatic catch-up passes (10-line batches) for any missed lines!
    for (int pass = 0; pass < 3; pass++) {
      final pendingIndices = findUntranslatedIndices();
      if (pendingIndices.isEmpty) break;

      final int batchSize = pass == 0 ? 20 : 10;

      for (int offset = 0; offset < pendingIndices.length; offset += batchSize) {
        final sliceIndices = pendingIndices.sublist(
          offset,
          (offset + batchSize).clamp(0, pendingIndices.length),
        );

        final payload = sliceIndices.map((idx) {
          final s = translated[idx];
          return {
            'index': s.index,
            'gender': s.gender.name,
            'duration_ms': s.durationMs,
            'text': s.originalText,
          };
        }).toList();

        final prompt = '''
You are a professional Khmer movie & video dubbing script translator.
Translate EVERY SINGLE spoken dialogue line below into natural, idiomatic, spoken Khmer (ភាសាខ្មែរនិយាយធម្មជាតិ) suitable for voice dubbing.
STRICT RULES:
1. TRANSLATE ALL ${payload.length} ITEMS: Your JSON array MUST contain an entry for EVERY `index` in the input list. Do NOT skip, merge, or omit any line.
2. TIGHT LIP-SYNC DURATION MATCHING: Match the spoken Khmer length strictly to each line's `duration_ms` so Edge TTS finishes BEFORE the character closes their mouth (never dragging past `duration_ms`):
   - If `duration_ms` < 1200ms: use ultra-concise 1–4 spoken Khmer syllables/words.
   - If `duration_ms` is 1200ms–3000ms: use tight, punchy natural spoken Khmer (no verbose filler words).
3. Respect the speaker `gender` ("male" / "female") for natural Khmer pronouns and tone.
4. NEVER hallucinate or repeat the same word many times (e.g. "បង បង បង បង...").
5. ONLY if an input item is purely a music, singing/song lyrics, or sound-effect label (e.g. "(sad music)", "(singing)", "[BGM]"), return "" for its `khmer` field. For all real spoken dialogue, ALWAYS provide the Khmer translation.
6. Return ONLY a strict JSON array with exact `index` values:
[{"index": 1, "khmer": "អត្ថបទបកប្រែជាភាសាខ្មែរ"}]

Input JSON (${payload.length} lines):
${jsonEncode(payload)}
''';

        final body = {
          'contents': [
            {
              'parts': [
                {'text': prompt},
              ],
            },
          ],
          'generationConfig': {
            'temperature': pass == 0 ? 0.2 : 0.15,
            'maxOutputTokens': 8192,
            'responseMimeType': 'application/json',
          },
        };

        final rawText = await generateContentWithFailover(
          keys: keys,
          autoSwitchKey: autoSwitchKey,
          requestBody: body,
          onKeysUpdated: onKeysUpdated,
        );

        final items = _extractJsonList(rawText);
        final Map<int, String> khmerByIndex = {};
        for (final item in items) {
          final idx = (item['index'] as num?)?.toInt();
          if (idx != null) {
            final khmer =
                (item['khmer'] as String? ?? item['text'] as String? ?? '')
                    .trim();
            khmerByIndex[idx] = khmer;
          }
        }

        // Positional fallback: if Gemini returned the exact same count of items
        // as requested, also allow matching by position when an index is missing.
        final bool canUsePositionalFallback = items.length == sliceIndices.length;

        for (int pos = 0; pos < sliceIndices.length; pos++) {
          final listIdx = sliceIndices[pos];
          final seg = translated[listIdx];
          String? khmer = khmerByIndex[seg.index];
          if (khmer == null && canUsePositionalFallback) {
            final rawItem = items[pos];
            khmer =
                (rawItem['khmer'] as String? ?? rawItem['text'] as String? ?? '')
                    .trim();
          }

          if (khmer == null) {
            // Omitted by model -> leave untranslated so catch-up pass fills it!
            continue;
          }
          if (khmer.isEmpty || SrtSegmenter.isNonSpeechCue(khmer)) {
            droppedListIndices.add(listIdx);
            translated[listIdx] = seg.copyWith(originalText: '', khmerText: '');
          } else if (SrtSegmenter.isHallucinationRepetition(khmer)) {
            // Model hallucinated repeated tokens -> leave empty so catch-up retries.
            translated[listIdx] = seg.copyWith(khmerText: '');
          } else {
            translated[listIdx] = seg.copyWith(
              khmerText: khmer,
              clearTtsAudioPath: true,
              clearError: true,
            );
          }
        }

        final doneCount = translated
            .where((s) => s.khmerText.trim().isNotEmpty)
            .length;
        final totalActive = translated.length - droppedListIndices.length;
        // Persist partial progress WITHOUT re-indexing mid-loop so indices stay stable!
        onBatchCompleted?.call(
          doneCount.clamp(0, totalActive),
          totalActive > 0 ? totalActive : translated.length,
          List<SrtSegment>.from(translated),
        );
      }
    }

    final remainingMissed = findUntranslatedIndices();
    if (remainingMissed.isNotEmpty) {
      final sampleIdx = translated[remainingMissed.first].index;
      throw Exception(
        'Gemini បកប្រែមិនទាន់គ្រប់ឃ្លា (នៅសល់ ${remainingMissed.length} ឃ្លា ចាប់ពី #$sampleIdx) — សូមចុច Refresh ដើម្បីបន្តបកប្រែឃ្លានៅសល់',
      );
    }

    return SrtSegmenter.filterNonSpeechSegments(translated);
  }

  List<Map<String, dynamic>> _extractJsonList(String rawText) {
    var cleaned = rawText.trim();
    // Strip markdown code fences if model wraps JSON.
    if (cleaned.startsWith('```')) {
      cleaned = cleaned
          .replaceFirst(RegExp(r'^```(?:json)?\s*'), '')
          .replaceFirst(RegExp(r'\s*```$'), '')
          .trim();
    }

    final startIdx = cleaned.indexOf('[');
    final endIdx = cleaned.lastIndexOf(']');
    if (startIdx >= 0 && endIdx > startIdx) {
      cleaned = cleaned.substring(startIdx, endIdx + 1);
    }

    final decoded = jsonDecode(cleaned);
    if (decoded is List) {
      return decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    throw Exception('ទម្រង់ JSON ពី Gemini មិនត្រឹមត្រូវ');
  }
}
