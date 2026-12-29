import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
import 'package:khmerdub_ai/services/srt_segmenter.dart';

void main() {
  group('SrtSegmenter (Short 1–3s Phrases, Dialogue-Only Music Filter & SRT)', () {
    test('filters out music-only and sound-effect cues like (តន្ត្រីសោកសៅ)', () {
      expect(SrtSegmenter.isNonSpeechCue('(តន្ត្រីសោកសៅ)'), isTrue);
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
          startMs: 2500,
          endMs: 4500,
          originalText: 'We must leave now.',
          khmerText: 'យើងត្រូវចាកចេញឥឡូវនេះ។',
        ),
      ];
      final cleaned = SrtSegmenter.filterNonSpeechSegments(input);
      expect(cleaned.length, 1);
      expect(cleaned.first.index, 1);
      expect(cleaned.first.khmerText, 'យើងត្រូវចាកចេញឥឡូវនេះ។');
    });

    test('splits long segment (>3.1s) into short 1-3s phrases', () {
      const longSeg = SrtSegment(
        id: '1',
        index: 1,
        startMs: 0,
        endMs: 9000,
        originalText:
            'Hello everyone welcome back. Today we build KhmerDub AI. Let us test voice dubbing right now.',
        khmerText: '',
      );

      final chunks = SrtSegmenter.enforceShortPhrases([longSeg]);
      expect(chunks.length, greaterThanOrEqualTo(3));
      for (final c in chunks) {
        expect(c.durationMs, lessThanOrEqualTo(3500));
        expect(c.originalText.trim(), isNotEmpty);
      }
      expect(chunks.first.startMs, 0);
      expect(chunks.last.endMs, 9000);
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

  group('FfmpegService Codec, Vocal-Only Removal & Original Resolution Merge', () {
    test('builds stereo vocal-removal filter preserving low bass and stereo music/SFX', () {
      final stereoFilter = FfmpegService.buildVocalRemovalFilter(audioChannels: 2);
      expect(stereoFilter, contains('lowpass=f=160'));
      expect(stereoFilter, contains('c0-0.95*c1'));
      expect(stereoFilter, contains('[orig]'));

      final monoFilter = FfmpegService.buildVocalRemovalFilter(audioChannels: 1);
      expect(monoFilter, contains('equalizer=f=1000'));
      expect(monoFilter, contains('[orig]'));
    });

    test('forces H.265/HEVC to libx264 ultrafast fastdecode -threads 0 without scaling', () {
      final args = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.original,
        isSourceHevc: true,
      );
      expect(args, contains('-c:v libx264'));
      expect(args, contains('-preset ultrafast'));
      expect(args, contains('-tune fastdecode'));
      expect(args, contains('-crf 24'));
      expect(args, contains('-threads 0'));
      expect(args, contains('-pix_fmt yuv420p'));
      expect(args, isNot(contains('-vf')));
      expect(args, isNot(contains('-c:v copy')));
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

    test('decideMergeStrategy uses ultrafast no-scale H.264 when any video is H.265', () {
      const probes = [
        VideoProbeInfo(codec: 'hevc', width: 1080, height: 1920, durationMs: 5000),
        VideoProbeInfo(codec: 'h264', width: 1080, height: 1920, durationMs: 6000),
      ];
      expect(
        FfmpegService.decideMergeStrategy(probes, MergeResolutionMode.original),
        equals(MergeStrategy.originalTranscodeNoScale),
      );
    });
  });

  group('EdgeTtsService Dual Khmer Neural Engine & WAV Wrapping', () {
    test('maps Khmer Male/Female voices cleanly to Gemini neural voices', () {
      expect(EdgeTtsService.mapToGeminiVoiceName('km-KH-PisethNeural'), equals('Charon'));
      expect(EdgeTtsService.mapToGeminiVoiceName('km-KH-SreymomNeural'), equals('Kore'));
      expect(EdgeTtsService.isMaleVoiceOption('km-KH-PisethNeural'), isTrue);
      expect(EdgeTtsService.isMaleVoiceOption('km-KH-SreymomNeural'), isFalse);
    });

    test('wraps raw 16-bit PCM bytes into a valid 44-byte RIFF WAVE header', () {
      final pcm = Uint8List(480);
      final wav = EdgeTtsService.wrapPcm16AsWav(pcm, sampleRate: 24000);
      expect(wav.length, equals(44 + 480));
      expect(String.fromCharCodes(wav.sublist(0, 4)), equals('RIFF'));
      expect(String.fromCharCodes(wav.sublist(8, 12)), equals('WAVE'));
    });

    test('generates deterministic SHA-256 cache keys & SSML rate', () {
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
      expect(k1, equals(k2));
      expect(EdgeTtsService.formatSsmlRate(1.3), equals('+30%'));
      expect(EdgeTtsService.formatSsmlRate(1.0), equals('+0%'));
    });
  });

  group('Two-Way SRT Sync & Smart Retry/Checkpoint Recovery', () {
    test('findActiveSegmentIndex matches exact range and nearest previous gap', () {
      const segs = [
        SrtSegment(id: '1', index: 1, startMs: 1000, endMs: 2500, originalText: 'A', khmerText: 'ក'),
        SrtSegment(id: '2', index: 2, startMs: 4000, endMs: 6000, originalText: 'B', khmerText: 'ខ'),
        SrtSegment(id: '3', index: 3, startMs: 7500, endMs: 9000, originalText: 'C', khmerText: 'គ'),
      ];
      expect(EditorScreen.findActiveSegmentIndex(segs, 500), equals(-1));
      expect(EditorScreen.findActiveSegmentIndex(segs, 1500), equals(0));
      expect(EditorScreen.findActiveSegmentIndex(segs, 3200), equals(0));
      expect(EditorScreen.findActiveSegmentIndex(segs, 4000), equals(1));
      expect(EditorScreen.findActiveSegmentIndex(segs, 12000), equals(2));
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
}
