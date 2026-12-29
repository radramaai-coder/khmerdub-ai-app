import '../models/srt_segment.dart';

/// Utilities for formatting, parsing, and splitting SRT subtitles into
/// short 1–3 second phrases optimized for natural Khmer lip-sync dubbing.
class SrtSegmenter {
  static const int minPhraseMs = 900;
  static const int targetPhraseMs = 2400;
  static const int maxPhraseMs = 3100;

  /// Splits overly long segments (> ~3.1s) into concise 1–3 second phrases
  /// along punctuation or word boundaries while preserving proportional timing.
  static List<SrtSegment> enforceShortPhrases(List<SrtSegment> input) {
    final List<SrtSegment> result = [];
    int runningIndex = 1;

    for (final seg in input) {
      final cleanedOrig = seg.originalText.trim();
      final cleanedKhmer = seg.khmerText.trim();
      final duration = seg.endMs - seg.startMs;

      if (duration <= maxPhraseMs ||
          (cleanedOrig.isEmpty && cleanedKhmer.isEmpty)) {
        result.add(
          seg.copyWith(
            id: 'seg_${runningIndex}_${seg.startMs}',
            index: runningIndex,
            startMs: seg.startMs,
            endMs: seg.endMs > seg.startMs ? seg.endMs : seg.startMs + 1000,
          ),
        );
        runningIndex++;
        continue;
      }

      final numChunks = (duration / targetPhraseMs).ceil().clamp(2, 16);
      final origChunks = _splitTextIntoChunks(cleanedOrig, numChunks);
      final khmerChunks = cleanedKhmer.isNotEmpty
          ? _splitTextIntoChunks(cleanedKhmer, origChunks.length)
          : List<String>.filled(origChunks.length, '');

      final totalChars = origChunks.fold<int>(
        0,
        (sum, c) => sum + (c.isEmpty ? 1 : c.length),
      );

      // Compute balanced durations first so no tail chunk exceeds maxPhraseMs.
      final rawDurs = origChunks.map((c) {
        final w = (c.isEmpty ? 1 : c.length) / totalChars;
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
            endMs: chunkEnd > cursorMs ? chunkEnd : cursorMs + 800,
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

    // Prefer splitting at sentence/clause punctuation first.
    final clauseRegex = RegExp(r'(?<=[.!?។៖,;])\s+');
    final clauses = trimmed
        .split(clauseRegex)
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    if (clauses.length >= targetChunks) {
      return _balanceUnits(clauses, targetChunks, separator: ' ');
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
