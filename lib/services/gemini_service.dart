import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/app_settings.dart';
import '../models/gemini_key.dart';
import '../models/srt_segment.dart';
import 'srt_segmenter.dart';

typedef KeysUpdatedCallback = void Function(List<GeminiApiKey> updatedKeys);

class GeminiService {
  static const String modelId = AppSettings.geminiModel; // gemini-3.1-flash-lite
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';

  final http.Client _client;

  GeminiService({http.Client? client}) : _client = client ?? http.Client();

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

  /// Transcribes a 16kHz mono WAV audio file directly with `gemini-3.1-flash-lite`
  /// into concise 1–3 second phrases with speaker gender hints.
  Future<List<SrtSegment>> transcribeAudio({
    required String audioPath,
    required List<GeminiApiKey> keys,
    required bool autoSwitchKey,
    required KeysUpdatedCallback onKeysUpdated,
  }) async {
    final file = File(audioPath);
    if (!await file.exists()) {
      throw Exception('រកមិនឃើញឯកសារសំឡេង WAV សម្រាប់ Transcribe');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length <= 44) {
      throw Exception('ឯកសារសំឡេង WAV ទទេ ឬមិនត្រឹមត្រូវ');
    }
    final base64Audio = base64Encode(bytes);
    const mimeType = 'audio/wav';

    const prompt = '''
Transcribe EVERY SINGLE spoken dialogue line in this audio from start (00:00) to the very end with accurate millisecond timestamps.
CRITICAL REQUIREMENTS:
1. DO NOT STOP EARLY OR SKIP DIALOGUE: Cover the entire duration of the audio and include every spoken sentence from beginning to end.
2. STRICTLY SKIP ALL non-speech AND singing sections: DO NOT output background music, sad/dramatic music, singing, song lyrics, humming, chorus vocals, sound effects, breathing, sighs, laughter, crying, footsteps, or silence. NEVER output labels like "(sad music)", "(singing)", "[music]", "(BGM)", "(sighs)", "♪", etc.
3. NEVER hallucinate or repeat the same word over and over (e.g. "brother brother brother..."). If audio is silent or music-only at the end, stop cleanly without inventing words.
4. Split spoken dialogue into SHORT natural phrases lasting about 1 to 3 seconds each (1000ms to 3000ms per line) so voice dubbing matches lip movement accurately.
5. Detect speaker voice gender for each spoken phrase: "male" or "female".
6. Return ONLY a strict JSON array matching this exact schema:
[
  {"start_ms": 0, "end_ms": 2100, "text": "Original spoken words only", "gender": "male"}
]
''';

    final body = {
      'contents': [
        {
          'parts': [
            {
              'inlineData': {
                'mimeType': mimeType,
                'data': base64Audio,
              },
            },
            {'text': prompt},
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.1,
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

    final parsed = _extractJsonList(rawText);
    final List<SrtSegment> rawSegments = [];
    for (int i = 0; i < parsed.length; i++) {
      final item = parsed[i];
      final startMs = (item['start_ms'] as num?)?.toInt() ?? (i * 2200);
      final endMs = (item['end_ms'] as num?)?.toInt() ?? (startMs + 2000);
      final text = (item['text'] as String? ?? '').trim();
      if (text.isEmpty ||
          SrtSegmenter.isNonSpeechCue(text) ||
          SrtSegmenter.isHallucinationRepetition(text)) {
        continue;
      }

      rawSegments.add(
        SrtSegment(
          id: 'seg_${i + 1}_$startMs',
          index: i + 1,
          startMs: startMs,
          endMs: endMs > startMs ? endMs : startMs + 1500,
          originalText: text,
          khmerText: '',
          gender: SpeakerGender.fromString(item['gender'] as String?),
        ),
      );
    }

    return SrtSegmenter.enforceShortPhrases(rawSegments);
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
