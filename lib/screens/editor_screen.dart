import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import '../models/app_settings.dart';
import '../models/pipeline_checkpoint.dart';
import '../models/srt_segment.dart';
import '../models/video_project.dart';
import '../providers/app_state.dart';
import '../services/edge_tts_service.dart';
import '../services/ffmpeg_service.dart';
import '../theme/app_theme.dart';

class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key});

  /// Computes the active SRT index for [positionMs] (visual highlight):
  /// - Returns the segment containing [positionMs] (`startMs <= pos <= endMs`).
  /// - If between two segments, keeps the nearest previous segment highlighted.
  /// - Returns -1 if [segments] is empty or before the first segment.
  static int findActiveSegmentIndex(List<SrtSegment> segments, int positionMs) {
    if (segments.isEmpty) return -1;
    int nearestPrevious = -1;
    for (int i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (positionMs >= seg.startMs && positionMs <= seg.endMs) {
        return i;
      }
      if (seg.startMs <= positionMs) {
        nearestPrevious = i;
      } else {
        break;
      }
    }
    return nearestPrevious;
  }

  /// Strict spoken-dialogue hit check for triggering Edge TTS dub clips:
  /// Returns the index ONLY when [positionMs] is strictly inside a spoken
  /// segment (`startMs <= positionMs <= endMs`).
  static int findSpokenSegmentIndex(List<SrtSegment> segments, int positionMs) {
    for (int i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (positionMs >= seg.startMs && positionMs <= seg.endMs) {
        return i;
      }
      if (seg.startMs > positionMs) break;
    }
    return -1;
  }

  /// Returns true when original video audio should stay muted 100% under
  /// Remove Original Voice mode: strictly during spoken dialogue PLUS a
  /// [tailHoldMs] (default `1000ms` = 1 full second) hold after speech ends
  /// before original music/ambient/singing returns to 100%.
  static bool isOriginalAudioMutedAt(
    List<SrtSegment> segments,
    int positionMs, {
    int tailHoldMs = 1000,
  }) {
    for (final seg in segments) {
      if (seg.endMs <= seg.startMs) continue;
      if (positionMs >= seg.startMs && positionMs <= seg.endMs + tailHoldMs) {
        return true;
      }
      if (seg.startMs > positionMs) break;
    }
    return false;
  }

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen>
    with WidgetsBindingObserver {
  static const double _estimatedCardExtent = 172.0;

  VideoPlayerController? _videoController;
  String? _loadedVideoPath;
  bool _isMuted = false;

  // Live Dubbed Video Preview (Edge TTS + Dialogue-Gated Original Voice Mute)
  final AudioPlayer _previewDubPlayer = AudioPlayer();
  Timer? _highFreqSyncTimer;
  int _lastReportedPosMs = 0;
  DateTime? _lastReportedPosTime;
  bool _previewDubEnabled = true;
  String? _currentPreviewSegmentId;
  int _currentPreviewSegmentEndMs = -1;
  double _lastAppliedVideoVolume = 1.0;
  bool _wasVideoPlaying = false;
  bool _isInSpokenDialogue = false;

  // Strict Two-Way SRT & Video Scrubbing Sync state
  final ScrollController _srtScrollController = ScrollController();
  final Map<String, GlobalKey> _segmentKeys = {};
  bool _isScrubbing = false;
  int _scrubPositionMs = 0;
  int _activeSegmentIndex = -1;
  int _lastScrolledIndex = -1;
  int _scrollToken = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _stopHighFreqSyncTimer();
      _stopPreviewDubAudio();
      final posMs = _videoController?.value.position.inMilliseconds ?? 0;
      if (posMs > 0 && mounted) {
        context.read<AppState>().updateActiveProjectVideoPosition(posMs);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopHighFreqSyncTimer();
    _videoController?.removeListener(_onVideoControllerTick);
    _videoController?.dispose();
    _previewDubPlayer.dispose();
    _srtScrollController.dispose();
    super.dispose();
  }

  void _ensureHighFreqSyncTimer() {
    if (_highFreqSyncTimer != null) return;
    // 40ms precision clock eliminates Android VideoPlayer's 300-500ms tick lag!
    _highFreqSyncTimer = Timer.periodic(const Duration(milliseconds: 40), (_) {
      if (!mounted || _videoController == null || _isScrubbing) return;
      final val = _videoController!.value;
      if (!val.isInitialized || !val.isPlaying) {
        _stopHighFreqSyncTimer();
        return;
      }
      int posMs = val.position.inMilliseconds;
      // Interpolate smoothly between native ExoPlayer position polls.
      if (posMs == _lastReportedPosMs && _lastReportedPosTime != null) {
        final elapsed =
            DateTime.now().difference(_lastReportedPosTime!).inMilliseconds;
        posMs = (_lastReportedPosMs + elapsed)
            .clamp(0, val.duration.inMilliseconds);
      } else {
        _lastReportedPosMs = posMs;
        _lastReportedPosTime = DateTime.now();
      }
      _updateActiveSegmentForPosition(posMs, isScrubbing: false);
      _syncLiveDubPreviewAudio(posMs, isPlaying: true);
    });
  }

  void _stopHighFreqSyncTimer() {
    _highFreqSyncTimer?.cancel();
    _highFreqSyncTimer = null;
  }

  void _stopPreviewDubAudio() {
    _currentPreviewSegmentId = null;
    _currentPreviewSegmentEndMs = -1;
    _previewDubPlayer.stop().catchError((_) {});
  }

  void _setVideoVolumeGuarded(double targetVol) {
    final controller = _videoController;
    if (controller == null || !controller.value.isInitialized) return;
    if ((targetVol - _lastAppliedVideoVolume).abs() > 0.01) {
      _lastAppliedVideoVolume = targetVol;
      controller.setVolume(targetVol).catchError((_) {});
    }
  }

  GlobalKey _keyForSegment(String segmentId) {
    return _segmentKeys.putIfAbsent(segmentId, () => GlobalKey());
  }

  bool _isPlayingBakedPreview = false;

  void _syncVideoController(VideoProject? project) {
    final bakedPreview = project?.previewVideoPath;
    final hasBakedPreview = _previewDubEnabled &&
        bakedPreview != null &&
        bakedPreview.isNotEmpty &&
        File(bakedPreview).existsSync();
    final targetPath = hasBakedPreview ? bakedPreview : project?.videoPath;
    if (targetPath == _loadedVideoPath &&
        hasBakedPreview == _isPlayingBakedPreview) {
      return;
    }

    final int resumePosMs = _videoController != null &&
            _videoController!.value.isInitialized
        ? _videoController!.value.position.inMilliseconds
        : (project?.lastVideoPositionMs ?? 0);

    _stopHighFreqSyncTimer();
    _stopPreviewDubAudio();
    _videoController?.removeListener(_onVideoControllerTick);
    _videoController?.dispose();
    _videoController = null;
    _loadedVideoPath = targetPath;
    _isPlayingBakedPreview = hasBakedPreview;
    _lastReportedPosMs = 0;
    _lastReportedPosTime = null;
    _activeSegmentIndex = -1;
    _lastScrolledIndex = -1;
    _wasVideoPlaying = false;
    _isInSpokenDialogue = false;
    _lastAppliedVideoVolume = _isMuted ? 0.0 : 1.0;
    _segmentKeys.clear();

    if (targetPath != null &&
        targetPath.isNotEmpty &&
        File(targetPath).existsSync()) {
      final controller = VideoPlayerController.file(File(targetPath));
      _videoController = controller;
      controller.initialize().then((_) async {
        if (!mounted) return;
        _lastAppliedVideoVolume = _isMuted ? 0.0 : 1.0;
        await controller.setVolume(_lastAppliedVideoVolume);
        if (resumePosMs > 0 &&
            resumePosMs < controller.value.duration.inMilliseconds) {
          await controller.seekTo(Duration(milliseconds: resumePosMs));
        }
        if (mounted) {
          _updateActiveSegmentForPosition(
            controller.value.position.inMilliseconds,
            isScrubbing: false,
          );
          setState(() {});
        }
      }).catchError((_) {});
      controller.addListener(_onVideoControllerTick);
    }
  }

  void _onVideoControllerTick() {
    if (!mounted || _videoController == null) return;
    final val = _videoController!.value;
    final isPlaying = val.isPlaying;

    if (isPlaying && !_isScrubbing) {
      _ensureHighFreqSyncTimer();
    } else if (!isPlaying) {
      _stopHighFreqSyncTimer();
    }

    if (!_isScrubbing) {
      final posMs = val.position.inMilliseconds;
      _lastReportedPosMs = posMs;
      _lastReportedPosTime = DateTime.now();
      _updateActiveSegmentForPosition(posMs, isScrubbing: false);
      _syncLiveDubPreviewAudio(posMs, isPlaying: isPlaying);
      if (posMs > 0) {
        context.read<AppState>().updateActiveProjectVideoPosition(posMs);
      }
    }
    setState(() {});
  }

  /// Synchronizes Preview audio:
  /// - When playing the **baked Preview MP4** (auto-muxed right after Button 2
  ///   «២. បង្កើតសំឡេង»!), the Khmer dub + dialogue-gated music/SFX are ALREADY
  ///   mixed natively inside the MP4 (100% frame-accurate, zero dual-player lag!).
  /// - Otherwise falls back to strict on-mouth real-time overlay (zero early pre-trigger!).
  void _syncLiveDubPreviewAudio(int posMs, {required bool isPlaying}) {
    final appState = context.read<AppState>();
    final project = appState.activeProject;
    if (project == null) return;

    // Baked Preview MP4 already has exact Khmer dubbing + dialogue-gated original audio mixed in!
    if (_isPlayingBakedPreview) {
      if (_currentPreviewSegmentId != null) {
        _stopPreviewDubAudio();
      }
      _wasVideoPlaying = isPlaying;
      _isInSpokenDialogue = isPlaying &&
          EditorScreen.isOriginalAudioMutedAt(
            project.segments,
            posMs,
            tailHoldMs: 150,
          );
      _setVideoVolumeGuarded(_isMuted ? 0.0 : 1.0);
      return;
    }

    if (!isPlaying) {
      if (_wasVideoPlaying) {
        _wasVideoPlaying = false;
        _stopPreviewDubAudio();
      }
      _isInSpokenDialogue = false;
      _setVideoVolumeGuarded(_isMuted ? 0.0 : 1.0);
      return;
    }

    _wasVideoPlaying = true;
    // STRICT LIP-ONSET: NEVER trigger before posMs >= seg.startMs!
    final spokenIdx = EditorScreen.findSpokenSegmentIndex(
      project.segments,
      posMs,
    );
    final isGatedMutedWindow = EditorScreen.isOriginalAudioMutedAt(
      project.segments,
      posMs,
      tailHoldMs: 150,
    );
    _isInSpokenDialogue = isGatedMutedWindow;

    final hasAnyDub = project.segments.any(
      (s) => s.ttsAudioPath != null && s.ttsAudioPath!.isNotEmpty,
    );
    final bgVol = appState.settings.backgroundAudioVolume.clamp(0.0, 1.0);

    final double targetVideoVol;
    if (_isMuted) {
      targetVideoVol = 0.0;
    } else if (project.removeOriginalVoice && isGatedMutedWindow) {
      targetVideoVol = bgVol * 0.15;
    } else if (_previewDubEnabled && hasAnyDub) {
      targetVideoVol = bgVol;
    } else {
      targetVideoVol = 1.0;
    }
    _setVideoVolumeGuarded(targetVideoVol);

    if (!_previewDubEnabled || _isMuted) {
      if (_currentPreviewSegmentId != null) {
        _stopPreviewDubAudio();
      }
      return;
    }

    if (spokenIdx >= 0) {
      final seg = project.segments[spokenIdx];
      if (_currentPreviewSegmentId != seg.id) {
        _currentPreviewSegmentId = seg.id;
        _currentPreviewSegmentEndMs = seg.endMs;
        final path = seg.ttsAudioPath;
        if (path != null && path.isNotEmpty && File(path).existsSync()) {
          double playbackRate = 1.0;
          if (appState.settings.alignSpeechSpeedPreservePitch) {
            final actualMs = seg.ttsDurationMs ??
                EdgeTtsService.measureMp3FileDurationMs(path);
            if (actualMs != null && actualMs > 0) {
              final nextStartMs = (spokenIdx + 1 < project.segments.length)
                  ? project.segments[spokenIdx + 1].startMs
                  : null;
              playbackRate = FfmpegService.computeAlignedAtempoFactor(
                actualTtsMs: actualMs,
                segmentStartMs: seg.startMs,
                segmentDurationMs: seg.durationMs,
                nextSegmentStartMs: nextStartMs,
              );
            }
          }
          final offsetMs = (posMs - seg.startMs).clamp(0, seg.durationMs);
          _playDubClipForPreview(
            path,
            startOffsetMs: offsetMs,
            playbackRate: playbackRate,
          );
        } else {
          _previewDubPlayer.stop().catchError((_) {});
        }
      }
    } else {
      if (_currentPreviewSegmentId != null &&
          (posMs > _currentPreviewSegmentEndMs + 250 ||
              posMs < _currentPreviewSegmentEndMs - 5000)) {
        _stopPreviewDubAudio();
      }
    }
  }

  Future<void> _playDubClipForPreview(
    String filePath, {
    int startOffsetMs = 0,
    double playbackRate = 1.0,
  }) async {
    try {
      await _previewDubPlayer.stop();
      await _previewDubPlayer.setVolume(1.0);
      final clampedRate = playbackRate.clamp(1.0, 1.95);
      final int seekMs = startOffsetMs > 80
          ? (startOffsetMs * clampedRate).round()
          : 0;
      await _previewDubPlayer.play(
        DeviceFileSource(filePath),
        position: Duration(milliseconds: seekMs),
      );
      if ((clampedRate - 1.0).abs() > 0.02) {
        await _previewDubPlayer.setPlaybackRate(clampedRate);
      } else {
        await _previewDubPlayer.setPlaybackRate(1.0);
      }
    } catch (_) {}
  }

  Future<void> _startDubPreviewFromBeginning() async {
    final controller = _videoController;
    if (controller == null || !controller.value.isInitialized) return;
    _stopPreviewDubAudio();
    setState(() {
      _previewDubEnabled = true;
      _isMuted = false;
      _isScrubbing = false;
    });
    await controller.seekTo(Duration.zero);
    await controller.play();
  }

  void _updateActiveSegmentForPosition(
    int positionMs, {
    required bool isScrubbing,
  }) {
    final project = context.read<AppState>().activeProject;
    if (project == null || project.segments.isEmpty) return;

    final nextIdx = EditorScreen.findActiveSegmentIndex(
      project.segments,
      positionMs,
    );
    if (nextIdx != _activeSegmentIndex) {
      _activeSegmentIndex = nextIdx;
    }
    if (nextIdx >= 0 && nextIdx != _lastScrolledIndex) {
      _scrollToSegment(project.segments, nextIdx, isScrubbing: isScrubbing);
    }
  }

  /// Guarded, overshoot-free scroll that locks the active SRT card at alignment 0.35.
  void _scrollToSegment(
    List<SrtSegment> segments,
    int targetIndex, {
    required bool isScrubbing,
  }) {
    if (targetIndex < 0 || targetIndex >= segments.length) return;
    if (_lastScrolledIndex == targetIndex) return;
    _lastScrolledIndex = targetIndex;
    final token = ++_scrollToken;

    final key = _segmentKeys[segments[targetIndex].id];
    final ctx = key?.currentContext;

    if (ctx != null && ctx.mounted) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.35,
        duration: isScrubbing
            ? Duration.zero
            : const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
      return;
    }

    // Target card is currently outside viewport: jump cleanly to estimated offset
    // (accounting for the scrollable Remove Voice + 2 Buttons + Preview header).
    if (_srtScrollController.hasClients) {
      const double scrollableHeaderHeight = 250.0;
      final maxExtent = _srtScrollController.position.maxScrollExtent;
      final viewport = _srtScrollController.position.viewportDimension;
      final rawOffset = scrollableHeaderHeight +
          (targetIndex * _estimatedCardExtent) -
          (viewport * 0.35);
      final clampedOffset = rawOffset.clamp(0.0, maxExtent);
      _srtScrollController.jumpTo(clampedOffset);

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || token != _scrollToken) return;
        final builtCtx = _segmentKeys[segments[targetIndex].id]?.currentContext;
        if (builtCtx != null && builtCtx.mounted) {
          Scrollable.ensureVisible(
            builtCtx,
            alignment: 0.35,
            duration: Duration.zero,
          );
        }
      });
    }
  }

  Future<void> _seekToSegment(List<SrtSegment> segments, int index) async {
    if (index < 0 || index >= segments.length) return;
    final seg = segments[index];
    _stopPreviewDubAudio();
    setState(() {
      _activeSegmentIndex = index;
      _scrubPositionMs = seg.startMs;
    });
    _scrollToSegment(segments, index, isScrubbing: false);
    if (_videoController != null && _videoController!.value.isInitialized) {
      await _videoController!.seekTo(Duration(milliseconds: seg.startMs));
    }
    if (mounted) {
      context.read<AppState>().updateActiveProjectVideoPosition(seg.startMs);
    }
  }

  Future<void> _runTranslateStory() async {
    try {
      await context.read<AppState>().runEditorTranslateStoryPipeline();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  Future<void> _runRefreshTranslateStory() async {
    try {
      await context.read<AppState>().refreshEditorTranslateStory();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  Future<void> _runGenerateVoices() async {
    try {
      await context.read<AppState>().runEditorGenerateVoices();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  Future<void> _runRefreshGenerateVoices() async {
    try {
      await context.read<AppState>().refreshEditorGenerateVoices();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  Future<void> _runRetryFailedEditorStep(VideoProject project) async {
    final failedStep = project.checkpoint.lastFailedStep;
    if (failedStep == PipelineStep.tts) {
      await _runRefreshGenerateVoices();
    } else {
      await _runRefreshTranslateStory();
    }
  }

  void _showErrorLogDialog(String title, String errorDetails) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppPalette.of(context).cardSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: AppColors.danger.withValues(alpha: 0.5)),
        ),
        title: Row(
          children: [
            const Icon(Icons.error_outline_rounded, color: AppColors.danger),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            errorDetails,
            style: TextStyle(
              fontSize: 12,
              height: 1.45,
              color: AppPalette.of(context).isDark
                  ? const Color(0xFFFCA5A5)
                  : AppColors.danger,
            ),
          ),
        ),
        actions: [
          FilledButton(
            style:
                FilledButton.styleFrom(backgroundColor: AppColors.primaryStart),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('យល់ព្រម'),
          ),
        ],
      ),
    );
  }

  void _openVideoStudioSheet(BuildContext context, AppState appState) {
    const colorOptions = <int>[
      0xFFFFFFFF, // White
      0xFFFDE047, // Warm Yellow
      0xFF67E8F9, // Cyan
      0xFF86EFAC, // Mint Green
      0xFFF9A8D4, // Pink
      0xFF0F172A, // Dark
    ];

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppPalette.of(context).cardSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final state = ctx.watch<AppState>();
            final overlay = state.settings.videoOverlay;
            final palette = AppPalette.of(ctx);

            void update(VideoOverlaySettings next) {
              state.updateVideoOverlay(next);
              setSheetState(() {});
            }

            Widget sliderRow({
              required String label,
              required String valueText,
              required double value,
              required double min,
              required double max,
              required ValueChanged<double> onChanged,
            }) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 12,
                          color: palette.textSecondary,
                        ),
                      ),
                      Text(
                        valueText,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  SliderTheme(
                    data: SliderTheme.of(ctx).copyWith(
                      trackHeight: 3,
                      thumbShape:
                          const RoundSliderThumbShape(enabledThumbRadius: 7),
                    ),
                    child: Slider(
                      value: value.clamp(min, max),
                      min: min,
                      max: max,
                      onChanged: onChanged,
                    ),
                  ),
                ],
              );
            }

            return SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  10,
                  16,
                  16 + MediaQuery.of(ctx).viewInsets.bottom,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: palette.border,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          const Icon(
                            Icons.tune_rounded,
                            color: AppColors.primaryStart,
                            size: 19,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'កែពណ៌វីដេអូ, Subtitles & របាព្រិលៗ',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: palette.textPrimary,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              state.resetVideoOverlay();
                              setSheetState(() {});
                            },
                            child: const Text(
                              'Reset',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 14),

                      // 1. Subtitles Toggle & Style
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'បង្ហាញអក្សររត់ (Subtitles)',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: palette.textPrimary,
                                  ),
                                ),
                                Text(
                                  'បិទ ឬបើកអក្សររត់ខ្មែរនៅលើវីដេអូ',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: palette.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Switch(
                            value: overlay.showSubtitles,
                            onChanged: (v) =>
                                update(overlay.copyWith(showSubtitles: v)),
                          ),
                        ],
                      ),
                      if (overlay.showSubtitles) ...[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          children: colorOptions.map((hex) {
                            final selected = overlay.subtitleColorHex == hex;
                            return InkWell(
                              onTap: () => update(
                                overlay.copyWith(subtitleColorHex: hex),
                              ),
                              borderRadius: BorderRadius.circular(999),
                              child: Container(
                                width: 26,
                                height: 26,
                                decoration: BoxDecoration(
                                  color: Color(hex),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: selected
                                        ? AppColors.primaryStart
                                        : palette.border,
                                    width: selected ? 2.5 : 1,
                                  ),
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                        const SizedBox(height: 8),
                        sliderRow(
                          label: 'ទំហំអក្សរ Subtitle',
                          valueText: '${overlay.subtitleFontSize.round()} px',
                          value: overlay.subtitleFontSize,
                          min: 9,
                          max: 22,
                          onChanged: (v) =>
                              update(overlay.copyWith(subtitleFontSize: v)),
                        ),
                        sliderRow(
                          label: 'ផ្ទៃខ្មៅក្រោមអក្សរ',
                          valueText:
                              '${(overlay.subtitleBgOpacity * 100).round()}%',
                          value: overlay.subtitleBgOpacity,
                          min: 0.0,
                          max: 1.0,
                          onChanged: (v) =>
                              update(overlay.copyWith(subtitleBgOpacity: v)),
                        ),
                      ],
                      const Divider(height: 16),

                      // 2. Blur Bar for covering original video subtitles
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'របាព្រិលៗបាំងអក្សរដើម (Blur Bar)',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: palette.textPrimary,
                                  ),
                                ),
                                Text(
                                  'ដាក់របាព្រិលបាំងអក្សរចិន/ដើមនៅលើវីដេអូ',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: palette.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Switch(
                            value: overlay.blurBarEnabled,
                            onChanged: (v) => update(
                              overlay.copyWith(
                                blurBarEnabled: v,
                                showSubtitles: v ? false : overlay.showSubtitles,
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (overlay.blurBarEnabled) ...[
                        sliderRow(
                          label: 'ទីតាំង (លើ ↔ ក្រោម)',
                          valueText: '${(overlay.blurBarY * 100).round()}%',
                          value: overlay.blurBarY,
                          min: 0.0,
                          max: 0.90,
                          onChanged: (v) =>
                              update(overlay.copyWith(blurBarY: v)),
                        ),
                        sliderRow(
                          label: 'កម្ពស់របាព្រិល',
                          valueText:
                              '${(overlay.blurBarHeight * 100).round()}%',
                          value: overlay.blurBarHeight,
                          min: 0.05,
                          max: 0.28,
                          onChanged: (v) =>
                              update(overlay.copyWith(blurBarHeight: v)),
                        ),
                        sliderRow(
                          label: 'កម្រិតព្រិល (Blur)',
                          valueText: overlay.blurBarStrength.round().toString(),
                          value: overlay.blurBarStrength,
                          min: 4.0,
                          max: 22.0,
                          onChanged: (v) =>
                              update(overlay.copyWith(blurBarStrength: v)),
                        ),
                      ],
                      const Divider(height: 16),

                      // 3. Video Color Grading
                      Text(
                        'សារ៉េពណ៌វីដេអូ (Video Color)',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      sliderRow(
                        label: 'ពន្លឺ (Brightness)',
                        valueText:
                            '${(overlay.videoBrightness * 100).round()}%',
                        value: overlay.videoBrightness,
                        min: -0.35,
                        max: 0.35,
                        onChanged: (v) =>
                            update(overlay.copyWith(videoBrightness: v)),
                      ),
                      sliderRow(
                        label: 'កម្រិតពណ៌ច្បាស់ (Contrast)',
                        valueText: '${(overlay.videoContrast * 100).round()}%',
                        value: overlay.videoContrast,
                        min: 0.6,
                        max: 1.6,
                        onChanged: (v) =>
                            update(overlay.copyWith(videoContrast: v)),
                      ),
                      sliderRow(
                        label: 'កម្រិតពណ៌ស្រស់ (Saturation)',
                        valueText:
                            '${(overlay.videoSaturation * 100).round()}%',
                        value: overlay.videoSaturation,
                        min: 0.0,
                        max: 2.0,
                        onChanged: (v) =>
                            update(overlay.copyWith(videoSaturation: v)),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primaryStart,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('រួចរាល់ (Apply)'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _openExportModal(VideoProject project) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppPalette.of(context).cardSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 42,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppPalette.of(context).border,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                'នាំចេញវីដេអូ (Export Video)',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppPalette.of(context).textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'ទំហំដើម៖ ${project.width}×${project.height} • រក្សាទុកផ្ទាល់ក្នុង Gallery (Movies/KhmerDubAI/)',
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppPalette.of(context).textSecondary,
                ),
              ),
              const SizedBox(height: 14),
              for (final fmt in const [
                ExportFormat.original,
                ExportFormat.hd1080,
                ExportFormat.hd720,
                ExportFormat.srtOnly,
              ]) ...[
                _ExportOptionTile(
                  format: fmt,
                  onTap: () async {
                    Navigator.pop(sheetCtx);
                    try {
                      final savedPath =
                          await context.read<AppState>().exportActiveProject(fmt);
                      if (!mounted) return;
                      if (savedPath == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text('បានបោះបង់ការ Export វីដេអូ'),
                            backgroundColor: AppPalette.of(context).cardSurface,
                            duration: Duration(seconds: 3),
                          ),
                        );
                        return;
                      }
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('បានរក្សាទុកជោគជ័យ៖ $savedPath'),
                          backgroundColor: AppColors.success,
                          duration: const Duration(seconds: 5),
                        ),
                      );
                    } catch (e) {
                      if (!mounted) return;
                      final msg = e.toString().replaceFirst('Exception: ', '');
                      _showErrorLogDialog('Export វីដេអូបរាជ័យ (FFmpeg)', msg);
                    }
                  },
                ),
                const SizedBox(height: 8),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final project = state.activeProject;
    _syncVideoController(project);

    if (project == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: AppPalette.of(context).cardSurface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: AppPalette.of(context).border),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.movie_filter_outlined,
                  size: 50,
                  color: AppPalette.of(context).textMuted,
                ),
                const SizedBox(height: 12),
                Text(
                  'មិនទាន់បានជ្រើសរើសវីដេអូទេ',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: AppPalette.of(context).textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'សូមនាំចូលវីដេអូពីផ្ទាំង «ទំព័រដើម» ដើម្បីចាប់ផ្តើមបកប្រែ និងកែសម្រួល SRT។',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
                const SizedBox(height: 16),
                GradientButton(
                  height: 46,
                  onPressed: () => state.setTab(0),
                  child: const Text(
                    'ទៅទំព័រដើម',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final isBusy = state.isTranslatingPipeline ||
        state.isGeneratingVoices ||
        state.isExportingVideo;

    return Column(
      children: [
        // Top Action Bar: «← ត្រឡប់» & «Export Video»
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: AppPalette.of(context).cardSurface,
            border: Border(bottom: BorderSide(color: AppPalette.of(context).border)),
          ),
          child: Row(
            children: [
              TextButton.icon(
                onPressed: () => state.setTab(0),
                style: TextButton.styleFrom(
                  foregroundColor: AppPalette.of(context).textPrimary,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                ),
                icon: const Icon(Icons.arrow_back_rounded, size: 19),
                label: const Text(
                  'ត្រឡប់',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              Expanded(
                child: Text(
                  project.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // Gear Studio Button (Video Color, Subtitles Toggle/Style, Blur Bar)
              Tooltip(
                message: 'កែពណ៌វីដេអូ, Subtitles & របាព្រិលៗ',
                child: InkWell(
                  onTap: () => _openVideoStudioSheet(context, state),
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: AppPalette.of(context).cardSurfaceElevated,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: (state.settings.videoOverlay.blurBarEnabled ||
                                state.settings.videoOverlay.hasColorAdjustments ||
                                !state.settings.videoOverlay.showSubtitles)
                            ? AppColors.primaryStart
                            : AppPalette.of(context).border,
                      ),
                    ),
                    child: Icon(
                      Icons.settings_outlined,
                      size: 18,
                      color: (state.settings.videoOverlay.blurBarEnabled ||
                              state.settings.videoOverlay.hasColorAdjustments ||
                              !state.settings.videoOverlay.showSubtitles)
                          ? AppColors.primaryStart
                          : AppPalette.of(context).textPrimary,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              GradientButton(
                height: 36,
                borderRadius: 10,
                onPressed: isBusy ? null : () => _openExportModal(project),
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 11),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.ios_share_rounded,
                          color: Colors.white, size: 16),
                      SizedBox(width: 5),
                      Text(
                        'Export Video',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),

        // Pinned ONLY Video Player (video + play/pause + seek bar + mute)
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
          child: _VideoPlayerCard(
            controller: _videoController,
            project: project,
            isMuted: _isMuted,
            isScrubbing: _isScrubbing,
            scrubPositionMs: _scrubPositionMs,
            livePreviewBadge: (_videoController?.value.isPlaying == true &&
                    _previewDubEnabled &&
                    !_isMuted &&
                    project.segments.any(
                      (s) => s.ttsAudioPath != null && s.ttsAudioPath!.isNotEmpty,
                    ))
                ? (_isInSpokenDialogue
                    ? (project.removeOriginalVoice
                        ? 'Preview ខ្មែរ • បិទសំឡេងដើម 100%'
                        : 'Preview ខ្មែរ • សំឡេងដើម 28%')
                    : 'ភ្លេង/បរិយាកាស/ច្រៀងដើម 100%')
                : null,
            livePreviewInSpeech: _isInSpokenDialogue,
            onToggleMute: () {
              setState(() => _isMuted = !_isMuted);
              if (_isMuted) {
                _stopPreviewDubAudio();
                _setVideoVolumeGuarded(0.0);
              } else {
                _setVideoVolumeGuarded(1.0);
              }
            },
            onScrubStart: (ms) {
              _stopPreviewDubAudio();
              setState(() {
                _isScrubbing = true;
                _scrubPositionMs = ms;
              });
            },
            onScrubChanged: (ms) {
              _stopPreviewDubAudio();
              setState(() {
                _isScrubbing = true;
                _scrubPositionMs = ms;
              });
              _updateActiveSegmentForPosition(ms, isScrubbing: true);
              _videoController?.seekTo(Duration(milliseconds: ms));
            },
            onScrubEnd: (ms) {
              setState(() {
                _isScrubbing = false;
                _scrubPositionMs = ms;
              });
              _videoController?.seekTo(Duration(milliseconds: ms));
              _updateActiveSegmentForPosition(ms, isScrubbing: false);
              state.updateActiveProjectVideoPosition(ms);
            },
          ),
        ),

        // Scrollable body: Remove Original Voice toggle + 2 Grid Buttons + Dub Preview + Status + SRT Cards
        Expanded(
          child: ListView.builder(
            controller: _srtScrollController,
            physics: const ClampingScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 28),
            itemCount: 1 + (project.segments.isEmpty ? 1 : project.segments.length),
            itemBuilder: (context, listIdx) {
              if (listIdx == 0) {
                final dubbedCount = project.segments
                    .where(
                      (s) =>
                          s.ttsAudioPath != null && s.ttsAudioPath!.isNotEmpty,
                    )
                    .length;
                final isPreviewReady = dubbedCount > 0;

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Scrollable Remove Original Voice toggle (100% dialogue-only mute, 100% music/ambient/singing preserved!)
                    Container(
                      padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
                      decoration: BoxDecoration(
                        color: AppPalette.of(context).cardSurface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: AppPalette.of(context).border),
                      ),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              const Icon(
                                Icons.voice_over_off_rounded,
                                size: 18,
                                color: Color(0xFFA78BFA),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'របៀបសំឡេងដើម (AI Vocal Remover)',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: AppPalette.of(context).textPrimary,
                                      ),
                                    ),
                                    Text(
                                      project.originalAudioMode.subtitle,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: AppPalette.of(context).textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (project.checkpoint.hasValidNoVocalsWav &&
                                  project.originalAudioMode ==
                                      OriginalAudioMode.removeVocalsOnly)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppColors.success
                                        .withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: AppColors.success
                                          .withValues(alpha: 0.5),
                                    ),
                                  ),
                                  child: const Text(
                                    'no_vocals ✓',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.success,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Column(
                            children: [
                              for (int rowStart = 0;
                                  rowStart < OriginalAudioMode.values.length;
                                  rowStart += 2) ...[
                                Row(
                                  children: [
                                    for (int col = 0; col < 2; col++) ...[
                                      if (rowStart + col <
                                          OriginalAudioMode.values.length)
                                        Expanded(
                                          child: Builder(
                                            builder: (context) {
                                              final mode = OriginalAudioMode
                                                  .values[rowStart + col];
                                              final selected =
                                                  project.originalAudioMode ==
                                                      mode;
                                              return InkWell(
                                                borderRadius:
                                                    BorderRadius.circular(9),
                                                onTap: isBusy
                                                    ? null
                                                    : () => state
                                                        .setActiveProjectOriginalAudioMode(
                                                          mode,
                                                        ),
                                                child: AnimatedContainer(
                                                  duration: const Duration(
                                                    milliseconds: 140,
                                                  ),
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                    horizontal: 8,
                                                    vertical: 7,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: selected
                                                        ? AppColors.primaryStart
                                                            .withValues(
                                                            alpha: 0.22,
                                                          )
                                                        : AppPalette.of(context)
                                                            .background,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                      9,
                                                    ),
                                                    border: Border.all(
                                                      color: selected
                                                          ? AppColors
                                                              .primaryStart
                                                          : AppPalette.of(
                                                              context,
                                                            ).border,
                                                      width:
                                                          selected ? 1.5 : 1.0,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    mode.shortLabel,
                                                    textAlign: TextAlign.center,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      fontWeight: selected
                                                          ? FontWeight.w700
                                                          : FontWeight.w500,
                                                      color: selected
                                                          ? (AppPalette.of(
                                                              context,
                                                            ).isDark
                                                              ? const Color(
                                                                  0xFFE9D5FF,
                                                                )
                                                              : AppColors
                                                                  .primaryStart)
                                                          : AppPalette.of(
                                                              context,
                                                            ).textSecondary,
                                                    ),
                                                  ),
                                                ),
                                              );
                                            },
                                          ),
                                        )
                                      else
                                        const Expanded(child: SizedBox()),
                                      if (col == 0) const SizedBox(width: 6),
                                    ],
                                  ],
                                ),
                                if (rowStart + 2 <
                                    OriginalAudioMode.values.length)
                                  const SizedBox(height: 6),
                              ],
                            ],
                          ),
                          Divider(height: 12, color: AppPalette.of(context).border),
                          Row(
                            children: [
                              const Icon(
                                Icons.graphic_eq_rounded,
                                size: 16,
                                color: Color(0xFF34D399),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'សំឡេង Background',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppPalette.of(context).textSecondary,
                                ),
                              ),
                              Expanded(
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    trackHeight: 3,
                                    thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 7,
                                    ),
                                    overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 14,
                                    ),
                                  ),
                                  child: Slider(
                                    value: state.settings.backgroundAudioVolume
                                        .clamp(0.0, 1.0),
                                    min: 0.0,
                                    max: 1.0,
                                    divisions: 20,
                                    activeColor: const Color(0xFF10B981),
                                    onChanged: (v) =>
                                        state.setBackgroundAudioVolume(v),
                                    onChangeEnd: (v) =>
                                        state.setBackgroundAudioVolume(
                                      v,
                                      rebuildPreview: true,
                                    ),
                                  ),
                                ),
                              ),
                              Container(
                                width: 44,
                                alignment: Alignment.center,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: AppPalette.of(context).background,
                                  borderRadius: BorderRadius.circular(7),
                                  border: Border.all(color: AppPalette.of(context).border),
                                ),
                                child: Text(
                                  '${(state.settings.backgroundAudioVolume * 100).round()}%',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFF34D399),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(height: 10),

                    // Scrollable 2 Equal-Width Large Buttons (Grid 2 Columns) — each with a built-in Refresh button!
                    Row(
                      children: [
                        Expanded(
                          child: _EditorPrimaryActionButton(
                            title: '១. បកប្រែរឿង',
                            subtitle: 'Transcribe → Gender → Gemini',
                            icon: Icons.translate_rounded,
                            isLoading: state.isTranslatingPipeline,
                            gradient: AppColors.primaryGradient,
                            onPressed: isBusy ? null : _runTranslateStory,
                            onRefresh: isBusy ? null : _runRefreshTranslateStory,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: _EditorPrimaryActionButton(
                            title: '២. បង្កើតសំឡេង',
                            subtitle: 'Edge TTS (Piseth / Sreymom)',
                            icon: Icons.record_voice_over_rounded,
                            isLoading: state.isGeneratingVoices,
                            gradient: const LinearGradient(
                              colors: [Color(0xFF059669), Color(0xFF10B981)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            onPressed: isBusy || project.segments.isEmpty
                                ? null
                                : _runGenerateVoices,
                            onRefresh: isBusy || project.segments.isEmpty
                                ? null
                                : _runRefreshGenerateVoices,
                          ),
                        ),
                      ],
                    ),

                    // Real-Time Dubbed Preview Banner (Preview before Export!)
                    if (isPreviewReady) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
                        decoration: BoxDecoration(
                          color: _previewDubEnabled
                              ? AppColors.success.withValues(alpha: 0.12)
                              : AppPalette.of(context).cardSurface,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: _previewDubEnabled
                                ? AppColors.success.withValues(alpha: 0.55)
                                : AppPalette.of(context).border,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.headphones_rounded,
                              size: 19,
                              color: _previewDubEnabled
                                  ? AppColors.success
                                  : AppPalette.of(context).textMuted,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _isPlayingBakedPreview && _previewDubEnabled
                                        ? 'Preview វីដេអូបញ្ចូលសំឡេងខ្មែរ ($dubbedCount/${project.segments.length})'
                                        : 'Preview សំឡេងខ្មែរមុន Export ($dubbedCount/${project.segments.length})',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                      color: AppPalette.of(context).textPrimary,
                                    ),
                                  ),
                                  Text(
                                    _previewDubEnabled
                                        ? (_isPlayingBakedPreview
                                            ? 'បានបញ្ចូលសំឡេងខ្មែរទៅក្នុងវីដេអូរួចរាល់ 100% • ត្រូវមាត់តួអង្គមុន Export'
                                            : (project.removeOriginalVoice
                                                ? 'ចាក់សំឡេង Edge TTS + បិទសំឡេងនិយាយដើម 100% ពេលចាក់វីដេអូ'
                                                : 'ចាក់សំឡេង Edge TTS លាយជាមួយសំឡេងដើម 28%'))
                                        : 'កំពុងស្តាប់សំឡេងវីដេអូដើម (បើកវិញដើម្បី Preview)',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: AppPalette.of(context).textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            TextButton.icon(
                              onPressed: isBusy
                                  ? null
                                  : _startDubPreviewFromBeginning,
                              style: TextButton.styleFrom(
                                backgroundColor:
                                    AppColors.success.withValues(alpha: 0.2),
                                foregroundColor: const Color(0xFF6EE7B7),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                              icon: const Icon(
                                Icons.play_arrow_rounded,
                                size: 17,
                              ),
                              label: const Text(
                                'Preview',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Switch(
                              value: _previewDubEnabled,
                              onChanged: (val) {
                                setState(() => _previewDubEnabled = val);
                                if (!val) {
                                  _stopPreviewDubAudio();
                                  _setVideoVolumeGuarded(_isMuted ? 0.0 : 1.0);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                    ],

                    // Compact inline status / error indicator with Cancel All & 1-Tap Refresh
                    if (state.editorStatusText.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AppPalette.of(context).cardSurface,
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(
                            color: state.editorErrorMessage != null
                                ? AppColors.danger.withValues(alpha: 0.6)
                                : (isBusy
                                    ? AppColors.primaryStart
                                        .withValues(alpha: 0.5)
                                    : AppPalette.of(context).border),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                if (isBusy)
                                  const Padding(
                                    padding: EdgeInsets.only(right: 8),
                                    child: SizedBox(
                                      width: 13,
                                      height: 13,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Color(0xFFA78BFA),
                                      ),
                                    ),
                                  )
                                else if (state.editorErrorMessage != null)
                                  const Padding(
                                    padding: EdgeInsets.only(right: 8),
                                    child: Icon(
                                      Icons.error_outline_rounded,
                                      size: 15,
                                      color: AppColors.danger,
                                    ),
                                  )
                                else
                                  const Padding(
                                    padding: EdgeInsets.only(right: 8),
                                    child: Icon(
                                      Icons.check_circle_rounded,
                                      size: 15,
                                      color: AppColors.success,
                                    ),
                                  ),
                                Expanded(
                                  child: Text(
                                    state.editorStatusText,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: state.editorErrorMessage != null
                                          ? (AppPalette.of(context).isDark
                                              ? const Color(0xFFFCA5A5)
                                              : AppColors.danger)
                                          : AppPalette.of(context).textPrimary,
                                    ),
                                  ),
                                ),
                                if (isBusy) ...[
                                  Text(
                                    '${(state.editorProgress * 100).round()}%',
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFFA78BFA),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  TextButton(
                                    onPressed: state.cancelEditorOperation,
                                    style: TextButton.styleFrom(
                                      backgroundColor:
                                          AppColors.danger.withValues(alpha: 0.16),
                                      foregroundColor:
                                          AppPalette.of(context).isDark
                                              ? const Color(0xFFFCA5A5)
                                              : AppColors.danger,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      minimumSize: Size.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                    ),
                                    child: const Text(
                                      'បោះបង់ទាំងអស់',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ] else if (state.editorErrorMessage != null)
                                  IconButton(
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(),
                                    onPressed: state.clearEditorError,
                                    icon: Icon(
                                      Icons.close_rounded,
                                      size: 16,
                                      color: AppPalette.of(context).textMuted,
                                    ),
                                  ),
                              ],
                            ),
                            if (state.editorErrorMessage != null) ...[
                              const SizedBox(height: 4),
                              SelectableText(
                                state.editorErrorMessage!,
                                style: TextStyle(
                                  fontSize: 11,
                                  height: 1.35,
                                  color: AppPalette.of(context).isDark
                                      ? const Color(0xFFFCA5A5)
                                      : AppColors.danger,
                                ),
                              ),
                              const SizedBox(height: 8),
                              SizedBox(
                                width: double.infinity,
                                height: 36,
                                child: FilledButton.icon(
                                  onPressed: isBusy
                                      ? null
                                      : () => _runRetryFailedEditorStep(project),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: AppColors.danger,
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(9),
                                    ),
                                  ),
                                  icon: const Icon(
                                    Icons.refresh_rounded,
                                    size: 17,
                                  ),
                                  label: const Text(
                                    'Refresh • បន្តពីចំណុចមានបញ្ហា',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                            if (isBusy) ...[
                              const SizedBox(height: 5),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(99),
                                child: LinearProgressIndicator(
                                  value: state.editorProgress.clamp(0.03, 1.0),
                                  minHeight: 4,
                                  backgroundColor: AppPalette.of(context).border,
                                  valueColor:
                                      const AlwaysStoppedAnimation<Color>(
                                    AppColors.primaryStart,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],

                    const SizedBox(height: 12),

                    // SRT List Header + Global Timing Nudge (-0.1s / +0.1s)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'អក្សររត់ SRT (${project.segments.length} ឃ្លា)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: AppPalette.of(context).textPrimary,
                            ),
                          ),
                        ),
                        if (project.segments.isNotEmpty) ...[
                          InkWell(
                            onTap: () {
                              state.shiftAllSegmentsTiming(-100);
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'រំកិលអក្សរ & សំឡេងមកមុខ -0.1s',
                                  ),
                                  duration: Duration(milliseconds: 1100),
                                ),
                              );
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2.5,
                              ),
                              decoration: BoxDecoration(
                                color: AppPalette.of(context).cardSurface,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: AppPalette.of(context).border,
                                ),
                              ),
                              child: Text(
                                '-0.1s',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: AppPalette.of(context).textSecondary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          InkWell(
                            onTap: () {
                              state.shiftAllSegmentsTiming(100);
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'រំកិលអក្សរ & សំឡេងទៅក្រោយ +0.1s',
                                  ),
                                  duration: Duration(milliseconds: 1100),
                                ),
                              );
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2.5,
                              ),
                              decoration: BoxDecoration(
                                color: AppPalette.of(context).cardSurface,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: AppPalette.of(context).border,
                                ),
                              ),
                              child: Text(
                                '+0.1s',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: AppPalette.of(context).textSecondary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 5),
                        ],
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: AppPalette.of(context).cardSurface,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                              color: AppPalette.of(context).border,
                            ),
                          ),
                          child: Text(
                            _activeSegmentIndex >= 0
                                ? '#${_activeSegmentIndex + 1}'
                                : '1–3s',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: _activeSegmentIndex >= 0
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: _activeSegmentIndex >= 0
                                  ? AppColors.primaryStart
                                  : AppPalette.of(context).textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                );
              }

              if (project.segments.isEmpty) {
                return Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    vertical: 28,
                    horizontal: 18,
                  ),
                  decoration: BoxDecoration(
                    color: AppPalette.of(context).cardSurface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppPalette.of(context).border),
                  ),
                  child: Column(
                    children: [
                      Icon(
                        Icons.subtitles_outlined,
                        size: 38,
                        color: AppPalette.of(context).textMuted,
                      ),
                      SizedBox(height: 8),
                      Text(
                        'មិនទាន់មានបន្ទាត់ SRT នៅឡើយទេ',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: AppPalette.of(context).textPrimary,
                        ),
                      ),
                      SizedBox(height: 4),
                      Text(
                        'ចុច «១. បកប្រែរឿង» ខាងលើ ដើម្បីស្រង់តែសំឡេងតួអង្គនិយាយ វិភាគភេទ [ប្រុស]/[ស្រី] និងបកប្រែជាភាសាខ្មែរ។',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: AppPalette.of(context).textSecondary,
                        ),
                      ),
                    ],
                  ),
                );
              }

              final idx = listIdx - 1;
              final seg = project.segments[idx];
              final isActive = idx == _activeSegmentIndex;
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Container(
                  key: _keyForSegment(seg.id),
                  child: _SrtSegmentCard(
                    key: ValueKey(seg.id),
                    segment: seg,
                    isActiveSynced: isActive,
                    isPlayingAudio: state.playingSegmentId == seg.id,
                    onCardTap: () => _seekToSegment(project.segments, idx),
                    onTextChanged: (val) =>
                        state.updateSegmentKhmerText(seg.id, val),
                    onToggleGender: () => state.toggleSegmentGender(seg.id),
                    onSpeedChanged: (val) =>
                        state.updateSegmentSpeed(seg.id, val),
                    onSplitTap: (seg.endMs - seg.startMs) >= 900
                        ? () => state.splitSegmentInHalf(seg.id)
                        : null,
                    onDeleteTap: () {
                      final removed = state.deleteSegmentWithUndo(seg.id);
                      if (removed == null || !context.mounted) return;
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(
                          SnackBar(
                            content: Text('បានលុបឃ្លា #${removed.segment.index}'),
                            action: SnackBarAction(
                              label: 'មិនលុបវិញ',
                              textColor: AppColors.primaryStart,
                              onPressed: () {
                                state.restoreDeletedSegment(
                                  removed.segment,
                                  removed.index,
                                );
                              },
                            ),
                          ),
                        );
                    },
                    onRetryTap: seg.errorMessage != null
                        ? () async {
                            try {
                              await state.retrySingleSegmentTts(seg.id);
                            } catch (e) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    'Refresh ឃ្លា #${seg.index} បរាជ័យ៖ $e',
                                  ),
                                  backgroundColor: AppColors.danger,
                                ),
                              );
                            }
                          }
                        : null,
                    onPlayTap: () async {
                      try {
                        _stopPreviewDubAudio();
                        if (_videoController?.value.isPlaying == true) {
                          await _videoController?.pause();
                        }
                        await state.playOrStopSegment(seg.id);
                      } catch (e) {
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              'មិនអាចចាក់សំឡេងឃ្លា #${seg.index} បានទេ៖ $e',
                            ),
                            backgroundColor: AppColors.danger,
                          ),
                        );
                      }
                    },
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _VideoPlayerCard extends StatelessWidget {
  final VideoPlayerController? controller;
  final VideoProject project;
  final bool isMuted;
  final bool isScrubbing;
  final int scrubPositionMs;
  final String? livePreviewBadge;
  final bool livePreviewInSpeech;
  final VoidCallback onToggleMute;
  final ValueChanged<int> onScrubStart;
  final ValueChanged<int> onScrubChanged;
  final ValueChanged<int> onScrubEnd;

  const _VideoPlayerCard({
    required this.controller,
    required this.project,
    required this.isMuted,
    required this.isScrubbing,
    required this.scrubPositionMs,
    this.livePreviewBadge,
    this.livePreviewInSpeech = false,
    required this.onToggleMute,
    required this.onScrubStart,
    required this.onScrubChanged,
    required this.onScrubEnd,
  });

  String _formatPos(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final initialized = controller != null && controller!.value.isInitialized;
    final duration = initialized
        ? controller!.value.duration
        : Duration(milliseconds: project.durationMs);
    final maxMs =
        duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;

    final liveMs = initialized ? controller!.value.position.inMilliseconds : 0;
    final displayMs = isScrubbing ? scrubPositionMs : liveMs;
    final clampedMs = displayMs.toDouble().clamp(0.0, maxMs);

    return Container(
      decoration: BoxDecoration(
        color: AppPalette.of(context).cardSurface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppPalette.of(context).border),
      ),
      child: Column(
        children: [
          ClipRRect(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(15)),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 176),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Container(
                  color: Colors.black,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      if (initialized)
                        Builder(
                          builder: (context) {
                            final overlay = context
                                .watch<AppState>()
                                .settings
                                .videoOverlay;
                            final playerWidget = Center(
                              child: AspectRatio(
                                aspectRatio: controller!.value.aspectRatio,
                                child: VideoPlayer(controller!),
                              ),
                            );
                            if (overlay.hasColorAdjustments) {
                              return ColorFiltered(
                                colorFilter: ColorFilter.matrix(
                                  overlay.buildColorMatrix(),
                                ),
                                child: playerWidget,
                              );
                            }
                            return playerWidget;
                          },
                        )
                      else
                        Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.videocam_rounded,
                              color: AppPalette.of(context).textMuted,
                              size: 36,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              project.codecBadge,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: AppPalette.of(context).textSecondary,
                              ),
                            ),
                          ],
                        ),
                      // Frosted Blur Bar to cover original hardcoded subtitles
                      Builder(
                        builder: (context) {
                          final overlay = context
                              .watch<AppState>()
                              .settings
                              .videoOverlay;
                          if (!overlay.blurBarEnabled) {
                            return const SizedBox.shrink();
                          }
                          return Positioned.fill(
                            child: IgnorePointer(
                              child: LayoutBuilder(
                                builder: (context, constraints) {
                                  final top =
                                      constraints.maxHeight * overlay.blurBarY;
                                  final barH = (constraints.maxHeight *
                                          overlay.blurBarHeight)
                                      .clamp(
                                    10.0,
                                    constraints.maxHeight - top,
                                  );
                                  return Stack(
                                    children: [
                                      Positioned(
                                        left: 0,
                                        right: 0,
                                        top: top,
                                        height: barH,
                                        child: ClipRect(
                                          child: BackdropFilter(
                                            filter: ImageFilter.blur(
                                              sigmaX: overlay.blurBarStrength,
                                              sigmaY: overlay.blurBarStrength,
                                            ),
                                            child: Container(
                                              color: Colors.black
                                                  .withValues(alpha: 0.18),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ),
                          );
                        },
                      ),
                      if (livePreviewBadge != null)
                        Positioned(
                          top: 8,
                          left: 8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3.5,
                            ),
                            decoration: BoxDecoration(
                              color: (livePreviewInSpeech
                                      ? AppColors.primaryStart
                                      : AppColors.success)
                                  .withValues(alpha: 0.85),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  livePreviewInSpeech
                                      ? Icons.record_voice_over_rounded
                                      : Icons.music_note_rounded,
                                  color: Colors.white,
                                  size: 12.5,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  livePreviewBadge!,
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      // Strictly lip-synced live Khmer subtitle overlay:
                      // NEVER appears before seg.startMs and hides immediately after seg.endMs.
                      Builder(
                        builder: (context) {
                          final overlay = context
                              .watch<AppState>()
                              .settings
                              .videoOverlay;
                          if (!overlay.showSubtitles) {
                            return const SizedBox.shrink();
                          }
                          final spokenIdx = EditorScreen.findSpokenSegmentIndex(
                            project.segments,
                            displayMs,
                          );
                          if (spokenIdx < 0) return const SizedBox.shrink();
                          final activeSeg = project.segments[spokenIdx];
                          final caption = activeSeg.khmerText.trim().isNotEmpty
                              ? activeSeg.khmerText.trim()
                              : activeSeg.originalText.trim();
                          if (caption.isEmpty) return const SizedBox.shrink();
                          return Positioned(
                            left: 10,
                            right: 10,
                            bottom: 8,
                            child: IgnorePointer(
                              child: Center(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(
                                      alpha: overlay.subtitleBgOpacity,
                                    ),
                                    borderRadius: BorderRadius.circular(8),
                                    border: overlay.subtitleBgOpacity > 0.05
                                        ? Border.all(
                                            color: AppColors.primaryStart
                                                .withValues(alpha: 0.55),
                                            width: 0.8,
                                          )
                                        : null,
                                  ),
                                  child: Text(
                                    caption,
                                    textAlign: TextAlign.center,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: overlay.subtitleFontSize,
                                      fontWeight: FontWeight.w700,
                                      color: Color(overlay.subtitleColorHex),
                                      height: 1.3,
                                      shadows: overlay.subtitleBgOpacity < 0.2
                                          ? const [
                                              Shadow(
                                                color: Colors.black,
                                                blurRadius: 6,
                                              ),
                                            ]
                                          : null,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                      if (initialized)
                        GestureDetector(
                          onTap: () {
                            if (controller!.value.isPlaying) {
                              controller!.pause();
                            } else {
                              controller!.play();
                            }
                          },
                          child: AnimatedOpacity(
                            opacity: controller!.value.isPlaying ? 0.0 : 0.9,
                            duration: const Duration(milliseconds: 160),
                            child: Container(
                              width: 48,
                              height: 48,
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.6),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 30,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),

          // Player Controls: Play/Pause + Live Scrubbing Seek bar + Mute
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
            child: Row(
              children: [
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: initialized
                      ? () {
                          if (controller!.value.isPlaying) {
                            controller!.pause();
                          } else {
                            controller!.play();
                          }
                        }
                      : null,
                  icon: Icon(
                    initialized && controller!.value.isPlaying
                        ? Icons.pause_circle_filled_rounded
                        : Icons.play_circle_filled_rounded,
                    color: const Color(0xFFA78BFA),
                    size: 28,
                  ),
                ),
                Text(
                  _formatPos(Duration(milliseconds: clampedMs.round())),
                  style: TextStyle(
                    fontSize: 11,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: clampedMs,
                    min: 0.0,
                    max: maxMs,
                    onChangeStart: initialized
                        ? (v) => onScrubStart(v.round())
                        : null,
                    onChanged: initialized
                        ? (v) => onScrubChanged(v.round())
                        : null,
                    onChangeEnd: initialized
                        ? (v) => onScrubEnd(v.round())
                        : null,
                  ),
                ),
                Text(
                  _formatPos(duration),
                  style: TextStyle(
                    fontSize: 11,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: isMuted ? 'បើកសំឡេង' : 'បិទសំឡេង',
                  onPressed: onToggleMute,
                  icon: Icon(
                    isMuted
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    color: isMuted ? AppColors.danger : AppPalette.of(context).textPrimary,
                    size: 20,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EditorPrimaryActionButton extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;
  final bool isLoading;
  final Gradient gradient;
  final VoidCallback? onPressed;
  final VoidCallback? onRefresh;

  const _EditorPrimaryActionButton({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.isLoading,
    required this.gradient,
    required this.onPressed,
    this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Opacity(
      opacity: enabled ? 1.0 : 0.45,
      child: Container(
        height: 66,
        decoration: BoxDecoration(
          gradient: gradient,
          borderRadius: BorderRadius.circular(14),
          boxShadow: enabled
              ? [
                  BoxShadow(
                    color: AppColors.primaryStart.withValues(alpha: 0.28),
                    blurRadius: 12,
                    offset: const Offset(0, 5),
                  ),
                ]
              : null,
        ),
        child: Row(
          children: [
            Expanded(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: const BorderRadius.horizontal(
                    left: Radius.circular(14),
                  ),
                  onTap: onPressed,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (isLoading)
                              const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            else
                              Icon(icon, color: Colors.white, size: 17),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 9.8,
                            color: Color(0xFFE2E8F0),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (onRefresh != null || !enabled)
              Container(
                width: 1,
                height: 36,
                color: Colors.white.withValues(alpha: 0.24),
              ),
            Tooltip(
              message: 'Refresh $title',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: const BorderRadius.horizontal(
                    right: Radius.circular(14),
                  ),
                  onTap: onRefresh,
                  child: SizedBox(
                    width: 36,
                    height: 66,
                    child: Icon(
                      Icons.refresh_rounded,
                      color: Colors.white.withValues(alpha: 0.95),
                      size: 19,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SrtSegmentCard extends StatefulWidget {
  final SrtSegment segment;
  final bool isActiveSynced;
  final bool isPlayingAudio;
  final VoidCallback onCardTap;
  final ValueChanged<String> onTextChanged;
  final VoidCallback onToggleGender;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback? onSplitTap;
  final VoidCallback? onDeleteTap;
  final VoidCallback? onRetryTap;
  final VoidCallback onPlayTap;

  const _SrtSegmentCard({
    super.key,
    required this.segment,
    required this.isActiveSynced,
    required this.isPlayingAudio,
    required this.onCardTap,
    required this.onTextChanged,
    required this.onToggleGender,
    required this.onSpeedChanged,
    this.onSplitTap,
    this.onDeleteTap,
    this.onRetryTap,
    required this.onPlayTap,
  });

  @override
  State<_SrtSegmentCard> createState() => _SrtSegmentCardState();
}

class _SrtSegmentCardState extends State<_SrtSegmentCard> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.segment.displayText);
  }

  @override
  void didUpdateWidget(covariant _SrtSegmentCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final incoming = widget.segment.displayText;
    if (incoming != _controller.text &&
        oldWidget.segment.displayText != incoming) {
      _controller.text = incoming;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seg = widget.segment;
    final hasError = seg.errorMessage != null && seg.errorMessage!.isNotEmpty;
    final isFemale = seg.gender == SpeakerGender.female;
    final genderColor =
        isFemale ? const Color(0xFFF472B6) : const Color(0xFF60A5FA);

    final borderColor = hasError
        ? AppColors.danger
        : (widget.isActiveSynced
            ? AppColors.primaryStart // Glowing #7C3AED border for active SRT line
            : (widget.isPlayingAudio ? AppColors.success : AppPalette.of(context).border));

    return GestureDetector(
      onTap: widget.onCardTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: hasError
              ? AppColors.danger.withValues(alpha: 0.08)
              : (widget.isActiveSynced
                  ? AppColors.primaryStart.withValues(alpha: 0.10)
                  : AppPalette.of(context).cardSurface),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: borderColor,
            width: (widget.isActiveSynced || hasError) ? 2.0 : 1.0,
          ),
          boxShadow: widget.isActiveSynced
              ? [
                  BoxShadow(
                    color: AppColors.primaryStart.withValues(alpha: 0.42),
                    blurRadius: 16,
                    spreadRadius: 0.5,
                  ),
                ]
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Top row: #Index + Timecode + Gender toggle + optional Refresh + Play button
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: widget.isActiveSynced
                        ? AppColors.primaryStart.withValues(alpha: 0.25)
                        : AppPalette.of(context).background,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: widget.isActiveSynced
                          ? AppColors.primaryStart
                          : AppPalette.of(context).border,
                    ),
                  ),
                  child: Text(
                    '#${seg.index}  ${seg.compactRange}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: widget.isActiveSynced
                          ? const Color(0xFFE9D5FF)
                          : AppPalette.of(context).textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                InkWell(
                  onTap: widget.onToggleGender,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 3.5,
                    ),
                    decoration: BoxDecoration(
                      color: genderColor.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: genderColor.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isFemale ? Icons.female_rounded : Icons.male_rounded,
                          size: 14,
                          color: genderColor,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          seg.gender.khmerTag,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: genderColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                if (widget.onSplitTap != null) ...[
                  SizedBox(
                    width: 32,
                    height: 32,
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      tooltip: 'បំបែកឃ្លា #${seg.index} ជា ២ ឃ្លាខ្លី',
                      color: const Color(0xFFC4B5FD),
                      style: IconButton.styleFrom(
                        backgroundColor: AppPalette.of(context).background,
                      ),
                      onPressed: widget.onSplitTap,
                      icon: const Icon(Icons.content_cut_rounded, size: 16),
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
                if (widget.onDeleteTap != null) ...[
                  SizedBox(
                    width: 32,
                    height: 32,
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      tooltip: 'លុបឃ្លា #${seg.index}',
                      color: const Color(0xFFF87171),
                      style: IconButton.styleFrom(
                        backgroundColor:
                            AppColors.danger.withValues(alpha: 0.12),
                      ),
                      onPressed: widget.onDeleteTap,
                      icon: const Icon(Icons.delete_outline_rounded, size: 17),
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
                if (widget.onRetryTap != null) ...[
                  SizedBox(
                    width: 34,
                    height: 34,
                    child: IconButton.filled(
                      padding: EdgeInsets.zero,
                      tooltip: 'Refresh សំឡេងឃ្លា #${seg.index}',
                      style: IconButton.styleFrom(
                        backgroundColor:
                            AppColors.danger.withValues(alpha: 0.22),
                        foregroundColor: const Color(0xFFFCA5A5),
                      ),
                      onPressed: seg.isGeneratingTts ? null : widget.onRetryTap,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                SizedBox(
                  width: 34,
                  height: 34,
                  child: IconButton.filled(
                    padding: EdgeInsets.zero,
                    style: IconButton.styleFrom(
                      backgroundColor: widget.isPlayingAudio
                          ? AppColors.success
                          : AppColors.primaryStart.withValues(alpha: 0.2),
                      foregroundColor: widget.isPlayingAudio
                          ? Colors.white
                          : const Color(0xFFC4B5FD),
                    ),
                    onPressed: seg.isGeneratingTts ? null : widget.onPlayTap,
                    icon: seg.isGeneratingTts
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : Icon(
                            widget.isPlayingAudio
                                ? Icons.stop_rounded
                                : Icons.play_arrow_rounded,
                            size: 19,
                          ),
                  ),
                ),
              ],
            ),

            if (hasError) ...[
              const SizedBox(height: 6),
              Text(
                seg.errorMessage!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 10.5,
                  color: Color(0xFFFCA5A5),
                ),
              ),
            ],

            const SizedBox(height: 8),

            TextField(
              controller: _controller,
              maxLines: null,
              minLines: 1,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.45,
                color: AppPalette.of(context).textPrimary,
              ),
              decoration: const InputDecoration(
                hintText: 'វាយ ឬកែអត្ថបទភាសាខ្មែរនៅទីនេះ...',
                isDense: true,
              ),
              onTap: widget.onCardTap,
              onChanged: widget.onTextChanged,
            ),

            const SizedBox(height: 4),

            Row(
              children: [
                Icon(
                  Icons.speed_rounded,
                  size: 15,
                  color: AppPalette.of(context).textSecondary,
                ),
                const SizedBox(width: 5),
                Text(
                  'ល្បឿន',
                  style:
                      TextStyle(fontSize: 11.5, color: AppPalette.of(context).textSecondary),
                ),
                Expanded(
                  child: Slider(
                    value: seg.speed.clamp(1.0, 2.0),
                    min: 1.0,
                    max: 2.0,
                    divisions: 10,
                    onChanged: widget.onSpeedChanged,
                  ),
                ),
                Container(
                  width: 42,
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  decoration: BoxDecoration(
                    color: AppPalette.of(context).background,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(color: AppPalette.of(context).border),
                  ),
                  child: Text(
                    '${seg.speed.toStringAsFixed(1)}x',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFA78BFA),
                    ),
                  ),
                ),
              ],
            ),

            if (seg.errorMessage != null && seg.errorMessage!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(
                  seg.errorMessage!,
                  style: const TextStyle(fontSize: 11, color: AppColors.danger),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ExportOptionTile extends StatelessWidget {
  final ExportFormat format;
  final VoidCallback onTap;

  const _ExportOptionTile({
    required this.format,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final icon = switch (format) {
      ExportFormat.hd1080 => Icons.hd_rounded,
      ExportFormat.hd720 => Icons.sd_rounded,
      ExportFormat.original => Icons.high_quality_rounded,
      ExportFormat.srtOnly => Icons.subtitles_rounded,
    };

    return Material(
      color: AppPalette.of(context).background,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: AppPalette.of(context).border),
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.primaryStart.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(icon, color: const Color(0xFFC4B5FD), size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      format.shortLabel,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: AppPalette.of(context).textPrimary,
                      ),
                    ),
                    Text(
                      format.subtitle,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppPalette.of(context).textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: AppPalette.of(context).textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
