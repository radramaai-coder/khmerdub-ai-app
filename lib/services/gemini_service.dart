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
  final bool isSilent;

  const WavAudioChunk({
    required this.index,
    required this.offsetMs,
    required this.durationMs,
    required this.wavBytes,
    this.isSilent = false,
  });
}

/// Compact 10ms RMS energy envelope for ultra-fast acoustic lip-sync snapping.
class SpeechEnvelope {
  final Float32List frameRms;
  final int frameMs;
  final double voiceThreshold;
  final bool hasSpeech;

  const SpeechEnvelope({
    required this.frameRms,
    required this.frameMs,
    required this.voiceThreshold,
    required this.hasSpeech,
  });
}

class GeminiService {
  static const String modelId = AppSettings.geminiModel; // gemini-3.1-flash-lite
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';
  static const int defaultTranscribeChunkSeconds = 60; // Exact 1-minute chunks!
  static const int defaultParallelChunks = 3; // 3x faster concurrent transcription!
  static const int defaultParallelTranslateBatches = 3;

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

  /// Splits a PCM WAV file into smart **~1-minute (`chunkSeconds = 60`)** WAV chunks
  /// in pure Dart (zero FFmpeg overhead) with exact millisecond offsets.
  ///
  /// Accuracy upgrade: if a character is speaking right across the 60.0s mark,
  /// searches within a tight ±3.0s valley window for the quietest 30ms pause so
  /// NO word is ever cut in half at minute boundaries! If the target mark is
  /// already silent, splits at the exact 60.000s mark.
  static List<WavAudioChunk> splitWavIntoChunks(
    Uint8List wavBytes, {
    int chunkSeconds = defaultTranscribeChunkSeconds,
    int minTailSeconds = 5,
    int valleySearchSeconds = 3,
  }) {
    if (wavBytes.length <= 44) {
      throw Exception('ឯកសារសំឡេង WAV ទទេ ឬមិនត្រឹមត្រូវ');
    }

    final riff = String.fromCharCodes(wavBytes.sublist(0, 4));
    final wave = String.fromCharCodes(wavBytes.sublist(8, 12));
    if (riff != 'RIFF' || wave != 'WAVE') {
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
    final valleyRadiusBytes = valleySearchSeconds * bytesPerSecond;
    final canAnalyzePcm16Mono = bitsPerSample == 16 && channels == 1;
    final List<WavAudioChunk> chunks = [];

    int offsetBytes = 0;
    int chunkIdx = 0;
    while (offsetBytes < alignedDataSize) {
      int endBytes = math.min(offsetBytes + chunkBytes, alignedDataSize);
      final remainingAfter = alignedDataSize - endBytes;
      // Merge tiny trailing remainder (< 5s) into this chunk to avoid orphan slivers.
      if (remainingAfter > 0 && remainingAfter < minTailBytes) {
        endBytes = alignedDataSize;
      } else if (endBytes < alignedDataSize &&
          canAnalyzePcm16Mono &&
          valleyRadiusBytes > 0) {
        endBytes = _findQuietValleyByteBoundary(
          bd: bd,
          dataOffset: dataOffset,
          targetRelByte: endBytes,
          minRelByte: math.max(offsetBytes + (bytesPerSecond * 10), endBytes - valleyRadiusBytes),
          maxRelByte: math.min(alignedDataSize - minTailBytes, endBytes + valleyRadiusBytes),
          sampleRate: sampleRate,
        );
      }

      final slice = Uint8List.sublistView(
        wavBytes,
        dataOffset + offsetBytes,
        dataOffset + endBytes,
      );
      final offsetMs = ((offsetBytes / bytesPerSecond) * 1000).round();
      final durationMs = (((endBytes - offsetBytes) / bytesPerSecond) * 1000).round();
      final isSilent = canAnalyzePcm16Mono && _isPcm16SliceSilent(slice);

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
          isSilent: isSilent,
        ),
      );
      offsetBytes = endBytes;
      chunkIdx++;
    }

