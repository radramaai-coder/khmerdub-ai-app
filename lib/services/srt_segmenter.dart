import '../models/srt_segment.dart';

/// Utilities for formatting, parsing, and splitting SRT subtitles into
/// short 1–3 second phrases optimized for natural Khmer lip-sync dubbing.
class SrtSegmenter {
  /// Strict short-phrase lip-sync timing bounds:
  /// - `minPhraseMs = 450` preserves brief 1–2 word utterances without stretching.
  /// - `maxPhraseMs = 3000` ensures NO subtitle drags past ~3.0 seconds.
  static const int minPhraseMs = 450;
  static const int targetPhraseMs = 2200;
  static const int maxPhraseMs = 3000;

  static final RegExp _pureBracketedCue = RegExp(
    r'^[\s\(\[\{（【<♪♫🎵🎶\*]+[^\)\]\}\）】>]*[\)\]\}\）】>♪♫🎵🎶\*\s]+$',
  );

  static final RegExp _nonSpeechKeywords = RegExp(
    r'(music|bgm|singing|sings?|song|lyrics?|vocals?|chorus|melody|sound\s*effect|sfx|instrumental|applause|cheering|laughter|sighs?|groans?|crying|sobbing|silence|no\s*speech|background\s*noise|តន្ត្រី|ភ្លេង|ច្រៀង|បទចម្រៀង|ចម្រៀង|សំឡេងផ្ទៃខាងក្រោយ|សំឡេងរំខាន|គ្មានសំឡេង|ដកដង្ហើម|សើច|យំ|音乐|背景音乐|配乐|唱歌|歌唱|歌声|歌词|歌曲|音效|掌声|笑声|哭声|沉默|无声)',
    caseSensitive: false,
  );

  static final RegExp _standaloneNonSpeechLabel = RegExp(
    r'^(?:sad\s+|soft\s+|loud\s+|dramatic\s+|upbeat\s+|background\s+|gentle\s+|slow\s+|fast\s+|epic\s+|tense\s+)?'
    r'(?:music|bgm|singing|song|lyrics|instrumental|sound\s*effect|sfx|applause|cheering|laughter|sighing|crying|sobbing|silence|no\s*speech|background\s*noise|'
    r'តន្ត្រី(?:\s*\S{1,12})?|ភ្លេង(?:\s*\S{1,12})?|ច្រៀង|បទចម្រៀង|សំឡេងផ្ទៃខាងក្រោយ|សំឡេងរំខាន|គ្មានសំឡេង|'
    r'音乐|背景音乐|配乐|纯音乐|唱歌|歌唱|歌声|歌词|音效|掌声|笑声|哭声|沉默|无声)$',
    caseSensitive: false,
  );

