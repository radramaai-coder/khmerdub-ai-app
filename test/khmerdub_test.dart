import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:khmerdub_ai/main.dart';
import 'package:khmerdub_ai/models/app_settings.dart';
import 'package:khmerdub_ai/models/batch_item.dart';
import 'package:khmerdub_ai/models/gemini_key.dart';
import 'package:khmerdub_ai/models/pipeline_checkpoint.dart';
import 'package:khmerdub_ai/models/srt_segment.dart';
import 'package:khmerdub_ai/models/video_project.dart';
import 'package:khmerdub_ai/providers/app_state.dart';
import 'package:khmerdub_ai/screens/editor_screen.dart';
import 'package:khmerdub_ai/services/edge_tts_service.dart';
import 'package:khmerdub_ai/services/ffmpeg_service.dart';
import 'package:khmerdub_ai/services/gemini_service.dart';
import 'package:khmerdub_ai/services/gender_ai_service.dart';
import 'package:khmerdub_ai/services/sherpa_onnx_service.dart';
import 'package:khmerdub_ai/services/srt_segmenter.dart';
import 'package:khmerdub_ai/services/storage_cleanup_service.dart';
import 'package:khmerdub_ai/services/vocal_remover_service.dart';

void main() {
  group('SrtSegmenter (Short 1–3s Phrases, Dialogue-Only Music/Singing Filter & SRT)', () {
    test('filters out music, singing, and sound-effect cues like (តន្ត្រីសោកសៅ) & (ច្រៀង)', () {
      expect(SrtSegmenter.isNonSpeechCue('(តន្ត្រីសោកសៅ)'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('(ច្រៀង)'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('[singing]'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('[sad music]'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('♪ Music playing ♪'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('(BGM)'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('សួស្តីអ្នកទាំងអស់គ្នា'), isFalse);

      const input = [
        SrtSegment(
          id: '1',
          index: 1,
          startMs: 0,
          endMs: 2000,
          originalText: '(sad music)',
          khmerText: '(តន្ត្រីសោកសៅ)',
        ),
        SrtSegment(
          id: '2',
          index: 2,
          startMs: 2100,
          endMs: 4100,
          originalText: '(singing)',
          khmerText: '(ច្រៀង)',
        ),
        SrtSegment(
          id: '3',
          index: 3,
          startMs: 4500,
          endMs: 6500,
          originalText: 'We must leave now.',
          khmerText: 'យើងត្រូវចាកចេញឥឡូវនេះ។',
        ),
      ];
      final cleaned = SrtSegmenter.filterNonSpeechSegments(input);
      expect(cleaned.length, 1);
      expect(cleaned.first.index, 1);
      expect(cleaned.first.khmerText, 'យើងត្រូវចាកចេញឥឡូវនេះ។');
    });

    test('merges choppy same-speaker fragments into complete 40–50+ character phrases while respecting speaker & pause boundaries', () {
      const choppy = [
        SrtSegment(
          id: '1',
          index: 1,
          startMs: 1000,
          endMs: 2100,
          originalText: 'Hello everyone,',
          khmerText: '',
          gender: SpeakerGender.male,
        ),
        SrtSegment(
          id: '2',
          index: 2,
          startMs: 2300, // 200ms gap, same male speaker -> merges!
          endMs: 3600,
          originalText: 'welcome back today.',
          khmerText: '',
          gender: SpeakerGender.male,
        ),
        SrtSegment(
          id: '3',
          index: 3,
          startMs: 3850, // 250ms gap, still <50 chars -> merges into >=50 char complete phrase!
          endMs: 5400,
          originalText: 'Let us test KhmerDub AI now.',
          khmerText: '',
          gender: SpeakerGender.male,
        ),
        SrtSegment(
          id: '4',
          index: 4,
          startMs: 5600, // Different speaker (female) -> MUST NOT merge!
          endMs: 6900,
          originalText: 'Wait for me!',
          khmerText: '',
          gender: SpeakerGender.female,
        ),
      ];

      final result = SrtSegmenter.enforceShortPhrases(choppy);
      expect(result.length, greaterThanOrEqualTo(2));
      expect(result.first.startMs, equals(1000));
      expect(result.last.originalText, equals('Wait for me!'));
      expect(result.last.gender, equals(SpeakerGender.female));
    });

    test('splits long segment (>4.2s) into short lip-sync phrases & preserves exact timeline', () {
      const longSeg = SrtSegment(
        id: '1',
        index: 1,
        startMs: 1200,
        endMs: 10200,
        originalText:
            'Hello everyone welcome back to the show. Today we build KhmerDub AI together. Let us test full natural voice dubbing right now.',
        khmerText: '',
      );

      final chunks = SrtSegmenter.enforceShortPhrases([longSeg]);
      expect(chunks.length, greaterThanOrEqualTo(3));
      for (final c in chunks) {
        expect(c.originalText.runes.length, greaterThanOrEqualTo(14));
        expect(c.durationMs, lessThanOrEqualTo(SrtSegmenter.maxPhraseMs));
      }
      expect(chunks.first.startMs, 1200);
      expect(chunks.last.endMs, 10200);
    });

    test('round-trips SRT formatting and parsing', () {
      const segs = [
        SrtSegment(
          id: 's1',
          index: 1,
          startMs: 1200,
          endMs: 3400,
          originalText: 'Hello',
          khmerText: 'សួស្តីអ្នកទាំងអស់គ្នា',
        ),
      ];
      final srt = SrtSegmenter.toSrtString(segs);
      expect(srt, contains('00:00:01,200 --> 00:00:03,400'));
      expect(srt, contains('សួស្តីអ្នកទាំងអស់គ្នា'));

      final parsed = SrtSegmenter.parseSrt(srt);
      expect(parsed.length, 1);
      expect(parsed.first.startMs, 1200);
      expect(parsed.first.endMs, 3400);
      expect(parsed.first.khmerText, 'សួស្តីអ្នកទាំងអស់គ្នា');
    });
  });

  group('FfmpegService Codec, Loudnorm Pre-Normalization, Dialogue-Gated Mid-Side Vocal Removal & Merge', () {
    test('uses exact highpass=80 + loudnorm I=-16:TP=-1.5:LRA=11 ASR clarity filter', () {
      expect(
        FfmpegService.asrVoiceClarityFilter,
        equals('highpass=f=80,loudnorm=I=-16:TP=-1.5:LRA=11'),
      );
    });

    test('builds stereo Mid-Side vocal removal gate with instant 150ms release & adjustable backgroundVolume', () {
      const segs = [
        SrtSegment(id: '1', index: 1, startMs: 1000, endMs: 2500, originalText: 'Hi', khmerText: 'សួស្តី'),
        SrtSegment(id: '2', index: 2, startMs: 5000, endMs: 7200, originalText: 'Go', khmerText: 'ទៅ'),
      ];
      final stereoFilter = FfmpegService.buildDialogueGatedAudioFilter(
        segs,
        audioChannels: 2,
        backgroundVolume: 0.40,
      );
      expect(stereoFilter, contains('asplit=2[origA][origB]'));
      expect(stereoFilter, contains('pan=stereo|c0=c0-c1|c1=c1-c0'));
      expect(stereoFilter, contains('equalizer=f=1200'));
      // Instant +150ms release (NO 1-second delay!): 2.500 -> 2.650, 7.200 -> 7.350!
      expect(stereoFilter, contains('between(t,1.000,2.650)+between(t,5.000,7.350)'));
      expect(stereoFilter, contains('volume=0.40[bgClean]'));
      expect(stereoFilter, endsWith('[orig]'));

      // Mono fallback safely uses clean gate mute
      final monoFilter = FfmpegService.buildDialogueGatedAudioFilter(
        segs,
        audioChannels: 1,
        backgroundVolume: 0.35,
      );
      expect(monoFilter, startsWith('[0:a]volume=0:enable='));
      expect(monoFilter, contains(',volume=0.35[orig]'));

      // 0% background mutes everything cleanly
      expect(
        FfmpegService.buildDialogueGatedAudioFilter(segs, backgroundVolume: 0.0),
        equals('[0:a]volume=0[orig]'),
      );

      // Empty segments keeps audio at user backgroundVolume
      expect(
        FfmpegService.buildDialogueGatedAudioFilter(const [], backgroundVolume: 0.32),
        equals('[0:a]volume=0.32[orig]'),
      );

      // AppSettings persists backgroundAudioVolume cleanly
      final settings = const AppSettings().copyWith(backgroundAudioVolume: 0.45);
      final restored = AppSettings.fromJson(settings.toJson());
      expect(restored.backgroundAudioVolume, closeTo(0.45, 0.001));
    });

    test('v2.8.0 keeps Original Resolution as instant -c:v copy even for H.265/HEVC (no forced H.264 conversion)', () {
      final args = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.original,
        isSourceHevc: true,
      );
      expect(args, equals('-c:v copy'));

      final overlayArgs = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.original,
        isSourceHevc: true,
        forceReencodeForOverlay: true,
      );
      expect(overlayArgs, contains('-c:v libx264'));
      expect(overlayArgs, contains('-preset ultrafast'));
      expect(overlayArgs, contains('-pix_fmt yuv420p'));
      expect(overlayArgs, isNot(contains('-c:v copy')));

      final blurFilter = FfmpegService.buildVideoOverlayFilter(
        const VideoOverlaySettings(
          blurBarEnabled: true,
          blurBarY: 0.78,
          blurBarHeight: 0.13,
          blurBarStrength: 14,
          videoBrightness: 0.1,
        ),
      );
      expect(blurFilter, isNotNull);
      expect(blurFilter, contains('boxblur='));
      expect(blurFilter, contains('eq=brightness='));
      expect(blurFilter, endsWith('[vout]'));
    });

    test('copies H.264 stream directly (zero-copy) on Original Resolution', () {
      final args = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.original,
        isSourceHevc: false,
      );
      expect(args, equals('-c:v copy'));
    });

    test('builds valid pitch-preserving atempo chain', () {
      expect(FfmpegService.buildAtempoFilterChain(1.0), isEmpty);
      expect(FfmpegService.buildAtempoFilterChain(1.5), equals('atempo=1.500'));
      expect(
        FfmpegService.buildAtempoFilterChain(2.4),
        equals('atempo=2.000,atempo=1.200'),
      );
    });

    test('isValidAudioFile returns false for null or missing dubbed audio path', () {
      expect(FfmpegService.isValidAudioFile(null), isFalse);
      expect(FfmpegService.isValidAudioFile(''), isFalse);
      expect(
        FfmpegService.isValidAudioFile('/non/existent/dubbed_audio.wav'),
        isFalse,
      );
    });

    test('decideMergeStrategy uses instant -c copy for matching H.264 Original Resolution', () {
      const probes = [
        VideoProbeInfo(codec: 'h264', width: 1080, height: 1920, durationMs: 5000),
        VideoProbeInfo(codec: 'h264', width: 1080, height: 1920, durationMs: 6000),
      ];
      expect(
        FfmpegService.decideMergeStrategy(probes, MergeResolutionMode.original),
        equals(MergeStrategy.instantCopy),
      );
    });

    test('v2.8.0 decideMergeStrategy uses instant -c copy for matching dimensions even if H.265', () {
      const probes = [
        VideoProbeInfo(codec: 'hevc', width: 1080, height: 1920, durationMs: 5000),
        VideoProbeInfo(codec: 'h264', width: 1080, height: 1920, durationMs: 6000),
      ];
      expect(
        FfmpegService.decideMergeStrategy(probes, MergeResolutionMode.original),
        equals(MergeStrategy.instantCopy),
      );
    });
  });

  group('Natural A-Z Sorting, Tuned Silero VAD & Safe Storage Cleanup', () {
    test('sorts EP001-EP100, EP01-EP10, and 01-10 in strict Natural A-Z order', () {
      final list1 = ['EP100.mp4', 'EP002.mp4', 'EP010.mp4', 'EP001.mp4'];
      list1.sort(VideoProject.compareNaturalAz);
      expect(list1, equals(['EP001.mp4', 'EP002.mp4', 'EP010.mp4', 'EP100.mp4']));

      final list2 = ['EP10.mp4', 'EP01.mp4', 'EP02.mp4'];
      list2.sort(VideoProject.compareNaturalAz);
      expect(list2, equals(['EP01.mp4', 'EP02.mp4', 'EP10.mp4']));

      final list3 = ['10_video.mp4', '02_video.mp4', '01_video.mp4'];
      list3.sort(VideoProject.compareNaturalAz);
      expect(list3, equals(['01_video.mp4', '02_video.mp4', '10_video.mp4']));
    });

    test('configures Silero VAD for complete 40–50+ char sentences & ±0.10s padding', () {
      final cfg = SherpaOnnxService.buildTunedSileroVadConfig('/tmp/silero_vad.onnx');
      expect(cfg.sileroVad.threshold, inInclusiveRange(0.28, 0.35));
      expect(cfg.sileroVad.minSpeechDuration, inInclusiveRange(0.15, 0.20));
      expect(cfg.sileroVad.minSilenceDuration, inInclusiveRange(0.55, 0.75));
      expect(cfg.sileroVad.maxSpeechDuration, inInclusiveRange(6.5, 7.5));

      final padded = SherpaOnnxService.applySpeechPadding(
        rawStartSample: 16000, // 1.00s
        rawEndSample: 32000, // 2.00s
        totalSamples: 160000,
        sampleRate: 16000,
      );
      expect(padded.$1, equals(14400)); // 0.90s (-0.10s)
      expect(padded.$2, equals(33600)); // 2.10s (+0.10s)
    });

    test('cleans SenseVoice metadata tags and drops BGM / hallucination outputs', () {
      expect(
        SherpaOnnxService.cleanSherpaTranscript('<|zh|><|NEUTRAL|><|Speech|>你好世界'),
        equals('你好世界'),
      );
      expect(
        SherpaOnnxService.cleanSherpaTranscript('<|zh|><|BGM|>♪ music ♪'),
        isEmpty,
      );
      expect(
        SherpaOnnxService.cleanSherpaTranscript('<|NOSPEECH|>'),
        isEmpty,
      );
      expect(
        SherpaOnnxService.cleanSherpaTranscript('<|zh|>谢谢 谢谢 谢谢 谢谢 谢谢'),
        isEmpty,
      );
    });

    test('StorageCleanupService deletes orphaned temp/exports while protecting active projects & AI models', () async {
      final root = await Directory.systemTemp.createTemp('khmerdub_storage_test_');
      try {
        final tempDir = await Directory(p.join(root.path, 'cache')).create();
        final docsDir = await Directory(p.join(root.path, 'docs')).create();

        // Active project files (MUST stay protected!)
        final activeExport = File(p.join(docsDir.path, 'exports', 'active.mp4'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(400, 1));
        final activeModel = File(p.join(docsDir.path, 'models', 'sherpa_onnx', 'silero_vad.onnx'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(500, 2));

        // Orphaned & temporary junk (MUST be cleaned!)
        final orphanExport = File(p.join(docsDir.path, 'exports', 'deleted_old.mp4'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(600, 3));
        final orphanPickerCopy = File(p.join(tempDir.path, 'file_picker', 'old_video.mp4'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(700, 4));
        final wavTemp = File(p.join(tempDir.path, 'khmerdub_wav_cache', 'asr.wav'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(300, 5));

        final now = DateTime.now();
        final activeProj = VideoProject(
          id: 'p1',
          title: 'active.mp4',
          videoPath: activeExport.path,
          exportedVideoPath: activeExport.path,
          createdAt: now,
          updatedAt: now,
        );

        final cleaner = StorageCleanupService();
        final before = await cleaner.inspectStorage(
          [activeProj],
          tempDirOverride: tempDir,
          docsDirOverride: docsDir,
        );
        expect(before.temporaryBytes, equals(1600));
        expect(before.savedAppDataBytes, equals(900));

        final result = await cleaner.cleanTemporaryFiles(
          [activeProj],
          tempDirOverride: tempDir,
          docsDirOverride: docsDir,
        );
        expect(result.deletedFiles, equals(3));
        expect(result.freedBytes, equals(1600));
        expect(activeExport.existsSync(), isTrue);
        expect(activeModel.existsSync(), isTrue);
        expect(orphanExport.existsSync(), isFalse);
        expect(orphanPickerCopy.existsSync(), isFalse);
        expect(wavTemp.existsSync(), isFalse);
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('EdgeTtsService Authentic Piseth/Sreymom Neural Voices & Caching', () {
    test('resolves km-KH-PisethNeural & km-KH-SreymomNeural with optional pitch variants', () {
      final male = EdgeTtsService.resolveVoiceAndPitch('km-KH-PisethNeural');
      expect(male.voiceName, equals('km-KH-PisethNeural'));
      expect(male.pitch, equals('+0Hz'));

      final maleDeep = EdgeTtsService.resolveVoiceAndPitch('km-KH-PisethNeural#deep');
      expect(maleDeep.voiceName, equals('km-KH-PisethNeural'));
      expect(maleDeep.pitch, equals('-4Hz'));

      final female = EdgeTtsService.resolveVoiceAndPitch('km-KH-SreymomNeural');
      expect(female.voiceName, equals('km-KH-SreymomNeural'));
      expect(female.pitch, equals('+0Hz'));

      final femaleBright = EdgeTtsService.resolveVoiceAndPitch('km-KH-SreymomNeural#bright');
      expect(femaleBright.voiceName, equals('km-KH-SreymomNeural'));
      expect(femaleBright.pitch, equals('+4Hz'));
    });

    test('generates deterministic SHA-256 cache keys & pitch-preserving SSML rate', () {
      final k1 = EdgeTtsService.buildCacheKey(
        voiceId: 'km-KH-PisethNeural',
        speed: 1.2,
        text: 'សួស្តី',
      );
      final k2 = EdgeTtsService.buildCacheKey(
        voiceId: 'km-KH-PisethNeural',
        speed: 1.2,
        text: 'សួស្តី',
      );
      final kFemale = EdgeTtsService.buildCacheKey(
        voiceId: 'km-KH-SreymomNeural',
        speed: 1.2,
        text: 'សួស្តី',
      );
      expect(k1, equals(k2));
      expect(k1, isNot(equals(kFemale)));
      expect(EdgeTtsService.formatSsmlRate(1.3), equals('+30%'));
      expect(EdgeTtsService.formatSsmlRate(1.0), equals('+0%'));
    });
  });

  group('Two-Way SRT Sync, Live Dub Preview Gating (+1s Hold) & Smart Retry/Checkpoint Recovery', () {
    test('findActiveSegmentIndex, findSpokenSegmentIndex & isOriginalAudioMutedAt (+1s hold)', () {
      const segs = [
        SrtSegment(id: '1', index: 1, startMs: 1000, endMs: 2500, originalText: 'A', khmerText: 'ក'),
        SrtSegment(id: '2', index: 2, startMs: 4500, endMs: 6000, originalText: 'B', khmerText: 'ខ'),
        SrtSegment(id: '3', index: 3, startMs: 8500, endMs: 9000, originalText: 'C', khmerText: 'គ'),
      ];
      expect(EditorScreen.findActiveSegmentIndex(segs, 500), equals(-1));
      expect(EditorScreen.findActiveSegmentIndex(segs, 1500), equals(0));
      expect(EditorScreen.findActiveSegmentIndex(segs, 3200), equals(0));
      expect(EditorScreen.findActiveSegmentIndex(segs, 4500), equals(1));
      expect(EditorScreen.findActiveSegmentIndex(segs, 12000), equals(2));

      // Strict spoken check triggers TTS strictly inside [startMs, endMs]
      expect(EditorScreen.findSpokenSegmentIndex(segs, 500), equals(-1));
      expect(EditorScreen.findSpokenSegmentIndex(segs, 1500), equals(0));
      expect(EditorScreen.findSpokenSegmentIndex(segs, 3200), equals(-1));
      expect(EditorScreen.findSpokenSegmentIndex(segs, 4500), equals(1));

      // Original voice mute holds for +1.0s (1000ms) after dialogue ends (2500 -> 3500)!
      expect(EditorScreen.isOriginalAudioMutedAt(segs, 500), isFalse);
      expect(EditorScreen.isOriginalAudioMutedAt(segs, 2500), isTrue);
      expect(EditorScreen.isOriginalAudioMutedAt(segs, 3200), isTrue); // Within +1s hold!
      expect(EditorScreen.isOriginalAudioMutedAt(segs, 3600), isFalse); // After +1s hold -> 100% back!
    });

    test('RetryHelper retries up to 2 times and succeeds on 3rd attempt', () async {
      int attempts = 0;
      final value = await RetryHelper.runWithAutoRetry<String>(
        (_) async {
          attempts++;
          if (attempts < 3) throw Exception('transient failure $attempts');
          return 'ok';
        },
        maxRetries: 2,
        initialDelay: const Duration(milliseconds: 5),
      );
      expect(value, equals('ok'));
      expect(attempts, equals(3));
    });

    test('BatchQueueItem formats Khmer red error badge and checkpoint serializes cleanly', () {
      const item = BatchQueueItem(
        projectId: 'p3',
        stage: BatchStage.failed,
        failedStep: PipelineStep.tts,
        errorMessage: '403',
      );
      expect(item.failedBadgeLabel(3), equals('ភាគ 03 មានបញ្ហា (TTS)'));

      const cp = ProjectCheckpoint(
        extractedWavPath: '/tmp/a.wav',
        transcribeCompleted: true,
        genderCompleted: true,
        translateCompleted: false,
        completedTtsSegmentIds: ['seg_1', 'seg_2'],
        lastFailedStep: PipelineStep.translate,
      );
      final restored = ProjectCheckpoint.fromJson(cp.toJson());
      expect(restored.extractedWavPath, equals('/tmp/a.wav'));
      expect(restored.transcribeCompleted, isTrue);
      expect(restored.completedTtsSegmentIds, equals(['seg_1', 'seg_2']));
      expect(restored.lastFailedStep, equals(PipelineStep.translate));
    });
  });

  group('GeminiService Multi-Key Auto-Switch (gemini-3.1-flash-lite)', () {
    test('marks 429 key Exhausted and switches to next Active key automatically', () async {
      int callCount = 0;
      final mockClient = MockClient((req) async {
        callCount++;
        expect(req.url.path, contains(AppSettings.geminiModel));
        if (callCount == 1) {
          return http.Response('{"error":{"message":"Quota exceeded"}}', 429);
        }
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'text': '[{"index": 1, "khmer": "សួស្តីពិភពលោក"}]',
                      }
                    ],
                  },
                }
              ],
            }),
          ),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final service = GeminiService(client: mockClient);
      var keys = const [
        GeminiApiKey(id: 'k1', label: 'Key 1', apiKey: 'AIzaKey1111111'),
        GeminiApiKey(id: 'k2', label: 'Key 2', apiKey: 'AIzaKey2222222'),
      ];

      final translated = await service.translateSegmentsToKhmer(
        segments: const [
          SrtSegment(
            id: '1',
            index: 1,
            startMs: 0,
            endMs: 2000,
            originalText: 'Hello world',
            khmerText: '',
          ),
        ],
        keys: keys,
        autoSwitchKey: true,
        onKeysUpdated: (updated) => keys = updated,
      );

      expect(callCount, 2);
      expect(translated.first.khmerText, 'សួស្តីពិភពលោក');
      expect(keys[0].status, ApiKeyStatus.exhausted);
      expect(keys[1].status, ApiKeyStatus.inUse);
    });

    test('auto-catches up omitted lines so 100% of dialogue is translated & filters hallucination loops', () async {
      expect(SrtSegmenter.isHallucinationRepetition('បង បង បង បង បង បង បង បង'), isTrue);
      expect(SrtSegmenter.isHallucinationRepetition('谢谢 谢谢 谢谢 谢谢'), isTrue);
      expect(SrtSegmenter.isHallucinationRepetition('បងប្រុសទៅណា?'), isFalse);

      int callCount = 0;
      final mockClient = MockClient((req) async {
        callCount++;
        // Call 1 omits index 3 (simulating incomplete batch translation); Call 2 catches up index 3!
        final responseJson = callCount == 1
            ? '[{"index": 1, "khmer": "សួស្តី"}, {"index": 2, "khmer": "តោះទៅ"}]'
            : '[{"index": 3, "khmer": "ប្រយ័ត្នផង"}]';
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': responseJson},
                    ],
                  },
                },
              ],
            }),
          ),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final service = GeminiService(client: mockClient);
      var keys = const [
        GeminiApiKey(id: 'k1', label: 'Key 1', apiKey: 'AIzaKey1111111'),
      ];

      final translated = await service.translateSegmentsToKhmer(
        segments: const [
          SrtSegment(id: '1', index: 1, startMs: 0, endMs: 1500, originalText: 'Hello', khmerText: ''),
          SrtSegment(id: '2', index: 2, startMs: 1600, endMs: 3000, originalText: 'Let us go', khmerText: ''),
          SrtSegment(id: '3', index: 3, startMs: 3200, endMs: 4800, originalText: 'Be careful', khmerText: ''),
        ],
        keys: keys,
        autoSwitchKey: true,
        onKeysUpdated: (updated) => keys = updated,
      );

      expect(callCount, equals(2));
      expect(translated.length, equals(3));
      expect(translated[0].khmerText, equals('សួស្តី'));
      expect(translated[1].khmerText, equals('តោះទៅ'));
      expect(translated[2].khmerText, equals('ប្រយ័ត្នផង'));
    });

    test('splits 3-minute WAV into exact 1-minute chunks (1/3, 2/3, 3/3) and merges <5s tail', () {
      // 16kHz, 16-bit mono => 32,000 bytes per second
      const bytesPerSec = 16000 * 2;
      final wav180s = GeminiService.buildWavBytes(Uint8List(180 * bytesPerSec));
      final chunks3 = GeminiService.splitWavIntoChunks(wav180s, chunkSeconds: 60);
      expect(chunks3.length, equals(3));
      expect(chunks3[0].offsetMs, equals(0));
      expect(chunks3[0].durationMs, equals(60000));
      expect(chunks3[1].offsetMs, equals(60000));
      expect(chunks3[1].durationMs, equals(60000));
      expect(chunks3[2].offsetMs, equals(120000));
      expect(chunks3[2].durationMs, equals(60000));

      // 182s has a 2s trailing tail (< 5s minTailSeconds) -> merged into chunk 3/3
      final wav182s = GeminiService.buildWavBytes(Uint8List(182 * bytesPerSec));
      final chunksMerged = GeminiService.splitWavIntoChunks(wav182s, chunkSeconds: 60);
      expect(chunksMerged.length, equals(3));
      expect(chunksMerged[2].offsetMs, equals(120000));
      expect(chunksMerged[2].durationMs, equals(62000));
    });

    test('parses MM:SS.mmm, HH:MM:SS.mmm, float seconds, and integer ms timestamps accurately', () {
      expect(GeminiService.parseTimestampMs('00:05.250'), equals(5250));
      expect(GeminiService.parseTimestampMs('01:02.500'), equals(62500));
      expect(GeminiService.parseTimestampMs('00:01:02,500'), equals(62500));
      expect(GeminiService.parseTimestampMs(12.4, maxChunkMs: 60000), equals(12400));
      expect(GeminiService.parseTimestampMs(3400, maxChunkMs: 60000), equals(3400));
    });

    test('transcribeAudio processes 3-minute WAV as 1/3, 2/3, 3/3 and rebases global lip-sync timestamps', () async {
      final tmpDir = await Directory.systemTemp.createTemp('khmerdub_gemini_chunks_');
      try {
        const bytesPerSec = 16000 * 2;
        final wavFile = File(p.join(tmpDir.path, 'three_min.wav'));
        await wavFile.writeAsBytes(
          GeminiService.buildWavBytes(Uint8List(180 * bytesPerSec)),
        );

        int reqNum = 0;
        final mockClient = MockClient((req) async {
          reqNum++;
          final String chunkPayload;
          if (reqNum == 1) {
            chunkPayload =
                '[{"start": "00:01.500", "end": "00:03.200", "text": "Minute one line.", "gender": "male"}]';
          } else if (reqNum == 2) {
            chunkPayload =
                '[{"start": "00:02.000", "end": "00:04.100", "text": "Minute two line.", "gender": "female"}]';
          } else {
            chunkPayload =
                '[{"start": "00:05.000", "end": "00:07.300", "text": "Minute three line.", "gender": "male"}]';
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': chunkPayload},
                      ],
                    },
                  },
                ],
              }),
            ),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        });

        final service = GeminiService(client: mockClient);
        var keys = const [
          GeminiApiKey(id: 'k1', label: 'Key 1', apiKey: 'AIzaKeyChunkTest'),
        ];
        final progressLog = <String>[];

        final segments = await service.transcribeAudio(
          audioPath: wavFile.path,
          keys: keys,
          autoSwitchKey: true,
          onKeysUpdated: (updated) => keys = updated,
          onChunkProgress: (cur, total, startMs, endMs) {
            progressLog.add('$cur/$total:$startMs-$endMs');
          },
        );

        expect(reqNum, equals(3));
        expect(
          progressLog,
          equals([
            '1/3:0-60000',
            '2/3:60000-120000',
            '3/3:120000-180000',
          ]),
        );
        expect(segments.length, equals(3));
        expect(segments[0].startMs, equals(1500));
        expect(segments[0].endMs, equals(3200));
        expect(segments[1].startMs, equals(62000));
        expect(segments[1].endMs, equals(64100));
        expect(segments[2].startMs, equals(125000));
        expect(segments[2].endMs, equals(127300));
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });

    test('shifts 1-minute boundary into quiet pause (±3s valley) instead of cutting mid-word', () {
      const sr = 16000;
      const totalSec = 120;
      final pcm = ByteData(totalSec * sr * 2);
      // Fill 57s..63s with loud speech EXCEPT a clean silent pause at 58.5s..58.9s!
      for (int i = 57 * sr; i < 63 * sr; i++) {
        final tSec = i / sr;
        final inPause = tSec >= 58.5 && tSec <= 58.9;
        final amp = inPause ? 0.0 : 0.45 * math.sin(2 * math.pi * 220 * tSec);
        pcm.setInt16(i * 2, (amp * 32767).round(), Endian.little);
      }
      final wav = GeminiService.buildWavBytes(pcm.buffer.asUint8List());
      final chunks = GeminiService.splitWavIntoChunks(wav, chunkSeconds: 60);

      expect(chunks.length, equals(2));
      // Boundary should shift cleanly into the 58.5s–58.9s quiet valley instead of chopping speech at 60.0s!
      expect(chunks[0].durationMs, inInclusiveRange(58400, 59000));
      expect(chunks[1].offsetMs, equals(chunks[0].durationMs));
    });

    test('snaps drifted Gemini timestamps to exact acoustic speech onset/offset within ±60ms', () {
      const sr = 16000;
      const totalSec = 5;
      final pcm = ByteData(totalSec * sr * 2);
      // Real speech exists strictly between 1500ms and 3400ms!
      for (int i = (1.5 * sr).round(); i < (3.4 * sr).round(); i++) {
        final amp = 0.5 * math.sin(2 * math.pi * 240 * (i / sr));
        pcm.setInt16(i * 2, (amp * 32767).round(), Endian.little);
      }
      final wav = GeminiService.buildWavBytes(pcm.buffer.asUint8List());
      final env = GeminiService.computeSpeechEnvelope10ms(wav);
      expect(env.hasSpeech, isTrue);

      // Simulate drifted LLM prediction: starts 250ms too early (1250ms) and ends 250ms too late (3650ms)
      final (snappedStart, snappedEnd) = GeminiService.snapRangeToSpeechEnvelope(
        envelope: env,
        localStartMs: 1250,
        localEndMs: 3650,
        maxDurationMs: 5000,
      );
      expect(snappedStart, inInclusiveRange(1440, 1510)); // Never starts before 1500ms lip onset!
      expect(snappedEnd, inInclusiveRange(3400, 3480)); // Locked right after 3400ms offset!
    });

    test('SherpaOnnxService anchors token timestamps accurately and drops BGM events', () {
      // Token timestamps relative to padStart (900ms) -> first token at 0.14s (1040ms), last at 1.90s (2800ms)
      final (s1, e1) = SherpaOnnxService.refineWindowTimestamps(
        rawStartSample: 16000, // 1000ms
        rawEndSample: 48000, // 3000ms
        padStartSample: 14400, // 900ms
        padEndSample: 49600, // 3100ms
        sampleRate: 16000,
        timestampsSec: const [0.14, 0.85, 1.90],
      );
      expect(s1, equals(1040)); // 900 + 140 (0ms early pull!)
      expect(e1, equals(2950)); // 900 + 1900 + 150

      // Without token timestamps, falls back strictly to unpadded raw VAD bounds (1000ms..3000ms)
      final (s2, e2) = SherpaOnnxService.refineWindowTimestamps(
        rawStartSample: 16000,
        rawEndSample: 48000,
        padStartSample: 14400,
        padEndSample: 49600,
        sampleRate: 16000,
      );
      expect(s2, equals(1000));
      expect(e2, equals(3000));

      expect(
        SherpaOnnxService.cleanSherpaTranscript('Hello', eventTag: '<|BGM|>'),
        isEmpty,
      );
      expect(
        SherpaOnnxService.cleanSherpaTranscript('Hello', eventTag: '<|Speech|>'),
        equals('Hello'),
      );
    });

    test('preserves real spoken dialogue containing emotional/music words (never over-filters)', () {
      expect(SrtSegmenter.isNonSpeechCue('កុំយំ!'), isFalse);
      expect(SrtSegmenter.isNonSpeechCue('ឈប់សើចទៅ!'), isFalse);
      expect(SrtSegmenter.isNonSpeechCue('Stop crying!'), isFalse);
      expect(SrtSegmenter.isNonSpeechCue('我喜欢唱歌'), isFalse);
      // Pure standalone labels and bracketed stage directions are still filtered
      expect(SrtSegmenter.isNonSpeechCue('BGM'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('(តន្ត្រីសោកសៅ)'), isTrue);
      expect(SrtSegmenter.isNonSpeechCue('[singing]'), isTrue);
    });

    test('Pass 2 acoustic speech-gap catch-up recovers missed spoken dialogue automatically (zero-skip)', () async {
      final tmpDir = await Directory.systemTemp.createTemp('khmerdub_gap_catchup_');
      try {
        const sr = 16000;
        const totalSec = 10;
        final pcm = ByteData(totalSec * sr * 2);
        // Spoken phrase 1 at 1.0s..2.5s AND spoken phrase 2 at 6.0s..7.5s!
        for (int i = (1.0 * sr).round(); i < (2.5 * sr).round(); i++) {
          pcm.setInt16(
            i * 2,
            (0.48 * math.sin(2 * math.pi * 210 * (i / sr)) * 32767).round(),
            Endian.little,
          );
        }
        for (int i = (6.0 * sr).round(); i < (7.5 * sr).round(); i++) {
          pcm.setInt16(
            i * 2,
            (0.48 * math.sin(2 * math.pi * 260 * (i / sr)) * 32767).round(),
            Endian.little,
          );
        }

        final wavFile = File(p.join(tmpDir.path, 'two_lines.wav'));
        await wavFile.writeAsBytes(
          GeminiService.buildWavBytes(pcm.buffer.asUint8List()),
        );

        int reqCount = 0;
        final mockClient = MockClient((req) async {
          reqCount++;
          // Pass 1 intentionally omits phrase 2 (6.0s..7.5s)!
          // Pass 2 gap catch-up fires on the uncovered 6.0s..7.5s audio slice and recovers it!
          final payload = reqCount == 1
              ? '[{"start": "00:01.000", "end": "00:02.500", "text": "First spoken line.", "gender": "male"}]'
              : '[{"start": "00:00.400", "end": "00:01.900", "text": "Recovered second line!", "gender": "female"}]';
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': payload},
                      ],
                    },
                  },
                ],
              }),
            ),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        });

        final service = GeminiService(client: mockClient);
        var keys = const [
          GeminiApiKey(id: 'k1', label: 'Key 1', apiKey: 'AIzaGapTest'),
        ];
        final segments = await service.transcribeAudio(
          audioPath: wavFile.path,
          keys: keys,
          autoSwitchKey: true,
          onKeysUpdated: (u) => keys = u,
        );

        expect(reqCount, equals(2)); // Pass 1 + Pass 2 gap recovery!
        expect(segments.length, equals(2));
        expect(segments[0].originalText, equals('First spoken line.'));
        expect(segments[1].originalText, equals('Recovered second line!'));
        expect(segments[1].startMs, inInclusiveRange(5800, 6200));
        expect(segments[1].endMs, inInclusiveRange(7300, 7700));
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });

    test('uses zero-copy H.264 passthrough, GPU h264_mediacodec args, and anti-overlap lip-sync atempo', () {
      // Already 1080p H.264 exported as 1080p -> instant zero-copy (-c:v copy)!
      expect(
        FfmpegService.buildVideoCodecArgs(
          format: ExportFormat.hd1080,
          isSourceHevc: false,
          isSourceH264: true,
          sourceWidth: 1080,
          sourceHeight: 1920,
        ),
        equals('-c:v copy'),
      );
      // H.265 with hardware MediaCodec enabled -> uses GPU h264_mediacodec!
      final hwArgs = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.original,
        isSourceHevc: true,
        sourceWidth: 1080,
        sourceHeight: 1920,
        useHardwareMediaCodec: true,
        forceReencodeForOverlay: true,
      );
      expect(hwArgs, contains('-c:v h264_mediacodec'));
      // Software 720p downscale uses fast_bilinear + zero-latency x264-params
      final sw720 = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.hd720,
        isSourceHevc: false,
        isSourceH264: true,
        sourceWidth: 1920,
        sourceHeight: 1080,
      );
      expect(sw720, contains('flags=fast_bilinear'));
      expect(sw720, contains('-x264-params'));

      // Anti-overlap lip-sync atempo: borrows small gap without overlapping next line
      final tempoNoOverlap = FfmpegService.computeAlignedAtempoFactor(
        actualTtsMs: 2600,
        segmentStartMs: 1000,
        segmentDurationMs: 1800,
        nextSegmentStartMs: 2900, // Only 1900ms until next speaker!
      );
      expect(tempoNoOverlap, greaterThan(1.25));
      expect(tempoNoOverlap, lessThanOrEqualTo(1.95));
    });

    test('extracts exact acoustic speech-window anchors for zero-drift minute transcription', () {
      const sr = 16000;
      const totalSec = 10;
      final pcm = ByteData(totalSec * sr * 2);
      for (int i = (1.2 * sr).round(); i < (3.4 * sr).round(); i++) {
        pcm.setInt16(
          i * 2,
          (0.45 * math.sin(2 * math.pi * 220 * (i / sr)) * 32767).round(),
          Endian.little,
        );
      }
      for (int i = (6.5 * sr).round(); i < (8.2 * sr).round(); i++) {
        pcm.setInt16(
          i * 2,
          (0.45 * math.sin(2 * math.pi * 260 * (i / sr)) * 32767).round(),
          Endian.little,
        );
      }
      final wav = GeminiService.buildWavBytes(pcm.buffer.asUint8List());
      final env = GeminiService.computeSpeechEnvelope10ms(wav);
      final anchors = GeminiService.extractAcousticSpeechAnchors(
        env,
        chunkDurationMs: totalSec * 1000,
      );
      expect(anchors.length, equals(2));
      expect(anchors[0].$1, inInclusiveRange(1150, 1250));
      expect(anchors[0].$2, inInclusiveRange(3380, 3480));
      expect(anchors[1].$1, inInclusiveRange(6450, 6550));
      expect(anchors[1].$2, inInclusiveRange(8180, 8280));
    });

    test('EdgeTtsService.measureMp3DurationMs computes exact MPEG-2 24kHz 48kbps frame duration', () {
      // Build 100 valid MPEG-2 Layer III frames (24kHz, 48kbps, mono -> 144 bytes/frame, 24ms/frame = 2400ms!)
      // Header bytes: 0xFF 0xF3 (MPEG2=10, Layer3=01, noCRC=1) 0x64 (bitrateIdx=6=48kbps, srIdx=1=24kHz, pad=0) 0xC0 (mono)
      const frameLen = 144;
      const numFrames = 100;
      final mp3 = Uint8List(frameLen * numFrames);
      for (int f = 0; f < numFrames; f++) {
        final o = f * frameLen;
        mp3[o] = 0xFF;
        mp3[o + 1] = 0xF3;
        mp3[o + 2] = 0x64;
        mp3[o + 3] = 0xC0;
      }
      expect(EdgeTtsService.measureMp3DurationMs(mp3), equals(2400));
    });

    test('v2.0.0 Direct H.264 default, baked Preview MP4 state, and real Merge dimensions/MB formatting', () {
      // Direct H.264 (Original) is now the default export format for zero unnecessary conversion
      final defaults = AppSettings();
      expect(defaults.defaultExportFormat, equals(ExportFormat.original));

      // VideoProject persists previewVideoPath & previewRemovedOriginalVoice and clears cleanly
      final now = DateTime(2026, 12, 30);
      final proj = VideoProject(
        id: 'p_preview',
        title: 'EP01.mp4',
        videoPath: '/tmp/EP01.mp4',
        previewVideoPath: '/tmp/khmerdub_preview/p_preview.mp4',
        previewRemovedOriginalVoice: true,
        createdAt: now,
        updatedAt: now,
      );
      final restored = VideoProject.fromJson(proj.toJson());
      expect(restored.previewVideoPath, equals('/tmp/khmerdub_preview/p_preview.mp4'));
      expect(restored.previewRemovedOriginalVoice, isTrue);

      final cleared = restored.copyWith(clearPreviewVideoPath: true);
      expect(cleared.previewVideoPath, isNull);

      // VideoProbeInfo real dimensions & byte size formatter
      const probe = VideoProbeInfo(
        codec: 'h264',
        width: 1080,
        height: 1920,
        durationMs: 62000,
        hasAudio: true,
        fileSizeBytes: 25 * 1024 * 1024,
      );
      expect(probe.formattedDimensions, equals('1080×1920'));
      expect(VideoProbeInfo.formatBytes(probe.fileSizeBytes), equals('25.0 MB'));
      expect(VideoProbeInfo.formatBytes(1536 * 1024 * 1024), equals('1.50 GB'));
    });
  });

  group('GenderAiService Acoustic F0', () {
    test('distinguishes male ~120Hz pitch from female ~220Hz pitch', () {
      const sr = 16000;
      final maleWave = List<double>.generate(
        sr,
        (i) => 0.4 * math.sin(2 * math.pi * 120 * i / sr),
      );
      final femaleWave = List<double>.generate(
        sr,
        (i) => 0.4 * math.sin(2 * math.pi * 220 * i / sr),
      );

      final maleF0 = GenderAiService.estimateMedianF0Hz(maleWave, sampleRate: sr);
      final femaleF0 = GenderAiService.estimateMedianF0Hz(femaleWave, sampleRate: sr);

      expect(maleF0, isNotNull);
      expect(femaleF0, isNotNull);
      expect(maleF0!, lessThan(165));
      expect(femaleF0!, greaterThan(175));
    });

    test('YIN + Formant Gender AI resists 2nd-harmonic octave doubling on male voices and fuses Gemini prior safely', () {
      const sr = 16000;
      // Male fundamental 115 Hz with strong 2nd harmonic (230 Hz) + chest resonance:
      // Old autocorrelation often jumped to 230 Hz ("female"), YIN locks accurately to ~115 Hz ("male")!
      final harmonicMale = List<double>.generate(
        sr,
        (i) =>
            0.35 * math.sin(2 * math.pi * 115 * i / sr) +
            0.22 * math.sin(2 * math.pi * 230 * i / sr) +
            0.08 * math.sin(2 * math.pi * 345 * i / sr),
      );
      final maleRes = GenderAiService.analyzeVoiceFeatures(harmonicMale, sampleRate: sr);
      expect(maleRes, isNotNull);
      expect(maleRes!.gender, equals(SpeakerGender.male));
      expect(maleRes.medianF0Hz, inInclusiveRange(108, 122));
      expect(maleRes.confidence, greaterThan(0.70));

      // Bright female voice (230 Hz fundamental + upper vocal-tract formant at 2150 Hz)
      final brightFemale = List<double>.generate(
        sr,
        (i) =>
            0.35 * math.sin(2 * math.pi * 230 * i / sr) +
            0.18 * math.sin(2 * math.pi * 460 * i / sr) +
            0.12 * math.sin(2 * math.pi * 2150 * i / sr),
      );
      final femaleRes = GenderAiService.analyzeVoiceFeatures(brightFemale, sampleRate: sr);
      expect(femaleRes, isNotNull);
      expect(femaleRes!.gender, equals(SpeakerGender.female));
      expect(femaleRes.medianF0Hz, inInclusiveRange(220, 240));
      expect(femaleRes.confidence, greaterThan(0.75));

      // Multimodal fusion: in ambiguous overlap zone (166 Hz, low confidence), preserve Gemini audio prior!
      const ambiguousOverlap = GenderAcousticResult(
        gender: SpeakerGender.male,
        confidence: 0.25,
        medianF0Hz: 166.0,
        spectralCentroidHz: 1100.0,
        voicedFrames: 6,
      );
      expect(
        GenderAiService.fuseGenderPrediction(
          priorGender: SpeakerGender.female,
          acoustic: ambiguousOverlap,
          hasNeuralPrior: true,
        ),
        equals(SpeakerGender.female),
      );

      // Unmistakable deep male (<138 Hz, high confidence) overrides accidental Gemini female slip!
      expect(
        GenderAiService.fuseGenderPrediction(
          priorGender: SpeakerGender.female,
          acoustic: maleRes,
          hasNeuralPrior: true,
        ),
        equals(SpeakerGender.male),
      );
    });

    test('v2.1.0 Cancel All aborts RetryHelper immediately without retrying or sleeping', () async {
      bool cancelled = false;
      int attempts = 0;
      await expectLater(
        RetryHelper.runWithAutoRetry<void>(
          (_) async {
            attempts++;
            cancelled = true;
            throw const OperationCancelledException();
          },
          maxRetries: 2,
          isCancelled: () => cancelled,
        ),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(attempts, equals(1)); // Must NOT retry on cancel!
    });

    test('v2.1.0 keeps continuous 1-2 sentences intact & strictly splits 1.5s closed-mouth pause into 2 lines', () {
      const sr = 16000;
      const totalSec = 7;
      final pcm = ByteData(totalSec * sr * 2);
      // Speech 1: 0.5s..2.2s, THEN 1.5s closed-mouth pause (2.2s..3.7s), THEN Speech 2: 3.7s..5.8s!
      for (int i = (0.5 * sr).round(); i < (2.2 * sr).round(); i++) {
        pcm.setInt16(
          i * 2,
          (0.45 * math.sin(2 * math.pi * 200 * (i / sr)) * 32767).round(),
          Endian.little,
        );
      }
      for (int i = (3.7 * sr).round(); i < (5.8 * sr).round(); i++) {
        pcm.setInt16(
          i * 2,
          (0.45 * math.sin(2 * math.pi * 200 * (i / sr)) * 32767).round(),
          Endian.little,
        );
      }
      final wav = GeminiService.buildWavBytes(pcm.buffer.asUint8List());
      final env = GeminiService.computeSpeechEnvelope10ms(wav);

      // Suppose Gemini accidentally glued both sides of the 1.5s silence into one 0.5s..5.8s block:
      const mergedAcrossPause = SrtSegment(
        id: 'seg_1',
        index: 1,
        startMs: 500,
        endMs: 5800,
        originalText: '行那就一百五一部。你现在马上拿过来吧。',
        khmerText: '',
        gender: SpeakerGender.male,
      );

      final split = GeminiService.splitSegmentsOnSilencePauses(
        envelope: env,
        segments: const [mergedAcrossPause],
        chunkOffsetMs: 0,
        chunkDurationMs: totalSec * 1000,
      );
      expect(split.length, equals(2));
      expect(split[0].startMs, inInclusiveRange(490, 560));
      expect(split[0].endMs, inInclusiveRange(2180, 2280));
      expect(split[1].startMs, inInclusiveRange(3690, 3760));
      expect(split[1].endMs, inInclusiveRange(5750, 5850));

      // Meanwhile a continuous speech block (0.5s..2.2s with NO pause) stays 1 single phrase!
      const continuousSeg = SrtSegment(
        id: 'seg_c',
        index: 1,
        startMs: 500,
        endMs: 2200,
        originalText: '行那就一百五一部，你现在拿过来吧。',
        khmerText: '',
        gender: SpeakerGender.male,
      );
      final kept = GeminiService.splitSegmentsOnSilencePauses(
        envelope: env,
        segments: const [continuousSeg],
        chunkOffsetMs: 0,
        chunkDurationMs: totalSec * 1000,
      );
      expect(kept.length, equals(1));
    });

    test('v2.2.0 splits back-to-back Male -> Female speaker switch even with 0ms gap and ignores same-speaker intonation', () {
      const sr = 16000;
      const totalSec = 4;
      final pcm = List<double>.filled(totalSec * sr, 0.0);

      // First 2.0s: Male (115 Hz + harmonics), immediately followed by Female (230 Hz + brightness) at 2.0s (0ms gap!)
      for (int i = 0; i < 2 * sr; i++) {
        pcm[i] =
            0.35 * math.sin(2 * math.pi * 115 * i / sr) +
            0.18 * math.sin(2 * math.pi * 230 * i / sr);
      }
      for (int i = 2 * sr; i < 4 * sr; i++) {
        pcm[i] =
            0.35 * math.sin(2 * math.pi * 230 * i / sr) +
            0.15 * math.sin(2 * math.pi * 2150 * i / sr);
      }

      const gluedTurn = SrtSegment(
        id: 'seg_mix',
        index: 1,
        startMs: 0,
        endMs: 4000,
        originalText: '你今天去哪里呀？我马上就回家了。',
        khmerText: '',
        gender: SpeakerGender.male,
      );

      final split = GenderAiService.splitSegmentsBySpeakerChangePcm(
        pcmSamples: pcm,
        segments: const [gluedTurn],
        sampleRate: sr,
      );
      expect(split.length, equals(2));
      expect(split[0].gender, equals(SpeakerGender.male));
      expect(split[0].endMs, inInclusiveRange(1850, 2150));
      expect(split[1].gender, equals(SpeakerGender.female));
      expect(split[1].startMs, inInclusiveRange(1850, 2150));

      // Single male speaker changing emotional pitch slightly (115 Hz -> 132 Hz) must NOT split!
      final singleMale = List<double>.filled(totalSec * sr, 0.0);
      for (int i = 0; i < 2 * sr; i++) {
        singleMale[i] = 0.35 * math.sin(2 * math.pi * 115 * i / sr);
      }
      for (int i = 2 * sr; i < 4 * sr; i++) {
        singleMale[i] = 0.35 * math.sin(2 * math.pi * 132 * i / sr);
      }
      final unsplit = GenderAiService.splitSegmentsBySpeakerChangePcm(
        pcmSamples: singleMale,
        segments: const [gluedTurn],
        sampleRate: sr,
      );
      expect(unsplit.length, equals(1));
    });
  });

  group('VocalRemoverService UVR-MDX-NET-Inst_HQ_3.onnx (v3.0.0)', () {
    test('uses UVR-MDX-NET-Inst_HQ_3.onnx exclusively with official GitHub release URL', () {
      expect(
        VocalRemoverService.modelFileName,
        equals('UVR-MDX-NET-Inst_HQ_3.onnx'),
      );
      expect(
        VocalRemoverService.modelDownloadUrl,
        endsWith('/UVR-MDX-NET-Inst_HQ_3.onnx'),
      );
      expect(
        VocalRemoverEngine.values,
        equals([VocalRemoverEngine.uvrMdxNetHq3]),
      );
      expect(
        VocalRemoverEngine.uvrMdxNetHq3.title,
        equals('UVR-MDX-NET-Inst_HQ_3.onnx'),
      );
    });

    test('maskCenterVocalSample mutes center dialogue to 0 while keeping stereo side BGM intact', () {
      // Pure center vocal (L == R == 0.8) -> completely masked!
      final vocal = VocalRemoverService.maskCenterVocalSample(
        left: 0.8,
        right: 0.8,
        vocalGain: 0.0,
      );
      expect(vocal.left, closeTo(0.0, 0.001));
      expect(vocal.right, closeTo(0.0, 0.001));

      // Pure wide stereo BGM/SFX (L = 0.6, R = -0.6) -> preserved 100%!
      final bgm = VocalRemoverService.maskCenterVocalSample(
        left: 0.6,
        right: -0.6,
        vocalGain: 0.0,
      );
      expect(bgm.left, closeTo(0.6, 0.001));
      expect(bgm.right, closeTo(-0.6, 0.001));
    });

    test('buildDucking20Filter ducks original audio to 0.20 during speech and persists UVR engine', () {
      const segs = [
        SrtSegment(id: '1', index: 1, startMs: 1000, endMs: 2500, originalText: 'Hi', khmerText: 'សួស្តី'),
      ];
      final duck = FfmpegService.buildDucking20Filter(segs, backgroundVolume: 0.45);
      expect(duck, contains("volume=0.20:enable='between(t,1.000,2.650)'"));
      expect(duck, contains("volume=0.45:enable='not(between(t,1.000,2.650))'"));

      // AppSettings persists legacy JSON safely and defaults to UVR-MDX-NET-Inst_HQ_3.onnx
      final legacyRestored = AppSettings.fromJson({'vocalRemoverEngine': 'fastFfmpeg'});
      expect(
        legacyRestored.vocalRemoverEngine,
        equals(VocalRemoverEngine.uvrMdxNetHq3),
      );

      // VideoProject persists OriginalAudioMode + previewAudioMode + checkpoint.noVocalsWavPath
      final now = DateTime(2026, 12, 30);
      final pItem = VideoProject(
        id: 'p_vr',
        title: 'Drama.mp4',
        videoPath: '/tmp/Drama.mp4',
        originalAudioMode: OriginalAudioMode.muteAll,
        previewAudioMode: OriginalAudioMode.removeVocalsOnly,
        checkpoint: const ProjectCheckpoint(noVocalsWavPath: '/tmp/no_vocals_abc.wav'),
        createdAt: now,
        updatedAt: now,
      );
      final restored = VideoProject.fromJson(pItem.toJson());
      expect(restored.originalAudioMode, equals(OriginalAudioMode.muteAll));
      expect(restored.previewAudioMode, equals(OriginalAudioMode.removeVocalsOnly));
      expect(restored.checkpoint.noVocalsWavPath, equals('/tmp/no_vocals_abc.wav'));
    });
  });

  group('KhmerDub AI Widget Smoke Tests', () {
    testWidgets('renders header, 4 tabs, Home import CTA without Demo button', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      await state.initialize();

      await tester.pumpWidget(KhmerDubApp(appState: state));
      await tester.pumpAndSettle();

      // Header elements
      expect(find.text('KhmerDub AI'), findsOneWidget);
      expect(find.text('arm64-v8a'), findsOneWidget);
      expect(find.text('Offline AI ត្រៀមរួច'), findsOneWidget);

      // Home import CTA (no Demo button)
      expect(find.text('ជ្រើសរើសវីដេអូពីទូរស័ព្ទ'), findsOneWidget);
      expect(find.textContaining('Demo'), findsNothing);

      // 4 Bottom Navigation Tabs
      expect(find.text('ទំព័រដើម'), findsOneWidget);
      expect(find.text('បកប្រែជាបាច់'), findsOneWidget);
      expect(find.text('កែសម្រួល'), findsOneWidget);
      expect(find.text('ការកំណត់'), findsOneWidget);

      // Switch to Batch tab and verify Idle controls
      await tester.tap(find.text('បកប្រែជាបាច់'));
      await tester.pumpAndSettle();
      expect(find.text('នាំចេញស្វ័យប្រវត្តិ (Auto Export)'), findsOneWidget);
      expect(find.text('តន្ត្រីផ្ទៃខាងក្រោយ (Background Music)'), findsOneWidget);
      expect(find.text('បន្ថែមវីដេអូ'), findsOneWidget);
      expect(find.text('បញ្ចូលវីដេអូ (Merge)'), findsOneWidget);
      expect(find.text('ចាប់ផ្តើម (Start)'), findsOneWidget);

      // Running controls must be hidden in Idle state
      expect(find.text('ផ្អាក (Pause)'), findsNothing);
      expect(find.text('បោះបង់ទាំងអស់ (Cancel All)'), findsNothing);

      // Switch to Settings tab and verify Gemini 3.1 Flash Lite + Engine controls
      await tester.tap(find.text('ការកំណត់'));
      await tester.pumpAndSettle();
      expect(find.text('Sherpa-ONNX (Offline)'), findsOneWidget);
      expect(find.text('Gemini AI (Online)'), findsOneWidget);
      expect(find.text('gemini-3.1-flash-lite'), findsOneWidget);
      expect(find.text('Auto-Switch Key'), findsOneWidget);
    });
  });

  group('v2.5.0 Theme, Onset Lock & Sync Guards', () {
    test('AppSettings.isDarkMode persists cleanly and defaults to true', () {
      const defaults = AppSettings();
      expect(defaults.isDarkMode, isTrue);
      final light = defaults.copyWith(isDarkMode: false);
      final restored = AppSettings.fromJson(light.toJson());
      expect(restored.isDarkMode, isFalse);
    });

    test('EditorScreen never highlights or speaks before segment startMs', () {
      const segs = [
        SrtSegment(
          id: 's1',
          index: 1,
          startMs: 1800,
          endMs: 3200,
          originalText: '你好',
          khmerText: 'សួស្តី',
        ),
      ];
      expect(EditorScreen.findActiveSegmentIndex(segs, 0), equals(-1));
      expect(EditorScreen.findActiveSegmentIndex(segs, 1799), equals(-1));
      expect(EditorScreen.findSpokenSegmentIndex(segs, 1799), equals(-1));
      expect(EditorScreen.findSpokenSegmentIndex(segs, 1800), equals(0));
      expect(EditorScreen.findSpokenSegmentIndex(segs, 3201), equals(-1));
    });

    test('snapRangeToSpeechEnvelope requires 3 consecutive voiced frames and ignores 1-frame click', () {
      const sr = 16000;
      const totalSec = 3;
      final pcm = ByteData(totalSec * sr * 2);
      // 1-frame click (10ms = 160 samples) at 0.30s must NOT trigger early onset
      for (int i = (0.30 * sr).round(); i < (0.31 * sr).round(); i++) {
        pcm.setInt16(
          i * 2,
          (0.6 * math.sin(2 * math.pi * 500 * (i / sr)) * 32767).round(),
          Endian.little,
        );
      }
      // Real sustained speech starts at 0.60s and ends at 1.50s
      for (int i = (0.60 * sr).round(); i < (1.50 * sr).round(); i++) {
        pcm.setInt16(
          i * 2,
          (0.45 * math.sin(2 * math.pi * 220 * (i / sr)) * 32767).round(),
          Endian.little,
        );
      }
      final wav = GeminiService.buildWavBytes(pcm.buffer.asUint8List());
      final env = GeminiService.computeSpeechEnvelope10ms(wav);
      final (snappedStart, snappedEnd) = GeminiService.snapRangeToSpeechEnvelope(
        envelope: env,
        localStartMs: 250,
        localEndMs: 1500,
        maxDurationMs: totalSec * 1000,
      );
      expect(snappedStart, greaterThanOrEqualTo(540));
      expect(snappedStart, lessThanOrEqualTo(620));
      expect(snappedEnd, greaterThanOrEqualTo(1480));
    });
  });

  group('v2.6.0 Studio Overlay, Protected Clear & Key Auto-Refresh', () {
    test('VideoOverlaySettings persists blur bar, color grading & subtitle toggle', () {
      const defaults = VideoOverlaySettings();
      expect(defaults.showSubtitles, isTrue);
      expect(defaults.blurBarEnabled, isFalse);
      expect(defaults.hasColorAdjustments, isFalse);

      final custom = defaults.copyWith(
        showSubtitles: false,
        subtitleFontSize: 16,
        subtitleColorHex: 0xFFFDE047,
        blurBarEnabled: true,
        blurBarY: 0.75,
        blurBarHeight: 0.14,
        videoBrightness: 0.15,
        videoContrast: 1.2,
      );
      expect(custom.hasColorAdjustments, isTrue);
      expect(custom.buildColorMatrix().length, equals(20));

      final restored = VideoOverlaySettings.fromJson(custom.toJson());
      expect(restored.showSubtitles, isFalse);
      expect(restored.subtitleFontSize, equals(16));
      expect(restored.subtitleColorHex, equals(0xFFFDE047));
      expect(restored.blurBarEnabled, isTrue);
      expect(restored.blurBarY, closeTo(0.75, 0.001));
    });

    test('StorageCleanupService protects active TTS, WAV, no_vocals & preview files', () async {
      final tempRoot = await Directory.systemTemp.createTemp('khmerdub_t_');
      final docsRoot = await Directory.systemTemp.createTemp('khmerdub_d_');
      try {
        final activeTts = File('${tempRoot.path}/khmerdub_tts_cache/keep.mp3')
          ..createSync(recursive: true)
          ..writeAsBytesSync([1, 2, 3]);
        final activePreview = File('${docsRoot.path}/khmerdub_preview/p1.mp4')
          ..createSync(recursive: true)
          ..writeAsBytesSync([4, 5, 6]);
        final orphanFile = File('${tempRoot.path}/khmerdub_tts_cache/orphan.mp3')
          ..createSync(recursive: true)
          ..writeAsBytesSync([7, 8, 9, 10]);

        final now = DateTime(2026, 12, 30);
        final proj = VideoProject(
          id: 'p1',
          title: 'EP01.mp4',
          videoPath: '${docsRoot.path}/ep01.mp4',
          previewVideoPath: activePreview.path,
          segments: [
            SrtSegment(
              id: 's1',
              index: 1,
              startMs: 0,
              endMs: 1000,
              originalText: 'hi',
              khmerText: 'សួស្តី',
              ttsAudioPath: activeTts.path,
            ),
          ],
          createdAt: now,
          updatedAt: now,
        );

        final svc = StorageCleanupService();
        final res = await svc.cleanTemporaryFiles(
          [proj],
          tempDirOverride: tempRoot,
          docsDirOverride: docsRoot,
        );
        expect(activeTts.existsSync(), isTrue);
        expect(activePreview.existsSync(), isTrue);
        expect(orphanFile.existsSync(), isFalse);
        expect(res.deletedFiles, equals(1));
      } finally {
        await tempRoot.delete(recursive: true);
        await docsRoot.delete(recursive: true);
      }
    });

    test('GeminiApiKey auto-refreshes after cooldown expires', () {
      final now = DateTime(2026, 12, 30, 12, 0, 0);
      final kRecent429 = GeminiApiKey(
        id: 'k1',
        label: 'Key 1',
        apiKey: 'AIzaSyTest123456',
        status: ApiKeyStatus.exhausted,
        lastError: 'HTTP 429',
        exhaustedAt: now.subtract(const Duration(seconds: 20)),
      );
      expect(kRecent429.isCooldownElapsed(now), isFalse);

      final kExpired429 = kRecent429.copyWith(
        exhaustedAt: now.subtract(const Duration(seconds: 65)),
      );
      expect(kExpired429.isCooldownElapsed(now), isTrue);

      final kExpired500 = kRecent429.copyWith(
        lastError: 'HTTP 503',
        exhaustedAt: now.subtract(const Duration(seconds: 20)),
      );
      expect(kExpired500.isCooldownElapsed(now), isTrue);
    });
  });

  group('v2.9.0 Blur Bar Integer Pixels & 0%/100% Speech Gate', () {
    test('buildVideoOverlayFilter produces safe integer crop/overlay bounds without escaped commas', () {
      final filter = FfmpegService.buildVideoOverlayFilter(
        const VideoOverlaySettings(
          blurBarEnabled: true,
          blurBarY: 0.90,
          blurBarHeight: 0.13,
          blurBarStrength: 22,
        ),
        sourceWidth: 1080,
        sourceHeight: 1920,
      );
      expect(filter, isNotNull);
      expect(filter, isNot(contains(r'\,')));
      expect(filter, contains('crop=1080:250:0:1670'));
      expect(filter, contains('overlay=0:1670[vout]'));
      expect(filter, contains('boxblur=luma_radius=20:'));
    });

    test('buildSpeechZeroGate100BgFilter mutes to 0 during speech and restores 100% outside', () {
      const segs = [
        SrtSegment(
          id: 's1',
          index: 1,
          startMs: 1000,
          endMs: 2500,
          originalText: 'a',
          khmerText: 'ក',
        ),
        SrtSegment(
          id: 's2',
          index: 2,
          startMs: 5000,
          endMs: 6200,
          originalText: 'b',
          khmerText: 'ខ',
        ),
      ];
      final filter = FfmpegService.buildSpeechZeroGate100BgFilter(segs);
      expect(filter, startsWith("[0:a]volume=0:enable='"));
      expect(filter, contains('between(t,1.000,2.540)+between(t,5.000,6.240)'));
      expect(filter, isNot(contains('volume=0.32')));
      expect(filter, endsWith('[orig]'));
      expect(OriginalAudioMode.muteSpeechKeep100Bg.title, contains('100%'));

      // Verify configurable 1.0s (1000ms) restore delay holds 0% until 1s after speech ends
      final filter1s = FfmpegService.buildSpeechZeroGate100BgFilter(
        segs,
        tailHoldMs: 1000,
      );
      expect(filter1s, contains('between(t,1.000,3.500)+between(t,5.000,7.200)'));

      // AppSettings persists defaultOriginalAudioMode & speechRestoreDelayMs clamped 0..1000
      const defaults = AppSettings();
      expect(defaults.defaultOriginalAudioMode, equals(OriginalAudioMode.muteSpeechKeep100Bg));
      expect(defaults.speechRestoreDelayMs, equals(1000));
      final custom = defaults.copyWith(speechRestoreDelayMs: 650);
      final restored = AppSettings.fromJson(custom.toJson());
      expect(restored.speechRestoreDelayMs, equals(650));
      expect(defaults.copyWith(speechRestoreDelayMs: 2500).speechRestoreDelayMs, equals(1000));
    });

    test('v3.0.2 buildSmoothSpeechAtempoChain uses two-stage cascaded atempo up to 2.0x', () {
      expect(FfmpegService.buildSmoothSpeechAtempoChain(1.0), isEmpty);
      expect(FfmpegService.buildSmoothSpeechAtempoChain(1.3), equals('atempo=1.300'));
      // 2.0x splits into sqrt(2)=1.414 x 1.414 for cleaner undistorted Khmer speech
      expect(
        FfmpegService.buildSmoothSpeechAtempoChain(2.0),
        equals('atempo=1.414,atempo=1.414'),
      );
      final maxFactor = FfmpegService.computeAlignedAtempoFactor(
        actualTtsMs: 4200,
        segmentStartMs: 0,
        segmentDurationMs: 1500,
        nextSegmentStartMs: 1600,
      );
      expect(maxFactor, equals(2.0));
    });
  });
}
