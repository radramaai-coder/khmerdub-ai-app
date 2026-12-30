import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/srt_segment.dart';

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

  /// Classifies speaker gender (`[ប្រុស]` / `[ស្រី]`) for every SRT segment
  /// off the main UI thread using [Isolate.run].
  ///
  /// When [hasNeuralPrior] is `true` (segments came from Gemini Audio), fuses
  /// Gemini's multimodal audio gender with high-certainty acoustic YIN + formant
  /// verification instead of blindly overwriting ambiguous/noisy lines.
  Future<List<SrtSegment>> detectGendersForSegments({
    required String wav16kPath,
    required List<SrtSegment> segments,
    bool hasNeuralPrior = false,
  }) async {
    if (segments.isEmpty) return [];
    final file = File(wav16kPath);
    if (!await file.exists()) {
      return segments;
    }

    final ranges = segments.map((s) => (s.startMs, s.endMs)).toList();
    final priors = segments.map((s) => s.gender).toList();

    final finalGenders = await Isolate.run<List<SpeakerGender>>(() {
      final bytes = File(wav16kPath).readAsBytesSync();
      final pcmSamples = _extractPcm16Samples(bytes);
      if (pcmSamples.isEmpty) {
        return priors;
      }

      final analyses = List<GenderAcousticResult?>.generate(ranges.length, (i) {
        final (startMs, endMs) = ranges[i];
        final startSample = ((startMs / 1000.0) * _sampleRate)
            .round()
            .clamp(0, pcmSamples.length);
        final endSample = ((endMs / 1000.0) * _sampleRate)
            .round()
            .clamp(startSample, pcmSamples.length);
        if (endSample - startSample < 640) return null;

        final slice = pcmSamples.sublist(startSample, endSample);
        return analyzeVoiceFeatures(slice, sampleRate: _sampleRate);
      });

      final resolved = List<SpeakerGender>.generate(ranges.length, (i) {
        return fuseGenderPrediction(
          priorGender: priors[i],
          acoustic: analyses[i],
          hasNeuralPrior: hasNeuralPrior,
        );
      });

      // Context continuity smoothing: prevent tiny (<650ms) low-confidence segments
      // sandwiched between two matching high-confidence segments of the same speaker
      // from flickering erratically mid-turn.
      for (int i = 1; i + 1 < resolved.length; i++) {
        final a = analyses[i];
        final durMs = ranges[i].$2 - ranges[i].$1;
        final gapPrev = ranges[i].$1 - ranges[i - 1].$2;
        final gapNext = ranges[i + 1].$1 - ranges[i].$2;
        final lowAcousticConf = a == null || a.confidence < 0.35;
        if (lowAcousticConf &&
            durMs <= 650 &&
            gapPrev <= 400 &&
            gapNext <= 400 &&
            resolved[i - 1] == resolved[i + 1] &&
            resolved[i] != resolved[i - 1]) {
          final prevConf = analyses[i - 1]?.confidence ?? (hasNeuralPrior ? 0.8 : 0.0);
          final nextConf = analyses[i + 1]?.confidence ?? (hasNeuralPrior ? 0.8 : 0.0);
          if (prevConf >= 0.65 && nextConf >= 0.65) {
            resolved[i] = resolved[i - 1];
          }
        }
      }

      return resolved;
    });

    return List<SrtSegment>.generate(segments.length, (i) {
      return segments[i].copyWith(gender: finalGenders[i]);
    });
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