  /// Returns true ONLY when [text] is purely a music, singing, BGM, silence, or
  /// sound-effect annotation (such as `(តន្ត្រីសោកសៅ)`, `(ច្រៀង)`, `[singing]`,
  /// `♪ ... ♪`, or standalone `"BGM"`). Never drops real spoken sentences such as
  /// `"កុំយំ!"`, `"ឈប់សើចទៅ"`, `"Stop crying!"`, or `"我喜欢唱歌"`.
  static bool isNonSpeechCue(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.contains('♪') ||
        trimmed.contains('♫') ||
        trimmed.contains('🎵') ||
        trimmed.contains('🎶')) {
      return true;
    }
    if (_pureBracketedCue.hasMatch(trimmed)) {
      return true;
    }
    // Strip outer brackets/punctuation.
    final stripped = trimmed
        .replaceAll(RegExp(r'^[\(\[\{（【\-\s]+|[\)\]\}\）】\-\s.!។]+$'), '')
        .trim();
    if (stripped.isEmpty) return true;
    final hadBrackets = RegExp(r'[\(\[\（\【]').hasMatch(trimmed);
    if (hadBrackets && stripped.length <= 40 && _nonSpeechKeywords.hasMatch(stripped)) {
      return true;
    }
    // Unbracketed text is ONLY dropped when the ENTIRE string is a pure standalone SFX/music label!
    if (_standaloneNonSpeechLabel.hasMatch(stripped)) {
      return true;
    }
    return false;
  }

  /// Detects degenerate ASR/LLM repetition loops such as
  /// `បង បង បង បង បង បង` or `谢谢 谢谢 谢谢 谢谢` (4+ identical repeated tokens).
  static bool isHallucinationRepetition(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return false;

    // 1. Space-separated token repetition (e.g. "បង បង បង បង បង").
    final tokens = trimmed
        .split(RegExp(r'[\s,،។.!?\-–—]+'))
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.length >= 4) {
      int run = 1;
      for (int i = 1; i < tokens.length; i++) {
        if (tokens[i] == tokens[i - 1]) {
          run++;
          if (run >= 4) return true;
        } else {
          run = 1;
        }
      }
      if (tokens.length >= 5) {
        final counts = <String, int>{};
        for (final t in tokens) {
          counts[t] = (counts[t] ?? 0) + 1;
        }
        final topCount = counts.values.reduce((a, b) => a > b ? a : b);
        if (topCount / tokens.length >= 0.75) return true;
      }
    }

    // 2. Continuous script repetition without spaces (e.g. "បងបងបងបងបង" or "谢谢谢谢谢谢").
    final compact = trimmed.replaceAll(RegExp(r'\s+'), '');
    if (compact.length >= 6 &&
        RegExp(r'^(.{1,5})\1{4,}$', unicode: true).hasMatch(compact)) {
      return true;
    }

    return false;
  }

  /// Removes non-speech / music-only / singing / hallucination-loop segments
  /// and re-indexes remaining spoken dialogue cleanly.
  static List<SrtSegment> filterNonSpeechSegments(List<SrtSegment> input) {
    final List<SrtSegment> spokenOnly = [];
    int idx = 1;
    for (final seg in input) {
      final orig = seg.originalText.trim();
      final kh = seg.khmerText.trim();
      // Drop if Khmer text is a non-speech cue or repetition hallucination.
      if (kh.isNotEmpty &&
          (isNonSpeechCue(kh) || isHallucinationRepetition(kh))) {
        continue;
      }
      if (orig.isNotEmpty &&
          (isNonSpeechCue(orig) || isHallucinationRepetition(orig))) {
        continue;
      }
      if (orig.isEmpty && kh.isEmpty) continue;

      spokenOnly.add(
        seg.copyWith(
          id: 'seg_${idx}_${seg.startMs}',
          index: idx,
        ),
      );
      idx++;
    }
    return spokenOnly;
  }

  static final RegExp _clauseBoundaryRegex = RegExp(
    r'(?<=[.!?។៖,;，。！？；、])\s*',
  );

  /// Filters out music-only/non-speech cues and forces strict short-phrase
  /// lip-sync timestamps: splits any segment > `3.0s` OR exceeding a single
  /// short spoken clause proportionally by punctuation/word count while
  /// preserving the exact original start/end audio timeline.
  static List<SrtSegment> enforceShortPhrases(List<SrtSegment> input) {
    final filtered = filterNonSpeechSegments(input);
    final List<SrtSegment> result = [];
    int runningIndex = 1;

    for (final seg in filtered) {
      final cleanedOrig = seg.originalText.trim();
      final cleanedKhmer = seg.khmerText.trim();
      final duration = seg.endMs - seg.startMs;

      // Determine whether this segment needs splitting due to duration > 3.0s
      // OR exceeding a short spoken clause (e.g. >14 words or >26 CJK runes).
      final primaryText = cleanedOrig.isNotEmpty ? cleanedOrig : cleanedKhmer;
      final clauses = primaryText
          .split(_clauseBoundaryRegex)
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final wordCount = primaryText
          .split(RegExp(r'\s+'))
          .where((w) => w.isNotEmpty)
          .length;
      final hasCjk = RegExp(r'[\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]')
          .hasMatch(primaryText);
      final exceedsClauseLimit = duration >= (minPhraseMs * 2) &&
          ((clauses.length >= 2 && duration > 2100) ||
              wordCount > 13 ||
              (hasCjk && primaryText.runes.length > 24));

      if ((duration <= maxPhraseMs && !exceedsClauseLimit) ||
          (cleanedOrig.isEmpty && cleanedKhmer.isEmpty)) {
        result.add(
          seg.copyWith(
            id: 'seg_${runningIndex}_${seg.startMs}',
            index: runningIndex,
            startMs: seg.startMs,
            endMs: seg.endMs > seg.startMs ? seg.endMs : seg.startMs + minPhraseMs,
          ),
        );
        runningIndex++;
        continue;
      }

      final byDuration = (duration / targetPhraseMs).ceil();
      final byClause = exceedsClauseLimit ? 2 : 1;
      final maxPossibleByMin = (duration ~/ minPhraseMs).clamp(2, 16);
      final numChunks = (byDuration > byClause ? byDuration : byClause)
          .clamp(2, maxPossibleByMin);

      final origChunks = _splitTextIntoChunks(cleanedOrig, numChunks);
      final khmerChunks = cleanedKhmer.isNotEmpty
          ? _splitTextIntoChunks(cleanedKhmer, origChunks.length)
          : List<String>.filled(origChunks.length, '');

      final totalChars = origChunks.fold<int>(
        0,
        (sum, c) => sum + (c.isEmpty ? 1 : c.runes.length),
      );

      // Compute proportional durations preserving exact [seg.startMs, seg.endMs].
      final rawDurs = origChunks.map((c) {
        final w = (c.isEmpty ? 1 : c.runes.length) / totalChars;
        return (duration * w).round().clamp(minPhraseMs, maxPhraseMs);
      }).toList();
      final sumDurs = rawDurs.fold<int>(0, (a, b) => a + b);

      int cursorMs = seg.startMs;
      for (int i = 0; i < origChunks.length; i++) {
        final chunkOrig = origChunks[i];
        final chunkKhmer = i < khmerChunks.length ? khmerChunks[i] : '';

        int chunkEnd;
        if (i == origChunks.length - 1) {
          chunkEnd = seg.endMs;
        } else {
          final scaledDur = (duration * (rawDurs[i] / sumDurs)).round();
          final maxRemainingAllow =
              seg.endMs - ((origChunks.length - 1 - i) * minPhraseMs);
          chunkEnd = (cursorMs + scaledDur)
              .clamp(cursorMs + minPhraseMs, maxRemainingAllow);
        }

        result.add(
          SrtSegment(
            id: 'seg_${runningIndex}_$cursorMs',
            index: runningIndex,
            startMs: cursorMs,
            endMs: chunkEnd > cursorMs ? chunkEnd : cursorMs + minPhraseMs,
            originalText: chunkOrig,
            khmerText: chunkKhmer,
            gender: seg.gender,
            speed: seg.speed,
          ),
        );
        runningIndex++;
        cursorMs = chunkEnd;
      }
    }

    return result;
  }

  static List<String> _splitTextIntoChunks(String text, int targetChunks) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || targetChunks <= 1) return [trimmed];

    // Prefer splitting at sentence/clause punctuation (Latin, Khmer & CJK) first.
    final clauses = trimmed
        .split(_clauseBoundaryRegex)
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    if (clauses.length >= targetChunks) {
      final hasCjk = RegExp(r'[\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]')
          .hasMatch(trimmed);
      return _balanceUnits(clauses, targetChunks, separator: hasCjk ? '' : ' ');
    }

    // Fall back to word boundaries.
    final words = trimmed
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.length >= targetChunks) {
      return _balanceUnits(words, targetChunks, separator: ' ');
    }

    // For continuous scripts without spaces (e.g., Khmer/Chinese/Japanese),
    // split evenly by rune count.
    final runes = trimmed.runes.toList();
    if (runes.length <= targetChunks) return [trimmed];
    final step = (runes.length / targetChunks).ceil();
    final List<String> chunks = [];
    for (int i = 0; i < runes.length; i += step) {
      final end = (i + step).clamp(0, runes.length);
      chunks.add(String.fromCharCodes(runes.sublist(i, end)).trim());
    }
    return chunks.where((c) => c.isNotEmpty).toList();
  }

  static List<String> _balanceUnits(
    List<String> units,
    int targetChunks, {
    required String separator,
  }) {
    final totalLen = units.fold<int>(0, (s, u) => s + u.length);
    final idealLen = (totalLen / targetChunks).ceil();
    final List<String> chunks = [];
    final StringBuffer current = StringBuffer();

    for (int i = 0; i < units.length; i++) {
      final unit = units[i];
      final remainingUnits = units.length - i;
      final remainingChunks = targetChunks - chunks.length;

      if (current.isNotEmpty &&
          (current.length + unit.length > idealLen &&
              remainingChunks > 1 &&
              remainingUnits >= remainingChunks)) {
        chunks.add(current.toString().trim());
        current.clear();
      }
      if (current.isNotEmpty) current.write(separator);
      current.write(unit);
    }

    if (current.isNotEmpty) {
      chunks.add(current.toString().trim());
    }
    return chunks;
  }

  /// Formats segments into standard UTF-8 SRT subtitle content.
  static String toSrtString(List<SrtSegment> segments) {
    final buffer = StringBuffer();
    for (int i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final text = seg.displayText.trim();
      buffer.writeln(i + 1);
      buffer.writeln(
        '${SrtSegment.formatSrtTime(seg.startMs)} --> '
        '${SrtSegment.formatSrtTime(seg.endMs)}',
      );
      buffer.writeln(text);
      buffer.writeln();
    }
    return buffer.toString();
  }

  /// Parses an SRT subtitle file into [SrtSegment] items.
  static List<SrtSegment> parseSrt(String srtContent) {
    final normalized = srtContent.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) return [];

    final blocks = normalized.split(RegExp(r'\n{2,}'));
    final List<SrtSegment> result = [];
    int idx = 1;

    final timeRegex = RegExp(
      r'(\d{2}):(\d{2}):(\d{2})[,.](\d{3})\s*-->\s*(\d{2}):(\d{2}):(\d{2})[,.](\d{3})',
    );

    for (final block in blocks) {
      final lines = block
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (lines.length < 2) continue;

      int timeLineIdx = -1;
      RegExpMatch? match;
      for (int i = 0; i < lines.length; i++) {
        final m = timeRegex.firstMatch(lines[i]);
        if (m != null) {
          timeLineIdx = i;
          match = m;
          break;
        }
      }
      if (match == null || timeLineIdx < 0) continue;

      final startMs = _toMillis(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
        int.parse(match.group(4)!),
      );
      final endMs = _toMillis(
        int.parse(match.group(5)!),
        int.parse(match.group(6)!),
        int.parse(match.group(7)!),
        int.parse(match.group(8)!),
      );

      final text = lines.sublist(timeLineIdx + 1).join(' ').trim();
      if (text.isEmpty) continue;

      result.add(
        SrtSegment(
          id: 'seg_${idx}_$startMs',
          index: idx,
          startMs: startMs,
          endMs: endMs > startMs ? endMs : startMs + 1000,
          originalText: text,
          khmerText: text,
        ),
      );
      idx++;
    }

    return result;
  }

  static int _toMillis(int h, int m, int s, int ms) {
    return ((h * 3600 + m * 60 + s) * 1000) + ms;
  }
}
