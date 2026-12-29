import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:khmerdub_ai/main.dart';
import 'package:khmerdub_ai/models/app_settings.dart';
import 'package:khmerdub_ai/models/gemini_key.dart';
import 'package:khmerdub_ai/models/srt_segment.dart';
import 'package:khmerdub_ai/models/video_project.dart';
import 'package:khmerdub_ai/providers/app_state.dart';
import 'package:khmerdub_ai/services/edge_tts_service.dart';
import 'package:khmerdub_ai/services/ffmpeg_service.dart';
import 'package:khmerdub_ai/services/gemini_service.dart';
import 'package:khmerdub_ai/services/gender_ai_service.dart';
import 'package:khmerdub_ai/services/srt_segmenter.dart';

void main() {
  group('SrtSegmenter (Short 1–3s Phrases & SRT)', () {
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

  group('FfmpegService Codec, Ultrafast & Original Resolution Merge', () {
    test('forces H.265/HEVC to libx264 ultrafast without -vf scaling on Original Resolution', () {
      final args = FfmpegService.buildVideoCodecArgs(
        format: ExportFormat.original,
        isSourceHevc: true,
      );
      expect(args, contains('-c:v libx264'));
      expect(args, contains('-preset ultrafast'));
      expect(args, contains('-crf 23'));
      expect(args, contains('-pix_fmt yuv420p'));
      expect(args, isNot(contains('-vf')));
      expect(args, isNot(contains('-c:v copy')));
    });

    test('copies H.264 stream directly without resizing on Original Resolution', () {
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

    test('decideMergeStrategy preserves first video resolution when dimensions differ', () {
      const probes = [
        VideoProbeInfo(codec: 'h264', width: 1080, height: 1920, durationMs: 5000),
        VideoProbeInfo(codec: 'h264', width: 720, height: 1280, durationMs: 6000),
      ];
      expect(
        FfmpegService.decideMergeStrategy(probes, MergeResolutionMode.original),
        equals(MergeStrategy.originalTranscodeMatchFirst),
      );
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

  group('GenderAiService Acoustic F0 & EdgeTtsService Cache', () {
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

    test('EdgeTtsService generates deterministic SHA-256 cache keys & SSML rate', () {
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
