import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/srt_segment.dart';
import 'srt_segmenter.dart';

/// Detailed multi-feature acoustic analysis result for a spoken segment.
class GenderAcousticResult {
  final SpeakerGender gender;

  /// `0.0` (ambiguous / noisy / overlap zone) to `1.0` (crystal-clear certainty).
  final double confidence;

  /// Weighted median fundamental frequency (Hz) from YIN CMNDF pitch tracking.
  final double medianF0Hz;

  /// Vocal-tract spectral centroid (Hz) over voiced speech frames.
  final double spectralCentroidHz;

  /// Number of cleanly voiced speech frames analyzed.
  final int voicedFrames;

  const GenderAcousticResult({
    required this.gender,
    required this.confidence,
    required this.medianF0Hz,
    required this.spectralCentroidHz,
    required this.voicedFrames,
  });
}

/// High-Precision Hybrid Gender AI Classifier (`[ប្រុស]` vs `[ស្រី]`).
///
/// Combines three orthogonal vocal-tract & pitch cues off the UI thread via [Isolate.run]:
/// 1. **80 Hz High-Pass Pre-Filter** to remove room rumble & low-end BGM boom.
/// 2. **YIN CMNDF Pitch Estimator** with first-minimum selection & parabolic interpolation
///    — eliminates the classic autocorrelation octave-doubling bug (calling deep men "female").
/// 3. **Vocal-Tract Formant Spectral Classifier** (chest `120–320 Hz` vs female upper
///    formant brightness `1250–3200 Hz` + spectral centroid) to resolve the `150–185 Hz`
///    young-male / husky-female overlap zone accurately.
/// 4. **Multi-Modal Fusion**: When `hasNeuralPrior == true` (Gemini listened to the audio),
///    never blindly overwrites Gemini on ambiguous/music-heavy lines; only overrides when
///    acoustic YIN + formant certainty is unmistakable (`confidence >= 0.78`, `voicedFrames >= 4`).
class GenderAiService {
  static const int _sampleRate = 16000;
  static const double _femalePitchCenterHz = 168.0;

  static const List<double> _probeFreqsHz = <double>[
    95, 125, 155, // True male chest / fundamental resonance band (indices 0..2)
    220, 380, 620, 900, // Female F0 & mid formant band (indices 3..6)
    1250, 1650, 2150, 2650, 3200, // Upper formant / female brightness band (indices 7..11)
  ];