    return chunks;
  }

  /// Finds the quietest 30ms pause near [targetRelByte] so minute chunks never
  /// split through the middle of a spoken word. Returns [targetRelByte] unchanged
  /// when the target point is already quiet.
  static int _findQuietValleyByteBoundary({
    required ByteData bd,
    required int dataOffset,
    required int targetRelByte,
    required int minRelByte,
    required int maxRelByte,
    required int sampleRate,
  }) {
    final int winSamples = math.max(160, (sampleRate * 0.030).round()); // 30ms
    final int winBytes = winSamples * 2;
    if (maxRelByte <= minRelByte + winBytes) return targetRelByte;

    double rmsAt(int centerRelByte) {
      final start = (centerRelByte - winBytes ~/ 2) & ~1;
      if (start < 0 || dataOffset + start + winBytes > bd.lengthInBytes) {
        return 1.0;
      }
      double sumSq = 0.0;
      // Step by 2 samples (8kHz scan) for ultra-fast valley search.
      int count = 0;
      for (int i = 0; i < winBytes; i += 4) {
        final v = bd.getInt16(dataOffset + start + i, Endian.little) / 32768.0;
        sumSq += v * v;
        count++;
      }
      return count > 0 ? math.sqrt(sumSq / count) : 1.0;
    }

    final targetRms = rmsAt(targetRelByte);
    // Already in a quiet pause/silence -> preserve exact 60.000s boundary!
    if (targetRms <= 0.015) return targetRelByte;

    int bestByte = targetRelByte;
    double bestRms = targetRms;
    final int stepBytes = winBytes; // 30ms hop across ±3s (~200 steps -> <0.5ms)

    for (int pos = minRelByte & ~1; pos <= maxRelByte; pos += stepBytes) {
      final r = rmsAt(pos);
      if (r < bestRms - 1e-4 ||
          ((r - bestRms).abs() <= 1e-4 &&
              (pos - targetRelByte).abs() < (bestByte - targetRelByte).abs())) {
        bestRms = r;
        bestByte = pos;
      }
    }

    // Shift only if we found a clearly quieter pause than mid-word speech.
    if (bestRms < targetRms * 0.65) {
      return bestByte & ~1;
    }
    return targetRelByte;
  }

  /// Fast peak check (<0.2ms per minute) to detect completely silent PCM16 chunks.
  static bool _isPcm16SliceSilent(Uint8List pcmSlice) {
    if (pcmSlice.length < 4) return true;
    final bd = ByteData.sublistView(pcmSlice);
    int peak = 0;
    // Sample every 4th sample (4kHz scan).
    for (int i = 0; i + 1 < pcmSlice.length; i += 8) {
      final v = bd.getInt16(i, Endian.little).abs();
      if (v > peak) {
        peak = v;
        if (peak >= 110) return false; // ~0.0033 normalized amplitude
      }
    }
    return true;
  }

  /// Computes a lightweight 10ms RMS speech envelope from a 16-bit mono WAV chunk
  /// for millisecond-accurate lip-sync onset/offset snapping.
  static SpeechEnvelope computeSpeechEnvelope10ms(
    Uint8List wavBytes, {
    int sampleRate = 16000,
  }) {
    if (wavBytes.length <= 44) {
      return SpeechEnvelope(
        frameRms: Float32List(0),
        frameMs: 10,
        voiceThreshold: 0.02,
        hasSpeech: false,
      );
    }
    final pcmLen = wavBytes.length - 44;
    final bd = ByteData.sublistView(wavBytes, 44);
    final frameSamples = math.max(1, (sampleRate * 0.010).round()); // 10ms
    final frameBytes = frameSamples * 2;
    final numFrames = pcmLen ~/ frameBytes;
    if (numFrames <= 0) {
      return SpeechEnvelope(
        frameRms: Float32List(0),
        frameMs: 10,
        voiceThreshold: 0.02,
        hasSpeech: false,
      );
    }

    final rmsList = Float32List(numFrames);
    for (int f = 0; f < numFrames; f++) {
      final base = f * frameBytes;
      double sumSq = 0.0;
      int count = 0;
      for (int i = 0; i < frameBytes; i += 4) {
        final s = bd.getInt16(base + i, Endian.little) / 32768.0;
        sumSq += s * s;
        count++;
      }
      rmsList[f] = count > 0 ? math.sqrt(sumSq / count) : 0.0;
    }

    final sorted = List<double>.from(rmsList)..sort();
    final noiseFloor = sorted[(sorted.length * 0.20).floor()];
    final speechPeak = sorted[(sorted.length * 0.92).floor()];
    if (speechPeak < 0.008) {
      return SpeechEnvelope(
        frameRms: rmsList,
        frameMs: 10,
        voiceThreshold: 0.02,
        hasSpeech: false,
      );
    }

    final threshold =
        math.max(noiseFloor * 2.2, speechPeak * 0.14).clamp(0.010, 0.085);
    return SpeechEnvelope(
      frameRms: rmsList,
      frameMs: 10,
      voiceThreshold: threshold,
      hasSpeech: true,
    );
  }

  /// Snaps a predicted `(localStartMs, localEndMs)` tightly to the real acoustic
  /// voice onset and offset in [envelope] (within ±500ms) so dubbing locks directly
  /// to character lip movement without clipping consonants or drifting mid-minute.
  static (int startMs, int endMs) snapRangeToSpeechEnvelope({
    required SpeechEnvelope envelope,
    required int localStartMs,
    required int localEndMs,
    required int maxDurationMs,
  }) {
    if (!envelope.hasSpeech || envelope.frameRms.isEmpty) {
      return (localStartMs, localEndMs);
    }
    final rms = envelope.frameRms;
    final fm = envelope.frameMs;
    final n = rms.length;
    final thresh = envelope.voiceThreshold;
    final stayThresh = thresh * 0.62;

    int startFrame = (localStartMs ~/ fm).clamp(0, n - 1);
    int endFrame = (localEndMs ~/ fm).clamp(startFrame, n - 1);

    // 1. STRICT LIP-ONSET ALIGNMENT (NEVER start before the character's mouth opens!):
    // Require 3 consecutive voiced frames so ambient clicks, breaths, or music transients
    // never pull subtitle highlight or Khmer TTS audio early.
    bool isConfirmedOnset(int f) =>
        f < n &&
        rms[f] >= thresh &&
        (f + 1 >= n || rms[f + 1] >= stayThresh) &&
        (f + 2 >= n || rms[f + 2] >= stayThresh);

    if (!isConfirmedOnset(startFrame)) {
      // Currently in leading silence/breath -> advance forward to the EXACT spoken onset frame!
      final maxFwd = math.min(
        n - 1,
        math.min(startFrame + 65, math.max(startFrame, endFrame - 18)),
      );
      for (int f = startFrame; f <= maxFwd; f++) {
        if (isConfirmedOnset(f)) {
          // If the onset frame is borderline (under 1.35x threshold), add a tiny +20ms
          // lip-lock guard so the Khmer voice never enters before the lips visibly open.
          final isBorderline = rms[f] < thresh * 1.35;
          startFrame = isBorderline ? math.min(maxFwd, f + 2) : f;
          break;
        }
      }
    } else {
      // Already mid-word -> only rewind while energy is very strong clear speech
      // (never pull back into quiet breath or pre-speech room tone).
      final minBack = math.max(0, startFrame - 20);
      final strongSpeechThresh = thresh * 1.25;
      int f = startFrame;
      while (f > minBack && rms[f - 1] >= strongSpeechThresh) {
        f--;
      }
      startFrame = f;
    }

    // 2. Refine speech offset (mouth close): ±500ms local search
    if (rms[endFrame] < thresh) {
      final minBack = math.max(startFrame + 25, endFrame - 50);
      for (int f = endFrame; f >= minBack; f--) {
        if (rms[f] >= thresh) {
          endFrame = math.min(n - 1, f + 5); // 50ms natural tail release
          break;
        }
      }
    } else {
      final maxFwd = math.min(n - 1, endFrame + 50);
      int f = endFrame;
      while (f < maxFwd && rms[f + 1] >= stayThresh) {
        f++;
      }
      endFrame = math.min(n - 1, f + 5);
    }

    final int snappedStart = (startFrame * fm).clamp(0, math.max(0, maxDurationMs - 200)).toInt();
    final int snappedEnd = math
        .max(snappedStart + 250, endFrame * fm)
        .clamp(snappedStart + 200, maxDurationMs)
        .toInt();
    return (snappedStart, snappedEnd);
  }

  /// Extracts exact measured acoustic voice-activity windows (`MM:SS.mmm–MM:SS.mmm`)
  /// from [envelope] starting strictly at confirmed voice onset (zero early lead-in!)
  /// so Gemini anchors every spoken sentence directly to the speaker's mouth opening.
  static List<(int startMs, int endMs)> extractAcousticSpeechAnchors(
    SpeechEnvelope envelope, {
    required int chunkDurationMs,
    int minSpeechMs = 200,
    int mergeGapMs = 650,
    int maxAnchors = 32,
  }) {
    if (!envelope.hasSpeech || envelope.frameRms.isEmpty) return const [];
    final rms = envelope.frameRms;
    final fm = envelope.frameMs;
    final n = rms.length;
    final thresh = envelope.voiceThreshold;
    final stayThresh = thresh * 0.65;
    final minFrames = math.max(1, (minSpeechMs / fm).round());
    final maxPauseFrames = math.max(1, (mergeGapMs / fm).round());

    final anchors = <(int startMs, int endMs)>[];
    int? runStart;
    int lastVoiced = -1;
    int voicedCount = 0;

    void flush() {
      if (runStart != null && lastVoiced >= runStart! && voicedCount >= minFrames) {
        // Strict onset: NEVER subtract pre-speech frames before character speaks!
        final sMs = math.max(0, runStart! * fm);
        final eMs = math.min(chunkDurationMs, (lastVoiced + 3) * fm);
        if (eMs - sMs >= minSpeechMs) {
          anchors.add((sMs, eMs));
        }
      }
      runStart = null;
      lastVoiced = -1;
      voicedCount = 0;
    }

    for (int f = 0; f < n; f++) {
      final v = rms[f];
      if (runStart == null) {
        if (v >= thresh) {
          runStart = f;
          lastVoiced = f;
          voicedCount = 1;
        }
      } else {
        if (v >= stayThresh) {
          lastVoiced = f;
          voicedCount++;
        } else if (f - lastVoiced > maxPauseFrames) {
          flush();
        }
      }
    }
    flush();

    if (anchors.length > maxAnchors) {
      return anchors.sublist(0, maxAnchors);
    }
    return anchors;
  }

  /// Splits any segment that accidentally spans across a genuine **1–3+ second
  /// closed-mouth silence pause** (`>= minPauseMs`, default `850ms`) into
  /// separate lip-locked SRT lines:
  /// - Continuous speech (`< 850ms` breaths) stays intact as 1–2 natural phrases.
  /// - Any real `0.85s–3.0s+` pause where the character stops talking breaks
  ///   strictly into a NEW subtitle starting right when their mouth opens again!
  static List<SrtSegment> splitSegmentsOnSilencePauses({
    required SpeechEnvelope envelope,
    required List<SrtSegment> segments,
    required int chunkOffsetMs,
    required int chunkDurationMs,
    int minPauseMs = SrtSegmenter.pauseSplitThresholdMs,
    int minSpeechSideMs = 260,
  }) {
    if (!envelope.hasSpeech || envelope.frameRms.isEmpty || segments.isEmpty) {
      return segments;
    }

    final rms = envelope.frameRms;
    final fm = envelope.frameMs;
    final n = rms.length;
    final thresh = envelope.voiceThreshold;
    final stayThresh = thresh * 0.62;
    final minPauseFrames = math.max(1, (minPauseMs / fm).round());
    final minSideFrames = math.max(1, (minSpeechSideMs / fm).round());

    final List<SrtSegment> result = [];

    for (final seg in segments) {
      final relStart = (seg.startMs - chunkOffsetMs).clamp(0, chunkDurationMs);
      final relEnd = (seg.endMs - chunkOffsetMs).clamp(relStart, chunkDurationMs);
      final spanMs = relEnd - relStart;
      final text = seg.originalText.trim();

      // Short continuous phrases or tiny text cannot legitimately hold a 1s+ internal pause.
      if (spanMs < (minPauseMs + minSpeechSideMs * 2) || text.runes.length < 6) {
        result.add(seg);
        continue;
      }

      final fStart = (relStart ~/ fm).clamp(0, n - 1);
      final fEnd = (relEnd ~/ fm).clamp(fStart, n - 1);

      // Extract distinct speech islands separated by silence >= minPauseFrames (~0.85s+).
      final islands = <(int startFrame, int endFrame)>[];
      int? runStart;
      int lastVoiced = -1;
      int voicedCount = 0;

      void flushIsland() {
        if (runStart != null &&
            lastVoiced >= runStart! &&
            voicedCount >= minSideFrames) {
          islands.add((runStart!, math.min(fEnd, lastVoiced + 4)));
        }
        runStart = null;
        lastVoiced = -1;
        voicedCount = 0;
      }

      for (int f = fStart; f <= fEnd; f++) {
        final v = rms[f];
        if (runStart == null) {
          if (v >= thresh && (f + 1 > fEnd || rms[f + 1] >= stayThresh)) {
            runStart = f;
            lastVoiced = f;
            voicedCount = 1;
          }
        } else {
          if (v >= stayThresh) {
            lastVoiced = f;
            voicedCount++;
          } else if (f - lastVoiced >= minPauseFrames) {
            flushIsland();
          }
        }
      }
      flushIsland();

      // Only 1 continuous speech block (no 1–3s closed-mouth pause) -> keep intact!
      if (islands.length < 2) {
        result.add(seg);
        continue;
      }

      final parts = SrtSegmenter.splitTextIntoParts(text, islands.length);
      if (parts.length != islands.length ||
          parts.any((part) => part.trim().isEmpty)) {
        result.add(seg);
        continue;
      }

      for (int i = 0; i < islands.length; i++) {
        final (isF0, isF1) = islands[i];
        final gStart = chunkOffsetMs + (isF0 * fm);
        final gEnd = math.max(gStart + 250, chunkOffsetMs + (isF1 * fm));
        result.add(
          seg.copyWith(
            id: '${seg.id}_p$i',
            startMs: gStart,
            endMs: gEnd,
            originalText: parts[i].trim(),
          ),
        );
      }
    }

    return result;
  }

  /// Detects active speech islands (`>= minGapSpeechMs`) inside [envelope] that
  /// were NOT covered by any segment in [localSegments] so Pass 2 catch-up can
  /// transcribe every single missed phrase without ever leaving a spoken gap!
  static List<(int startMs, int endMs)> findUncoveredSpeechGaps({
    required SpeechEnvelope envelope,
    required List<SrtSegment> localSegments,
    required int chunkOffsetMs,
    required int chunkDurationMs,
    int minGapSpeechMs = 420,
    int mergeNearbyMs = 900,
    int padMs = 400,
    int maxGapsPerChunk = 4,
  }) {
    if (!envelope.hasSpeech || envelope.frameRms.isEmpty) return const [];

    final rms = envelope.frameRms;
    final fm = envelope.frameMs;
    final n = rms.length;
    final covered = Uint8List(n);

    // Mark covered frames with ±150ms tolerance so tight breath pauses don't re-trigger.
    final int coverMarginFrames = (150 / fm).round();
    for (final seg in localSegments) {
      final relStart = seg.startMs - chunkOffsetMs;
      final relEnd = seg.endMs - chunkOffsetMs;
      if (relEnd <= 0 || relStart >= chunkDurationMs) continue;
      final f0 = ((relStart ~/ fm) - coverMarginFrames).clamp(0, n - 1);
      final f1 = ((relEnd ~/ fm) + coverMarginFrames).clamp(0, n - 1);
      for (int f = f0; f <= f1; f++) {
        covered[f] = 1;
      }
    }

    final activeThresh = envelope.voiceThreshold * 1.15;
    final minFrames = math.max(1, (minGapSpeechMs / fm).round());
    final maxMicroPauseFrames = math.max(1, (220 / fm).round());

    final rawIslands = <(int startMs, int endMs, double energySum)>[];
    int? runStart;
    int lastVoiced = -1;
    int voicedCount = 0;
    double energySum = 0.0;

    void flushIsland() {
      if (runStart != null && lastVoiced >= runStart! && voicedCount >= minFrames) {
        final sMs = runStart! * fm;
        final eMs = math.min(chunkDurationMs, (lastVoiced + 1) * fm);
        if (eMs - sMs >= minGapSpeechMs) {
          rawIslands.add((sMs, eMs, energySum));
        }
      }
      runStart = null;
      lastVoiced = -1;
      voicedCount = 0;
      energySum = 0.0;
    }

    for (int f = 0; f < n; f++) {
      if (covered[f] == 1) {
        flushIsland();
        continue;
      }
      if (rms[f] >= activeThresh) {
        runStart ??= f;
        lastVoiced = f;
        voicedCount++;
        energySum += rms[f];
      } else if (runStart != null && (f - lastVoiced) > maxMicroPauseFrames) {
        flushIsland();
      }
    }
    flushIsland();

    if (rawIslands.isEmpty) return const [];

    // Merge nearby missed islands so one compact catch-up clip covers adjacent phrases.
    final merged = <(int startMs, int endMs, double score)>[];
    for (final isl in rawIslands) {
      if (merged.isEmpty) {
        merged.add(isl);
      } else {
        final prev = merged.last;
        if (isl.$1 <= prev.$2 + mergeNearbyMs) {
          merged[merged.length - 1] = (
            prev.$1,
            math.max(prev.$2, isl.$2),
            prev.$3 + isl.$3,
          );
        } else {
          merged.add(isl);
        }
      }
    }

    // Prioritize strongest/longest missed regions if more than maxGapsPerChunk.
    if (merged.length > maxGapsPerChunk) {
      merged.sort((a, b) => b.$3.compareTo(a.$3));
      merged.removeRange(maxGapsPerChunk, merged.length);
      merged.sort((a, b) => a.$1.compareTo(b.$1));
    }

    return merged.map((g) {
      final paddedStart = math.max(0, g.$1 - padMs);
      final paddedEnd = math.min(chunkDurationMs, g.$2 + padMs);
      return (paddedStart, paddedEnd);
    }).toList();
  }

  /// Slices `[startMs, endMs]` out of a 16-bit mono PCM WAV chunk in pure Dart.
  static Uint8List sliceWavSubRange(
    Uint8List chunkWavBytes, {
    required int startMs,
    required int endMs,
    int sampleRate = 16000,
  }) {
    if (chunkWavBytes.length <= 44) return chunkWavBytes;
    final pcmLen = chunkWavBytes.length - 44;
    final bytesPerSecond = sampleRate * 2;
    final int rawStart = (((startMs / 1000.0) * bytesPerSecond).round() & ~1)
        .clamp(0, pcmLen)
        .toInt();
    final int rawEnd = (((endMs / 1000.0) * bytesPerSecond).round() & ~1)
        .clamp(rawStart, pcmLen)
        .toInt();
    if (rawEnd <= rawStart) return chunkWavBytes;
    final slice = Uint8List.sublistView(
      chunkWavBytes,
      44 + rawStart,
      44 + rawEnd,
    );
    return buildWavBytes(slice, sampleRate: sampleRate, channels: 1, bitsPerSample: 16);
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

    // Auto-refresh any exhausted keys whose cooldown period has elapsed
    final now = DateTime.now();
    bool revivedAny = false;
    var workingKeys = [
      for (final k in keys)
        if (k.isCooldownElapsed(now))
          () {
            revivedAny = true;
            return k.copyWith(
              status: ApiKeyStatus.active,
              clearError: true,
              clearExhaustedAt: true,
            );
          }()
        else
          k,
    ];
    // If every single key is exhausted (none active/inUse), auto-refresh all of them
    // so Gemini never stays permanently stuck on Exhausted.
    if (workingKeys.every((k) => k.status == ApiKeyStatus.exhausted)) {
      revivedAny = true;
      workingKeys = [
        for (final k in workingKeys)
          k.copyWith(
            status: ApiKeyStatus.active,
            clearError: true,
            clearExhaustedAt: true,
          ),
      ];
    }
    if (revivedAny) {
      onKeysUpdated(List<GeminiApiKey>.from(workingKeys));
    }

    final attemptedIds = <String>{};

    while (true) {
      final candidateIdx = _selectNextKeyIndex(workingKeys, attemptedIds);
      if (candidateIdx == -1) {
        throw Exception(
          'Gemini API Key ទាំងអស់បានអស់ Credit ឬមានបញ្ហា (429/403/5xx)។ សូមបន្ថែម Key ថ្មី ឬរង់ចាំបន្តិចដើម្បីឱ្យ Key រីហ្វ្រេសដោយស្វ័យប្រវត្តិ។',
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
              clearExhaustedAt: true,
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
            exhaustedAt: DateTime.now(),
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

  /// Transcribes a 16kHz mono WAV audio file in smart **~1-minute chunks**
  /// with `gemini-3.1-flash-lite` using **3x parallel concurrency**, silence
  /// chunk bypass, deterministic `temperature: 0.0`, and **10ms acoustic speech-envelope
  /// lip-sync snapping** so transcription is ~3x faster and locked to character lip movements!
  ///
  /// Example: a 3-minute video reports live chunk progress `1/3`, `2/3`, `3/3`.
  Future<List<SrtSegment>> transcribeAudio({
    required String audioPath,
    required List<GeminiApiKey> keys,
    required bool autoSwitchKey,
    required KeysUpdatedCallback onKeysUpdated,
    int chunkSeconds = defaultTranscribeChunkSeconds,
    int maxConcurrentChunks = defaultParallelChunks,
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
    final hasAnyAudio = chunks.any((c) => !c.isSilent);

    var latestKeys = List<GeminiApiKey>.from(keys);
    void forwardKeysUpdated(List<GeminiApiKey> updated) {
      latestKeys = updated;
      onKeysUpdated(updated);
    }

    final chunkSegments = List<List<SrtSegment>>.generate(
      totalChunks,
      (_) => <SrtSegment>[],
    );
    int nextChunkIdx = 0;
    Object? firstFatalError;

    Future<void> worker() async {
      while (true) {
        if (firstFatalError != null) return;
        if (isCancelled?.call() == true) {
          firstFatalError = Exception('បានបោះបង់ដំណើរការ');
          return;
        }
        final cIdx = nextChunkIdx++;
        if (cIdx >= totalChunks) return;

        final chunk = chunks[cIdx];
        onChunkProgress?.call(
          cIdx + 1,
          totalChunks,
          chunk.offsetMs,
          chunk.offsetMs + chunk.durationMs,
        );

        // Instant bypass for completely silent chunks when the track has real audio elsewhere!
        if (hasAnyAudio && chunk.isSilent) {
          continue;
        }

        final chunkEndClock = _formatClockMs(chunk.durationMs);
        final base64Audio = base64Encode(chunk.wavBytes);
        final envelope = computeSpeechEnvelope10ms(chunk.wavBytes);
        final anchors = extractAcousticSpeechAnchors(
          envelope,
          chunkDurationMs: chunk.durationMs,
        );
        final anchorGuide = anchors.isEmpty
            ? ''
            : '\nMEASURED ACOUSTIC VOICE WINDOWS (exact waveform clock in this clip): '
                '${anchors.map((a) => '${_formatClockMs(a.$1)}-${_formatClockMs(a.$2)}').join(', ')}\n'
                'Lock every "start" and "end" timestamp strictly to these measured acoustic speech windows (skip any window that is only music/SFX).';

        final prompt = '''
You are a ZERO-OMISSION precision lip-sync subtitle transcriber.
This audio clip is EXACTLY $chunkEndClock long (00:00.000 to $chunkEndClock).$anchorGuide
Transcribe EVERY SINGLE human spoken dialogue line word-for-word from 00:00.000 all the way to $chunkEndClock.
CRITICAL RULES:
1. ZERO OMISSIONS: NEVER skip, summarize, or drop ANY spoken phrase — capture whispers, quick 1-word replies ("Yes", "No", "Wait", "Hey"), emotional exclamations, overlapping back-to-back replies, AND speech near the very end ($chunkEndClock).
2. STRICT LIP-ONSET TIMING (NEVER EARLY!): Wait until the EXACT millisecond the speaker's mouth opens and the FIRST audible spoken syllable begins before setting "start". NEVER start early during pre-speech silence, inhalation, or scene lead-in! Align strictly to the measured acoustic voice windows above within 00:00.000–$chunkEndClock.
3. SKIP PURE NON-SPEECH & SINGING: Omit instrumental music, singing/song lyrics, sound effects, and silence. If no speech exists, return [].
4. SHORT, TIGHT LIP-SYNC PHRASES & STRICT PAUSE/SPEAKER SPLIT:
   - Keep each subtitle line naturally SHORT and crisp (typically 1.0s–3.5s, one short spoken clause per line) so Khmer dubbing fits the character's mouth movement cleanly without dragging.
   - STRICT PAUSE SPLIT: Whenever a character stops speaking / pauses (>= 0.55s), end the current subtitle right when their mouth closes and start a BRAND NEW subtitle only when they open their mouth again!
   - STRICT SPEAKER-SWITCH SPLIT (EVEN WITH 0.0s GAP!): The INSTANT a different character starts speaking (even immediately after the previous speaker with zero pause!), you MUST end the previous subtitle and create a BRAND NEW subtitle starting at the new character's exact first syllable! NEVER combine two different speakers into one subtitle.
5. NO HALLUCINATION: Never repeat the same word/phrase in a loop.
6. 100% ACCURATE SPEAKER GENDER ("male" or "female"): Listen closely to the speaker's actual vocal pitch, chest resonance, vocal-tract timbre, and speaker identity across turns. Adult men, young men, and elderly men MUST be "male"; adult women, young women, girls, and elderly women MUST be "female". Every speaker switch (male → female, female → male, or person A → person B) MUST be its own separate subtitle object with exact "start", "end", and "gender"!
7. Return ONLY a strict JSON array using exact "MM:SS.mmm" timestamps within 00:00.000–$chunkEndClock:
[{"start":"00:01.250","end":"00:05.800","text":"Complete natural spoken dialogue sentence here","gender":"male"}]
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
            'temperature': 0.0,
            'maxOutputTokens': 8192,
            'responseMimeType': 'application/json',
          },
        };

        List<Map<String, dynamic>> parsed = const [];
        Object? lastChunkErr;
        for (int attempt = 0; attempt <= 2; attempt++) {
          if (firstFatalError != null) return;
          if (isCancelled?.call() == true) {
            firstFatalError = Exception('បានបោះបង់ដំណើរការ');
            return;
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
                Duration(milliseconds: 1000 * (attempt + 1) + (cIdx * 200)),
              );
            }
          }
        }
        if (lastChunkErr != null) {
          firstFatalError ??= Exception(
            'Gemini ស្រង់សំឡេងភាគ ${cIdx + 1}/$totalChunks បរាជ័យ៖ '
            '${lastChunkErr.toString().replaceFirst('Exception: ', '')}',
          );
          return;
        }

        void appendParsedItems(
          List<Map<String, dynamic>> items, {
          required int subOffsetMs,
          required int subDurationMs,
          required List<SrtSegment> target,
          bool skipIfAlreadyCovered = false,
        }) {
          for (final item in items) {
            final text = (item['text'] as String? ?? '').trim();
            if (text.isEmpty ||
                SrtSegmenter.isNonSpeechCue(text) ||
                SrtSegmenter.isHallucinationRepetition(text)) {
              continue;
            }

            final rawStart = parseTimestampMs(
              item['start'] ?? item['start_ms'],
              maxChunkMs: subDurationMs,
            );
            final rawEnd = parseTimestampMs(
              item['end'] ?? item['end_ms'],
              maxChunkMs: subDurationMs,
            );
            if (rawStart == null) continue;

            final int subStart =
                rawStart.clamp(0, math.max(0, subDurationMs - 120)).toInt();
            final int fallbackEnd = math.min(subDurationMs, subStart + 1800);
            final int subEnd = (rawEnd != null && rawEnd > subStart)
                ? rawEnd.clamp(subStart + 220, subDurationMs).toInt()
                : fallbackEnd;

            final int initialLocalStart = subOffsetMs + subStart;
            final int initialLocalEnd =
                math.min(chunk.durationMs, subOffsetMs + subEnd);

            // Acoustic lip-sync snapping: locks LLM timestamp to real speech onset/offset!
            final (localStart, localEnd) = snapRangeToSpeechEnvelope(
              envelope: envelope,
              localStartMs: initialLocalStart,
              localEndMs: initialLocalEnd,
              maxDurationMs: chunk.durationMs,
            );

            final int globalStartMs = chunk.offsetMs + localStart;
            final int globalEndMs = chunk.offsetMs + localEnd;
            if (globalEndMs <= globalStartMs) continue;

            if (skipIfAlreadyCovered) {
              final overlapsExisting = target.any((existing) {
                final overlapStart = math.max(existing.startMs, globalStartMs);
                final overlapEnd = math.min(existing.endMs, globalEndMs);
                final overlapMs = overlapEnd - overlapStart;
                return overlapMs > 220 ||
                    (overlapMs > 0 &&
                        overlapMs >= (globalEndMs - globalStartMs) * 0.45);
              });
              if (overlapsExisting) continue;
            }

            target.add(
              SrtSegment(
                id: 'seg_${cIdx}_${target.length}_$globalStartMs',
                index: 0,
                startMs: globalStartMs,
                endMs: globalEndMs,
                originalText: text,
                khmerText: '',
                gender: SpeakerGender.fromString(item['gender'] as String?),
              ),
            );
          }
        }

        final localSegments = <SrtSegment>[];
        appendParsedItems(
          parsed,
          subOffsetMs: 0,
          subDurationMs: chunk.durationMs,
          target: localSegments,
        );

        // PASS 2 ZERO-SKIP ACOUSTIC GAP CATCH-UP:
        // Check 10ms speech envelope for ANY voiced dialogue islands missed in Pass 1!
        final missedGaps = findUncoveredSpeechGaps(
          envelope: envelope,
          localSegments: localSegments,
          chunkOffsetMs: chunk.offsetMs,
          chunkDurationMs: chunk.durationMs,
        );
        for (final (gapStartMs, gapEndMs) in missedGaps) {
          if (firstFatalError != null || isCancelled?.call() == true) break;
          final gapDurMs = gapEndMs - gapStartMs;
          if (gapDurMs < 400) continue;

          try {
            final gapWav = sliceWavSubRange(
              chunk.wavBytes,
              startMs: gapStartMs,
              endMs: gapEndMs,
            );
            final gapEndClock = _formatClockMs(gapDurMs);
            final catchUpPrompt = '''
You are a ZERO-OMISSION speech recovery transcriber.
This short clip is EXACTLY $gapEndClock long (00:00.000 to $gapEndClock).
Listen very carefully for ANY human spoken dialogue (including soft, whispered, fast, or 1–2 word utterances) that may have been missed.
Identify speaker gender ("male" or "female") strictly from their vocal pitch, chest resonance, and vocal-tract timbre, and set "start" strictly when their first spoken syllable begins (never early).
If the clip contains ONLY background music, singing, sound effects, or silence with zero spoken dialogue, return [].
Otherwise return ONLY a strict JSON array with exact "MM:SS.mmm" timestamps within 00:00.000–$gapEndClock:
[{"start":"00:00.300","end":"00:01.400","text":"Missed spoken line","gender":"female"}]
''';
            final gapBody = {
              'contents': [
                {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'audio/wav',
                        'data': base64Encode(gapWav),
                      },
                    },
                    {'text': catchUpPrompt},
                  ],
                },
              ],
              'generationConfig': {
                'temperature': 0.0,
                'maxOutputTokens': 2048,
                'responseMimeType': 'application/json',
              },
            };
            final rawGapText = await generateContentWithFailover(
              keys: latestKeys,
              autoSwitchKey: autoSwitchKey,
              requestBody: gapBody,
              onKeysUpdated: forwardKeysUpdated,
            );
            final gapItems = _extractJsonList(rawGapText);
            appendParsedItems(
              gapItems,
              subOffsetMs: gapStartMs,
              subDurationMs: gapDurMs,
              target: localSegments,
              skipIfAlreadyCovered: true,
            );
          } catch (_) {
            // Never discard a completed Pass 1 chunk if a secondary gap check fails transiently.
          }
        }

        // Enforce strict 1–3s closed-mouth pause split using the measured 10ms speech envelope!
        chunkSegments[cIdx] = splitSegmentsOnSilencePauses(
          envelope: envelope,
          segments: localSegments,
          chunkOffsetMs: chunk.offsetMs,
          chunkDurationMs: chunk.durationMs,
        );
      }
    }

    final workerCount = math.max(1, math.min(maxConcurrentChunks, totalChunks));
    await Future.wait(List.generate(workerCount, (_) => worker()));

    if (firstFatalError != null) {
      throw firstFatalError!;
    }

    final List<SrtSegment> collectedSegments = [];
    int runningId = 1;
    for (final list in chunkSegments) {
      for (final seg in list) {
        collectedSegments.add(
          seg.copyWith(
            id: 'seg_${runningId}_${seg.startMs}',
            index: runningId,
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

  /// Translates ALL pending SRT segments into natural spoken Khmer in fast
  /// **parallel 20-line JSON batches** using `gemini-3.1-flash-lite`, with
  /// automatic missing-line catch-up passes so NO spoken dialogue line is ever
  /// left untranslated (`បកប្រែអស់ 100% គ្រប់ឃ្លា`).
  Future<List<SrtSegment>> translateSegmentsToKhmer({
    required List<SrtSegment> segments,
    required List<GeminiApiKey> keys,
    required bool autoSwitchKey,
    required KeysUpdatedCallback onKeysUpdated,
    int maxConcurrentBatches = defaultParallelTranslateBatches,
    void Function(int completed, int total, List<SrtSegment> partial)?
        onBatchCompleted,
  }) async {
    final cleanedInput = SrtSegmenter.filterNonSpeechSegments(segments);
    if (cleanedInput.isEmpty) return [];

    final List<SrtSegment> translated = List<SrtSegment>.from(cleanedInput);
    final Set<int> droppedListIndices = {};
    var latestKeys = List<GeminiApiKey>.from(keys);
    void forwardKeysUpdated(List<GeminiApiKey> updated) {
      latestKeys = updated;
      onKeysUpdated(updated);
    }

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

    // Pass 0: main translation in parallel 20-line batches (~3x faster!).
    // Passes 1–2: automatic catch-up passes (10-line batches) for any missed lines!
    for (int pass = 0; pass < 3; pass++) {
      final pendingIndices = findUntranslatedIndices();
      if (pendingIndices.isEmpty) break;

      final int batchSize = pass == 0 ? 20 : 10;
      final List<List<int>> batches = [];
      for (int offset = 0; offset < pendingIndices.length; offset += batchSize) {
        batches.add(
          pendingIndices.sublist(
            offset,
            (offset + batchSize).clamp(0, pendingIndices.length),
          ),
        );
      }

      int nextBatch = 0;
      Object? firstBatchError;

      Future<void> runBatchWorker() async {
        while (true) {
          if (firstBatchError != null) return;
          final bIdx = nextBatch++;
          if (bIdx >= batches.length) return;

          final sliceIndices = batches[bIdx];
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
2. NATURAL COMPLETE KHMER & LIP-SYNC DURATION: Translate the full meaning faithfully into smooth, expressive, complete spoken Khmer sentences (avoid cutting or over-abbreviating important details) while matching the natural spoken pace to each line's `duration_ms`:
   - If `duration_ms` < 1200ms: concise natural 1–4 spoken Khmer words.
   - If `duration_ms` >= 1200ms: full, natural, complete spoken Khmer sentence that flows smoothly for Edge TTS dubbing without dragging past `duration_ms`.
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

          try {
            final rawText = await generateContentWithFailover(
              keys: latestKeys,
              autoSwitchKey: autoSwitchKey,
              requestBody: body,
              onKeysUpdated: forwardKeysUpdated,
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

            final bool canUsePositionalFallback =
                items.length == sliceIndices.length;

            for (int pos = 0; pos < sliceIndices.length; pos++) {
              final listIdx = sliceIndices[pos];
              final seg = translated[listIdx];
              String? khmer = khmerByIndex[seg.index];
              if (khmer == null && canUsePositionalFallback) {
                final rawItem = items[pos];
                khmer = (rawItem['khmer'] as String? ??
                        rawItem['text'] as String? ??
                        '')
                    .trim();
              }

              if (khmer == null) continue;
              if (khmer.isEmpty || SrtSegmenter.isNonSpeechCue(khmer)) {
                droppedListIndices.add(listIdx);
                translated[listIdx] = seg.copyWith(originalText: '', khmerText: '');
              } else if (SrtSegmenter.isHallucinationRepetition(khmer)) {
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
            onBatchCompleted?.call(
              doneCount.clamp(0, totalActive),
              totalActive > 0 ? totalActive : translated.length,
              List<SrtSegment>.from(translated),
            );
          } catch (e) {
            firstBatchError ??= e;
            return;
          }
        }
      }

      final concurrency =
          pass == 0 ? math.max(1, math.min(maxConcurrentBatches, batches.length)) : 1;
      await Future.wait(List.generate(concurrency, (_) => runBatchWorker()));
      if (firstBatchError != null) {
        throw firstBatchError!;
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