  /// Returns the local directory reserved for optional custom Gender AI ONNX weights.
  Future<Directory> getModelDirectory() async {
    final docDir = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docDir.path, 'models', 'gender_ai'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Checks whether an optional ONNX gender classifier file is installed locally.
  Future<({bool hasCustomOnnx, int sizeBytes, String? path})> inspectModel() async {
    final dir = await getModelDirectory();
    if (!await dir.exists()) {
      return (hasCustomOnnx: false, sizeBytes: 0, path: null);
    }
    int totalBytes = 0;
    String? onnxPath;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) {
        final len = await entity.length();
        totalBytes += len;
        if (entity.path.toLowerCase().endsWith('.onnx')) {
          onnxPath = entity.path;
        }
      }
    }
    return (
      hasCustomOnnx: onnxPath != null,
      sizeBytes: totalBytes,
      path: onnxPath,
    );
  }

  /// Classifies speaker gender (`[ប្រុស]` / `[ស្រី]`) and optionally splits
  /// any segment where the speaker switches mid-dialogue (`Male ↔ Female`, even
  /// with 0ms pause!) off the main UI thread using [Isolate.run].
  ///
  /// When [hasNeuralPrior] is `true` (segments came from Gemini Audio), fuses
  /// Gemini's multimodal audio gender with high-certainty acoustic YIN + formant
  /// verification instead of blindly overwriting ambiguous/noisy lines.
  Future<List<SrtSegment>> detectGendersForSegments({
    required String wav16kPath,
    required List<SrtSegment> segments,
    bool hasNeuralPrior = false,
    bool splitOnSpeakerChanges = true,
  }) async {
    if (segments.isEmpty) return [];
    final file = File(wav16kPath);
    if (!await file.exists()) {
      return segments;
    }

    final workingInput = List<SrtSegment>.from(segments);

    return Isolate.run<List<SrtSegment>>(() {
      final bytes = File(wav16kPath).readAsBytesSync();
      final pcmSamples = _extractPcm16Samples(bytes);
      if (pcmSamples.isEmpty) {
        return workingInput;
      }

      // Stage 1: Split any segment where a character switches mid-dialogue (Male ↔ Female)
      // even when there is ZERO silence pause between them!
      final splitSegments = splitOnSpeakerChanges
          ? splitSegmentsBySpeakerChangePcm(
              pcmSamples: pcmSamples,
              segments: workingInput,
              sampleRate: _sampleRate,
            )
          : workingInput;

      // Stage 2: High-precision YIN + Formant gender classification & neural fusion
      final analyses =
          List<GenderAcousticResult?>.generate(splitSegments.length, (i) {
        final seg = splitSegments[i];
        final startSample = ((seg.startMs / 1000.0) * _sampleRate)
            .round()
            .clamp(0, pcmSamples.length);
        final endSample = ((seg.endMs / 1000.0) * _sampleRate)
            .round()
            .clamp(startSample, pcmSamples.length);
        if (endSample - startSample < 640) return null;

        final slice = pcmSamples.sublist(startSample, endSample);
        return analyzeVoiceFeatures(slice, sampleRate: _sampleRate);
      });

      final resolved = List<SpeakerGender>.generate(splitSegments.length, (i) {
        return fuseGenderPrediction(
          priorGender: splitSegments[i].gender,
          acoustic: analyses[i],
          hasNeuralPrior: hasNeuralPrior,
        );
      });

      // Stage 3: Anti-flicker context continuity smoothing so short or ambiguous
      // emotional lines never bounce erratically (M → F → M / F → M → F) mid-turn.
      for (int i = 1; i + 1 < resolved.length; i++) {
        final a = analyses[i];
        final cur = splitSegments[i];
        final durMs = cur.endMs - cur.startMs;
        final gapPrev = cur.startMs - splitSegments[i - 1].endMs;
        final gapNext = splitSegments[i + 1].startMs - cur.endMs;
        final ambiguousConf = a == null || a.confidence < 0.58;
        if (ambiguousConf &&
            durMs <= 1150 &&
            gapPrev <= 700 &&
            gapNext <= 700 &&
            resolved[i - 1] == resolved[i + 1] &&
            resolved[i] != resolved[i - 1]) {
          final prevConf =
              analyses[i - 1]?.confidence ?? (hasNeuralPrior ? 0.8 : 0.0);
          final nextConf =
              analyses[i + 1]?.confidence ?? (hasNeuralPrior ? 0.8 : 0.0);
          if (prevConf >= 0.62 && nextConf >= 0.62) {
            resolved[i] = resolved[i - 1];
          }
        }
      }

      return List<SrtSegment>.generate(splitSegments.length, (i) {
        final seg = splitSegments[i];
        return seg.copyWith(
          id: 'seg_${i + 1}_${seg.startMs}',
          index: i + 1,
          gender: resolved[i],
        );
      });
    });
  }

  /// Splits any segment in [segments] that contains a real back-to-back speaker
  /// switch (`Male ↔ Female`, even with 0ms gap!) into separate lip-locked
  /// [SrtSegment] items so every character gets their exact own subtitle & voice.
  static List<SrtSegment> splitSegmentsBySpeakerChangePcm({
    required List<double> pcmSamples,
    required List<SrtSegment> segments,
    int sampleRate = 16000,
    int minSegmentDurationMs = 1300,
  }) {
    if (pcmSamples.isEmpty || segments.isEmpty) return segments;

    final List<SrtSegment> out = [];
    for (final seg in segments) {
      final spanMs = seg.endMs - seg.startMs;
      final origText = seg.originalText.trim();
      final khText = seg.khmerText.trim();
      final primaryLen = origText.isNotEmpty ? origText.runes.length : khText.runes.length;

      if (spanMs < minSegmentDurationMs || primaryLen < 8) {
        out.add(seg);
        continue;
      }

      final startSample = ((seg.startMs / 1000.0) * sampleRate)
          .round()
          .clamp(0, pcmSamples.length);
      final endSample = ((seg.endMs / 1000.0) * sampleRate)
          .round()
          .clamp(startSample, pcmSamples.length);
      if (endSample - startSample < (sampleRate * 1.2).round()) {
        out.add(seg);
        continue;
      }

      final slice = pcmSamples.sublist(startSample, endSample);
      final turns = detectSpeakerTurns(slice, sampleRate: sampleRate);
      if (turns.length < 2) {
        out.add(seg);
        continue;
      }

      final origParts = origText.isNotEmpty
          ? SrtSegmenter.splitTextIntoParts(origText, turns.length)
          : List<String>.filled(turns.length, '');
      final khParts = khText.isNotEmpty
          ? SrtSegmenter.splitTextIntoParts(khText, turns.length)
          : List<String>.filled(turns.length, '');

      if (origText.isNotEmpty &&
          (origParts.length != turns.length ||
              origParts.any((p) => p.trim().isEmpty))) {
        out.add(seg);
        continue;
      }

      for (int t = 0; t < turns.length; t++) {
        final turn = turns[t];
        final gStart = (seg.startMs + turn.startMs).clamp(seg.startMs, seg.endMs - 200);
        final gEnd = (seg.startMs + turn.endMs).clamp(gStart + 250, seg.endMs);
        out.add(
          seg.copyWith(
            id: '${seg.id}_spk$t',
            startMs: gStart,
            endMs: gEnd,
            originalText: t < origParts.length ? origParts[t].trim() : '',
            khmerText: t < khParts.length ? khParts[t].trim() : '',
            gender: turn.gender,
          ),
        );
      }
    }

    return List<SrtSegment>.generate(out.length, (i) {
      final seg = out[i];
      return seg.copyWith(
        id: 'seg_${i + 1}_${seg.startMs}',
        index: i + 1,
      );
    });
  }

  /// Detects sustained speaker-gender turns (`Male ↔ Female`) inside a single
  /// audio slice using 80Hz high-pass + YIN CMNDF pitch + Goertzel formant cues.
  ///
  /// Requires at least [minVoicedFramesPerTurn] consecutive voiced frames,
  /// [minTurnMs] duration, AND a clear fundamental shift (`>= 42 Hz`) to reject
  /// single-speaker emotional intonation changes.
  static List<({int startMs, int endMs, SpeakerGender gender, double medianF0Hz})>
      detectSpeakerTurns(
    List<double> samples, {
    int sampleRate = 16000,
    int minTurnMs = 420,
    int minVoicedFramesPerTurn = 4,
    double minPitchDeltaHz = 42.0,
  }) {
    const int halfWindow = 256;
    final int minLag = math.max(16, (sampleRate / 360.0).floor());
    final int maxLag = (sampleRate / 70.0).ceil();
    final int frameLen = halfWindow + maxLag + 2;
    final int hopSize = math.max(160, (sampleRate * 0.050).round()); // 50ms step

    if (samples.length < frameLen * 4) return const [];

    // 80 Hz high-pass filter
    final filtered = Float64List(samples.length);
    const double hpAlpha = 0.968;
    double prevX = samples[0];
    double prevY = 0.0;
    for (int i = 0; i < samples.length; i++) {
      final x = samples[i];
      final y = hpAlpha * (prevY + x - prevX);
      filtered[i] = y;
      prevX = x;
      prevY = y;
    }

    const int specN = 256;
    final goertzelCoeff = Float64List(_probeFreqsHz.length);
    for (int b = 0; b < _probeFreqsHz.length; b++) {
      final omega = 2.0 * math.pi * _probeFreqsHz[b] / sampleRate;
      goertzelCoeff[b] = 2.0 * math.cos(omega);
    }

    final diff = Float64List(maxLag + 1);
    final cmndf = Float64List(maxLag + 1);
    final frames = <({int timeMs, double f0, double score})>[];

    for (int offset = 0; offset + frameLen <= filtered.length; offset += hopSize) {
      double energy = 0.0;
      for (int i = 0; i < halfWindow; i++) {
        final v = filtered[offset + i];
        energy += v * v;
      }
      final rms = math.sqrt(energy / halfWindow);
      if (rms < 0.015) continue;

      double runningSum = 0.0;
      cmndf[0] = 1.0;
      for (int tau = 1; tau <= maxLag; tau++) {
        double sumSq = 0.0;
        for (int j = 0; j < halfWindow; j += 2) {
          final delta = filtered[offset + j] - filtered[offset + j + tau];
          sumSq += delta * delta;
        }
        diff[tau] = sumSq;
        runningSum += sumSq;
        cmndf[tau] = runningSum > 1e-12 ? (sumSq * tau / runningSum) : 1.0;
      }

      int bestTau = -1;
      double bestDip = 1.0;
      for (int tau = minLag; tau <= maxLag; tau++) {
        if (cmndf[tau] < 0.16) {
          while (tau + 1 <= maxLag && cmndf[tau + 1] < cmndf[tau]) {
            tau++;
          }
          bestTau = tau;
          bestDip = cmndf[tau];
          break;
        }
      }
      if (bestTau < 0) {
        for (int tau = minLag; tau <= maxLag; tau++) {
          if (cmndf[tau] < bestDip) {
            bestDip = cmndf[tau];
            bestTau = tau;
          }
        }
        if (bestDip > 0.26) continue;
      }

      double refinedTau = bestTau.toDouble();
      if (bestTau > minLag && bestTau < maxLag) {
        final s0 = cmndf[bestTau - 1];
        final s1 = cmndf[bestTau];
        final s2 = cmndf[bestTau + 1];
        final denom = 2.0 * (s0 - 2.0 * s1 + s2);
        if (denom.abs() > 1e-9) {
          refinedTau = bestTau + ((s0 - s2) / denom).clamp(-0.5, 0.5);
        }
      }
      final f0 = sampleRate / refinedTau;
      if (f0 < 70.0 || f0 > 360.0) continue;

      double chestE = 0.0;
      double upperE = 0.0;
      double wCentroid = 0.0;
      double specE = 0.0;
      for (int b = 0; b < _probeFreqsHz.length; b++) {
        final coeff = goertzelCoeff[b];
        double s1 = 0.0;
        double s2 = 0.0;
        for (int i = 0; i < specN; i++) {
          final s0 = filtered[offset + i] + coeff * s1 - s2;
          s2 = s1;
          s1 = s0;
        }
        final mag = math.sqrt(math.max(0.0, s1 * s1 + s2 * s2 - coeff * s1 * s2));
        if (b <= 2) {
          chestE += mag;
        } else if (b >= 7) {
          upperE += mag;
        }
        wCentroid += _probeFreqsHz[b] * mag;
        specE += mag;
      }

      final centroidHz = specE > 1e-9 ? (wCentroid / specE) : 500.0;
      final ratio = upperE / (chestE + 1e-9);
      final f0Score = ((f0 - _femalePitchCenterHz) / 36.0).clamp(-1.0, 1.0);
      final cScore = ((centroidHz - 500.0) / 350.0).clamp(-1.0, 1.0);
      final rScore = ((math.log(ratio + 1e-6) - (-0.10)) / 1.5).clamp(-1.0, 1.0);
      final combined = (0.75 * f0Score) + (0.25 * (0.45 * cScore + 0.55 * rScore));

      frames.add((
        timeMs: ((offset / sampleRate) * 1000.0).round(),
        f0: f0,
        score: combined,
      ));
    }

    if (frames.length < minVoicedFramesPerTurn * 2) return const [];

    // 3-frame smoothing kills isolated pitch glitches.
    final smoothedGender = List<SpeakerGender>.generate(frames.length, (i) {
      final a = frames[math.max(0, i - 1)].score;
      final b = frames[i].score;
      final c = frames[math.min(frames.length - 1, i + 1)].score;
      final avg = (a + b + c) / 3.0;
      return avg >= 0.0 ? SpeakerGender.female : SpeakerGender.male;
    });

    // Group consecutive runs of identical smoothed gender.
    final runs = <({int startIdx, int endIdx, SpeakerGender gender})>[];
    int runStart = 0;
    for (int i = 1; i < smoothedGender.length; i++) {
      if (smoothedGender[i] != smoothedGender[runStart]) {
        runs.add((startIdx: runStart, endIdx: i - 1, gender: smoothedGender[runStart]));
        runStart = i;
      }
    }
    runs.add((
      startIdx: runStart,
      endIdx: smoothedGender.length - 1,
      gender: smoothedGender[runStart],
    ));

    // Keep only substantive speaker runs (>= minVoicedFramesPerTurn & >= minTurnMs)
    // and merge adjacent runs of the same gender.
    double medianF0Of(int i0, int i1) {
      final vals = [for (int k = i0; k <= i1; k++) frames[k].f0]..sort();
      return vals[vals.length ~/ 2];
    }

    final mergedTurns =
        <({int startMs, int endMs, SpeakerGender gender, double medianF0Hz, int frameCount})>[];
    for (final run in runs) {
      final count = (run.endIdx - run.startIdx) + 1;
      final sMs = frames[run.startIdx].timeMs;
      final eMs = frames[run.endIdx].timeMs + 50;
      if (count < minVoicedFramesPerTurn || (eMs - sMs) < minTurnMs) {
        continue;
      }
      final f0Med = medianF0Of(run.startIdx, run.endIdx);
      if (mergedTurns.isEmpty) {
        mergedTurns.add((
          startMs: sMs,
          endMs: eMs,
          gender: run.gender,
          medianF0Hz: f0Med,
          frameCount: count,
        ));
      } else {
        final prev = mergedTurns.last;
        final pitchDelta = (f0Med - prev.medianF0Hz).abs();
        if (prev.gender == run.gender || pitchDelta < minPitchDeltaHz) {
          mergedTurns[mergedTurns.length - 1] = (
            startMs: prev.startMs,
            endMs: eMs,
            gender: prev.frameCount >= count ? prev.gender : run.gender,
            medianF0Hz: (prev.medianF0Hz + f0Med) * 0.5,
            frameCount: prev.frameCount + count,
          );
        } else {
          mergedTurns.add((
            startMs: sMs, // Strict onset: starts right on the new speaker's first voiced frame!
            endMs: eMs,
            gender: run.gender,
            medianF0Hz: f0Med,
            frameCount: count,
          ));
        }
      }
    }

    return mergedTurns
        .map(
          (t) => (
            startMs: t.startMs,
            endMs: t.endMs,
            gender: t.gender,
            medianF0Hz: t.medianF0Hz,
          ),
        )
        .toList();
  }

  /// Fuses a neural audio prior (e.g. Gemini) with acoustic YIN + formant analysis.
  ///
  /// - When [hasNeuralPrior] is `false` (Offline Sherpa-ONNX): trusts acoustic analysis.
  /// - When [hasNeuralPrior] is `true` (Gemini Audio): trusts Gemini in ambiguous/overlap
  ///   zones (`140–202 Hz` or noisy BGM) and only overrides when acoustic YIN + formant
  ///   analysis has unmistakable certainty (`confidence >= 0.78`, `voicedFrames >= 4`,
  ///   and clear F0 `< 138 Hz` for male or `>= 205 Hz` for female).
  static SpeakerGender fuseGenderPrediction({
    required SpeakerGender priorGender,
    required GenderAcousticResult? acoustic,
    required bool hasNeuralPrior,
  }) {
    if (acoustic == null) return priorGender;
    if (!hasNeuralPrior) return acoustic.gender;

    if (acoustic.gender == priorGender) {
      return priorGender;
    }

    final bool unmistakableMale = acoustic.gender == SpeakerGender.male &&
        acoustic.medianF0Hz < 138.0 &&
        acoustic.confidence >= 0.78 &&
        acoustic.voicedFrames >= 4;
    final bool unmistakableFemale = acoustic.gender == SpeakerGender.female &&
        acoustic.medianF0Hz >= 205.0 &&
        acoustic.confidence >= 0.78 &&
        acoustic.voicedFrames >= 4;

    if (unmistakableMale || unmistakableFemale) {
      return acoustic.gender;
    }
    return priorGender;
  }

  /// Multi-feature acoustic gender classifier combining:
  /// - 80 Hz high-pass rumble removal,
  /// - YIN CMNDF fundamental pitch (octave-error resistant),
  /// - Vocal-tract formant brightness & spectral centroid.
  static GenderAcousticResult? analyzeVoiceFeatures(
    List<double> samples, {
    int sampleRate = 16000,
  }) {
    const int halfWindow = 256; // 16ms YIN integration window
    final int minLag = math.max(16, (sampleRate / 360.0).floor()); // ~360 Hz max
    final int maxLag = (sampleRate / 70.0).ceil(); // ~70 Hz min
    final int frameLen = halfWindow + maxLag + 2; // ~31ms @ 16kHz

    if (samples.length < frameLen) return null;

    // 1st-order ~80 Hz high-pass filter to strip low rumble / BGM bass drum.
    final filtered = Float64List(samples.length);
    const double hpAlpha = 0.968;
    double prevX = samples[0];
    double prevY = 0.0;
    for (int i = 0; i < samples.length; i++) {
      final x = samples[i];
      final y = hpAlpha * (prevY + x - prevX);
      filtered[i] = y;
      prevX = x;
      prevY = y;
    }

    final int availableSpan = filtered.length - frameLen;
    final int hopSize = math.max(240, availableSpan ~/ 32);

    // Precompute Goertzel coefficients for vocal-tract formant probes.
    const int specN = 256;
    final goertzelCoeff = Float64List(_probeFreqsHz.length);
    for (int b = 0; b < _probeFreqsHz.length; b++) {
      final omega = 2.0 * math.pi * _probeFreqsHz[b] / sampleRate;
      goertzelCoeff[b] = 2.0 * math.cos(omega);
    }

    final f0Samples = <(double f0, double weight)>[];
    final diff = Float64List(maxLag + 1);
    final cmndf = Float64List(maxLag + 1);

    double totalChestEnergy = 0.0;
    double totalUpperEnergy = 0.0;
    double weightedCentroidSum = 0.0;
    double totalSpecEnergy = 0.0;

    for (int offset = 0; offset + frameLen <= filtered.length; offset += hopSize) {
      double energy = 0.0;
      for (int i = 0; i < halfWindow; i++) {
        final v = filtered[offset + i];
        energy += v * v;
      }
      final rms = math.sqrt(energy / halfWindow);
      if (rms < 0.015) continue; // Skip silence / unvoiced noise

      // Compute YIN difference function d(tau) & CMNDF d'(tau)
      double runningSum = 0.0;
      cmndf[0] = 1.0;
      for (int tau = 1; tau <= maxLag; tau++) {
        double sumSq = 0.0;
        for (int j = 0; j < halfWindow; j += 2) {
          final delta = filtered[offset + j] - filtered[offset + j + tau];
          sumSq += delta * delta;
        }
        diff[tau] = sumSq;
        runningSum += sumSq;
        cmndf[tau] = runningSum > 1e-12 ? (sumSq * tau / runningSum) : 1.0;
      }

      // YIN first-minimum selection (rejects subharmonic halving AND harmonic doubling!)
      int bestTau = -1;
      double bestDip = 1.0;
      for (int tau = minLag; tau <= maxLag; tau++) {
        if (cmndf[tau] < 0.16) {
          while (tau + 1 <= maxLag && cmndf[tau + 1] < cmndf[tau]) {
            tau++;
          }
          bestTau = tau;
          bestDip = cmndf[tau];
          break;
        }
      }
      if (bestTau < 0) {
        for (int tau = minLag; tau <= maxLag; tau++) {
          if (cmndf[tau] < bestDip) {
            bestDip = cmndf[tau];
            bestTau = tau;
          }
        }
        if (bestDip > 0.28) continue; // Unvoiced / noisy frame
      }

      // Parabolic interpolation around bestTau for sub-Hz precision
      double refinedTau = bestTau.toDouble();
      if (bestTau > minLag && bestTau < maxLag) {
        final s0 = cmndf[bestTau - 1];
        final s1 = cmndf[bestTau];
        final s2 = cmndf[bestTau + 1];
        final denom = (2.0 * (s0 - 2.0 * s1 + s2));
        if (denom.abs() > 1e-9) {
          refinedTau = bestTau + ((s0 - s2) / denom).clamp(-0.5, 0.5);
        }
      }

      final f0 = sampleRate / refinedTau;
      if (f0 < 70.0 || f0 > 360.0) continue;

      final clarityWeight = (1.0 - bestDip).clamp(0.1, 1.0) * rms;
      f0Samples.add((f0, clarityWeight));

      // Compute vocal-tract formant band energies via Goertzel on this voiced frame
      for (int b = 0; b < _probeFreqsHz.length; b++) {
        final coeff = goertzelCoeff[b];
        double s1 = 0.0;
        double s2 = 0.0;
        for (int i = 0; i < specN; i++) {
          final s0 = filtered[offset + i] + coeff * s1 - s2;
          s2 = s1;
          s1 = s0;
        }
        final power = math.max(0.0, s1 * s1 + s2 * s2 - coeff * s1 * s2);
        final mag = math.sqrt(power);
        if (b <= 2) {
          totalChestEnergy += mag;
        } else if (b >= 7) {
          totalUpperEnergy += mag;
        }
        weightedCentroidSum += _probeFreqsHz[b] * mag;
        totalSpecEnergy += mag;
      }
    }

    if (f0Samples.isEmpty) return null;

    // Weighted median F0 (robust against outliers & BGM bleed)
    f0Samples.sort((a, b) => a.$1.compareTo(b.$1));
    final totalW = f0Samples.fold<double>(0.0, (s, e) => s + e.$2);
    double accW = 0.0;
    double medianF0 = f0Samples[f0Samples.length ~/ 2].$1;
    for (final item in f0Samples) {
      accW += item.$2;
      if (accW >= totalW * 0.5) {
        medianF0 = item.$1;
        break;
      }
    }

    final centroidHz =
        totalSpecEnergy > 1e-9 ? (weightedCentroidSum / totalSpecEnergy) : 500.0;
    final highToLowRatio = totalUpperEnergy / (totalChestEnergy + 1e-9);

    // Combine YIN F0 (75%) + Vocal-Tract Formant Centroid & Upper/Chest Ratio (25%)
    final double f0Score =
        ((medianF0 - _femalePitchCenterHz) / 36.0).clamp(-1.0, 1.0);
    final double centroidScore = ((centroidHz - 500.0) / 350.0).clamp(-1.0, 1.0);
    final double ratioScore =
        ((math.log(highToLowRatio + 1e-6) - (-0.10)) / 1.5).clamp(-1.0, 1.0);
    final double formantScore = 0.45 * centroidScore + 0.55 * ratioScore;

    final double combinedScore = (0.75 * f0Score) + (0.25 * formantScore);
    final double frameReliability = (f0Samples.length / 5.0).clamp(0.25, 1.0);
    final double confidence =
        (combinedScore.abs() * frameReliability).clamp(0.0, 1.0);

    return GenderAcousticResult(
      gender: combinedScore >= 0.0 ? SpeakerGender.female : SpeakerGender.male,
      confidence: confidence,
      medianF0Hz: medianF0,
      spectralCentroidHz: centroidHz,
      voicedFrames: f0Samples.length,
    );
  }

  /// Fast pure-Dart median F0 estimator (Hz) over voiced frames using
  /// octave-error-resistant YIN CMNDF + parabolic interpolation.
  static double? estimateMedianF0Hz(
    List<double> samples, {
    int sampleRate = 16000,
  }) {
    return analyzeVoiceFeatures(samples, sampleRate: sampleRate)?.medianF0Hz;
  }

  static List<double> _extractPcm16Samples(Uint8List wavBytes) {
    if (wavBytes.length < 44) return const [];
    // Locate the 'data' chunk header safely (supports extended WAV headers).
    int dataOffset = 44;
    for (int i = 12; i + 8 < wavBytes.length; i++) {
      if (wavBytes[i] == 0x64 && // d
          wavBytes[i + 1] == 0x61 && // a
          wavBytes[i + 2] == 0x74 && // t
          wavBytes[i + 3] == 0x61) {
        // a
        dataOffset = i + 8;
        break;
      }
    }
    if (dataOffset >= wavBytes.length) return const [];

    final byteData = ByteData.sublistView(wavBytes, dataOffset);
    final numSamples = (wavBytes.length - dataOffset) ~/ 2;
    final samples = List<double>.filled(numSamples, 0.0);
    for (int i = 0; i < numSamples; i++) {
      samples[i] = byteData.getInt16(i * 2, Endian.little) / 32768.0;
    }
    return samples;
  }
}
