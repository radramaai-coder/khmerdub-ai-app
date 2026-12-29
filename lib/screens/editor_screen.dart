import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import '../models/srt_segment.dart';
import '../models/video_project.dart';
import '../providers/app_state.dart';
import '../theme/app_theme.dart';

class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  VideoPlayerController? _videoController;
  String? _loadedVideoPath;
  bool _isMuted = false;

  @override
  void dispose() {
    _videoController?.dispose();
    super.dispose();
  }

  void _syncVideoController(VideoProject? project) {
    final targetPath = project?.videoPath;
    if (targetPath == _loadedVideoPath) return;

    _videoController?.dispose();
    _videoController = null;
    _loadedVideoPath = targetPath;

    if (targetPath != null &&
        targetPath.isNotEmpty &&
        File(targetPath).existsSync()) {
      final controller = VideoPlayerController.file(File(targetPath));
      _videoController = controller;
      controller.initialize().then((_) {
        if (!mounted) return;
        final mute = _isMuted || (project?.removeOriginalVoice ?? false);
        controller.setVolume(mute ? 0.0 : 1.0);
        setState(() {});
      }).catchError((_) {});
      controller.addListener(() {
        if (mounted) setState(() {});
      });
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

  void _showErrorLogDialog(String title, String errorDetails) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.cardSurface,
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
                style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            errorDetails,
            style: const TextStyle(
              fontSize: 12,
              height: 1.45,
              color: Color(0xFFFCA5A5),
            ),
          ),
        ),
        actions: [
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.primaryStart),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('យល់ព្រម'),
          ),
        ],
      ),
    );
  }

  void _openExportModal(VideoProject project) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.cardSurface,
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
                    color: AppColors.border,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'នាំចេញវីដេអូ (Export Video)',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                project.isHevc
                    ? 'រកឃើញ H.265 (${project.width}×${project.height}) → បម្លែង H.264 ultrafast ស្វ័យប្រវត្តិ'
                    : 'ទំហំដើម៖ ${project.width}×${project.height} • ជ្រើសរើសទម្រង់នាំចេញ',
                style: TextStyle(
                  fontSize: 12.5,
                  color: project.isHevc
                      ? const Color(0xFFC4B5FD)
                      : AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 14),
              for (final fmt in ExportFormat.values) ...[
                _ExportOptionTile(
                  format: fmt,
                  onTap: () async {
                    Navigator.pop(sheetCtx);
                    try {
                      final outPath =
                          await context.read<AppState>().exportActiveProject(fmt);
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('Export រួចរាល់៖ $outPath'),
                          backgroundColor: AppColors.success,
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
              color: AppColors.cardSurface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.movie_filter_outlined,
                  size: 50,
                  color: AppColors.textMuted,
                ),
                const SizedBox(height: 12),
                const Text(
                  'មិនទាន់បានជ្រើសរើសវីដេអូទេ',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'សូមនាំចូលវីដេអូពីផ្ទាំង «ទំព័រដើម» ដើម្បីចាប់ផ្តើមបកប្រែ និងកែសម្រួល SRT។',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: AppColors.textSecondary,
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
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: const BoxDecoration(
            color: AppColors.cardSurface,
            border: Border(bottom: BorderSide(color: AppColors.border)),
          ),
          child: Row(
            children: [
              TextButton.icon(
                onPressed: () => state.setTab(0),
                style: TextButton.styleFrom(
                  foregroundColor: AppColors.textPrimary,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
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
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              GradientButton(
                height: 38,
                borderRadius: 10,
                onPressed: isBusy ? null : () => _openExportModal(project),
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.ios_share_rounded, color: Colors.white, size: 16),
                      SizedBox(width: 6),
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

        // Scrollable Body: Video Player + 2-Column Grid Buttons + SRT Cards
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
            children: [
              // Video Player Card
              _VideoPlayerCard(
                controller: _videoController,
                project: project,
                isMuted: _isMuted,
                onToggleMute: () {
                  setState(() => _isMuted = !_isMuted);
                  final effectiveMute =
                      _isMuted || project.removeOriginalVoice;
                  _videoController?.setVolume(effectiveMute ? 0.0 : 1.0);
                },
                onRemoveOriginalVoiceChanged: (val) {
                  state.toggleActiveProjectRemoveOriginalVoice(val);
                  final effectiveMute = _isMuted || val;
                  _videoController?.setVolume(effectiveMute ? 0.0 : 1.0);
                },
              ),

              const SizedBox(height: 14),

              // EXACTLY 2 Equal-Width Large Buttons (Grid 2 Columns)
              Row(
                children: [
                  Expanded(
                    child: _EditorPrimaryActionButton(
                      title: '១. បកប្រែរឿង',
                      subtitle: 'Transcribe → Gender AI → Gemini',
                      icon: Icons.translate_rounded,
                      isLoading: state.isTranslatingPipeline,
                      gradient: AppColors.primaryGradient,
                      onPressed: isBusy ? null : _runTranslateStory,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _EditorPrimaryActionButton(
                      title: '២. បង្កើតសំឡេង',
                      subtitle: 'Fast Parallel Edge TTS',
                      icon: Icons.record_voice_over_rounded,
                      isLoading: state.isGeneratingVoices,
                      gradient: const LinearGradient(
                        colors: [Color(0xFF059669), Color(0xFF10B981)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      onPressed:
                          isBusy || project.segments.isEmpty
                              ? null
                              : _runGenerateVoices,
                    ),
                  ),
                ],
              ),

              // Compact inline status indicator for 3-step pipeline / TTS / Export
              if (state.editorStatusText.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.cardSurface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: state.editorErrorMessage != null
                          ? AppColors.danger.withValues(alpha: 0.6)
                          : (isBusy
                              ? AppColors.primaryStart.withValues(alpha: 0.5)
                              : AppColors.border),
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
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: state.editorErrorMessage != null
                                    ? const Color(0xFFFCA5A5)
                                    : AppColors.textPrimary,
                              ),
                            ),
                          ),
                          if (isBusy)
                            Text(
                              '${(state.editorProgress * 100).round()}%',
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFA78BFA),
                              ),
                            )
                          else if (state.editorErrorMessage != null)
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              onPressed: state.clearEditorError,
                              icon: const Icon(
                                Icons.close_rounded,
                                size: 16,
                                color: AppColors.textMuted,
                              ),
                            ),
                        ],
                      ),
                      if (state.editorErrorMessage != null) ...[
                        const SizedBox(height: 6),
                        SelectableText(
                          state.editorErrorMessage!,
                          style: const TextStyle(
                            fontSize: 11.5,
                            height: 1.4,
                            color: Color(0xFFFCA5A5),
                          ),
                        ),
                      ],
                      if (isBusy) ...[
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(99),
                          child: LinearProgressIndicator(
                            value: state.editorProgress.clamp(0.03, 1.0),
                            minHeight: 4,
                            backgroundColor: AppColors.border,
                            valueColor: const AlwaysStoppedAnimation<Color>(
                              AppColors.primaryStart,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 18),

              // SRT List Header
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'បញ្ជីអក្សររត់ SRT (${project.segments.length} ឃ្លាខ្លី)',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.cardSurface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: const Text(
                      '1–3s/ឃ្លា • រក្សា Pitch',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              if (project.segments.isEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    vertical: 32,
                    horizontal: 18,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.cardSurface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Column(
                    children: [
                      Icon(
                        Icons.subtitles_outlined,
                        size: 40,
                        color: AppColors.textMuted,
                      ),
                      SizedBox(height: 10),
                      Text(
                        'មិនទាន់មានបន្ទាត់ SRT នៅឡើយទេ',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      SizedBox(height: 4),
                      Text(
                        'ចុច «១. បកប្រែរឿង» ខាងលើ ដើម្បីស្រង់សំឡេង វិភាគភេទ [ប្រុស]/[ស្រី] និងបកប្រែជាភាសាខ្មែរ។',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                )
              else
                ...project.segments.map(
                  (seg) => Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _SrtSegmentCard(
                      key: ValueKey(seg.id),
                      segment: seg,
                      isPlaying: state.playingSegmentId == seg.id,
                      onTextChanged: (val) =>
                          state.updateSegmentKhmerText(seg.id, val),
                      onToggleGender: () => state.toggleSegmentGender(seg.id),
                      onSpeedChanged: (val) =>
                          state.updateSegmentSpeed(seg.id, val),
                      onPlayTap: () async {
                        try {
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
                ),
            ],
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
  final VoidCallback onToggleMute;
  final ValueChanged<bool> onRemoveOriginalVoiceChanged;

  const _VideoPlayerCard({
    required this.controller,
    required this.project,
    required this.isMuted,
    required this.onToggleMute,
    required this.onRemoveOriginalVoiceChanged,
  });

  String _formatPos(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final initialized = controller != null && controller!.value.isInitialized;
    final position = initialized ? controller!.value.position : Duration.zero;
    final duration = initialized
        ? controller!.value.duration
        : Duration(milliseconds: project.durationMs);
    final maxMs =
        duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final curMs = position.inMilliseconds.toDouble().clamp(0.0, maxMs);

    return Container(
      decoration: BoxDecoration(
        color: AppColors.cardSurface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        children: [
          ClipRRect(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(17)),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Container(
                color: Colors.black,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (initialized)
                      Center(
                        child: AspectRatio(
                          aspectRatio: controller!.value.aspectRatio,
                          child: VideoPlayer(controller!),
                        ),
                      )
                    else
                      Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(
                            Icons.videocam_rounded,
                            color: AppColors.textMuted,
                            size: 40,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            project.codecBadge,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    // Center Play/Pause overlay tap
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
                          duration: const Duration(milliseconds: 180),
                          child: Container(
                            width: 54,
                            height: 54,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.6),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 34,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),

          // Player Controls: Play/Pause + Seek bar + Mute
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
            child: Row(
              children: [
                IconButton(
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
                    size: 30,
                  ),
                ),
                Text(
                  _formatPos(position),
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.textSecondary,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: curMs,
                    min: 0.0,
                    max: maxMs,
                    onChanged: initialized
                        ? (v) => controller!.seekTo(
                              Duration(milliseconds: v.round()),
                            )
                        : null,
                  ),
                ),
                Text(
                  _formatPos(duration),
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.textSecondary,
                  ),
                ),
                IconButton(
                  tooltip: isMuted ? 'បើកសំឡេង' : 'បិទសំឡេង',
                  onPressed: onToggleMute,
                  icon: Icon(
                    isMuted || project.removeOriginalVoice
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    color: isMuted || project.removeOriginalVoice
                        ? AppColors.danger
                        : AppColors.textPrimary,
                    size: 21,
                  ),
                ),
              ],
            ),
          ),

          const Divider(height: 1),

          // Toggle Switch: Remove Original Voice
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
            child: Row(
              children: [
                const Icon(
                  Icons.voice_over_off_rounded,
                  size: 18,
                  color: AppColors.textSecondary,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'បិទសំឡេងដើម (Remove Original Voice)',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
                Switch(
                  value: project.removeOriginalVoice,
                  onChanged: onRemoveOriginalVoiceChanged,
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

  const _EditorPrimaryActionButton({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.isLoading,
    required this.gradient,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Opacity(
      opacity: enabled ? 1.0 : 0.45,
      child: Container(
        height: 76,
        decoration: BoxDecoration(
          gradient: gradient,
          borderRadius: BorderRadius.circular(16),
          boxShadow: enabled
              ? [
                  BoxShadow(
                    color: AppColors.primaryStart.withValues(alpha: 0.28),
                    blurRadius: 14,
                    offset: const Offset(0, 6),
                  ),
                ]
              : null,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: onPressed,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (isLoading)
                        const SizedBox(
                          width: 17,
                          height: 17,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: Colors.white,
                          ),
                        )
                      else
                        Icon(icon, color: Colors.white, size: 19),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: Color(0xFFE2E8F0),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SrtSegmentCard extends StatefulWidget {
  final SrtSegment segment;
  final bool isPlaying;
  final ValueChanged<String> onTextChanged;
  final VoidCallback onToggleGender;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback onPlayTap;

  const _SrtSegmentCard({
    super.key,
    required this.segment,
    required this.isPlaying,
    required this.onTextChanged,
    required this.onToggleGender,
    required this.onSpeedChanged,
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
    final isFemale = seg.gender == SpeakerGender.female;
    final genderColor =
        isFemale ? const Color(0xFFF472B6) : const Color(0xFF60A5FA);

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppColors.cardSurface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: widget.isPlaying ? AppColors.success : AppColors.border,
          width: widget.isPlaying ? 1.5 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Top row: #Index + Timecode + Gender toggle + Play button
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppColors.background,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppColors.border),
                ),
                child: Text(
                  '#${seg.index}  ${seg.compactRange}',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // Clickable Gender Toggle [ប្រុស] / [ស្រី]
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
              // Play Phrase Audio button
              SizedBox(
                width: 36,
                height: 36,
                child: IconButton.filled(
                  padding: EdgeInsets.zero,
                  style: IconButton.styleFrom(
                    backgroundColor: widget.isPlaying
                        ? AppColors.success
                        : AppColors.primaryStart.withValues(alpha: 0.2),
                    foregroundColor: widget.isPlaying
                        ? Colors.white
                        : const Color(0xFFC4B5FD),
                  ),
                  onPressed: seg.isGeneratingTts ? null : widget.onPlayTap,
                  icon: seg.isGeneratingTts
                      ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Icon(
                          widget.isPlaying
                              ? Icons.stop_rounded
                              : Icons.play_arrow_rounded,
                          size: 20,
                        ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 10),

          // Direct Editable Khmer Text Box
          TextField(
            controller: _controller,
            maxLines: null,
            minLines: 1,
            style: const TextStyle(
              fontSize: 14,
              height: 1.5,
              color: AppColors.textPrimary,
            ),
            decoration: const InputDecoration(
              hintText: 'វាយ ឬកែអត្ថបទភាសាខ្មែរនៅទីនេះ...',
              isDense: true,
            ),
            onChanged: widget.onTextChanged,
          ),

          const SizedBox(height: 8),

          // Speed Slider (1.0x – 2.0x)
          Row(
            children: [
              const Icon(
                Icons.speed_rounded,
                size: 16,
                color: AppColors.textSecondary,
              ),
              const SizedBox(width: 6),
              const Text(
                'ល្បឿន',
                style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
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
                width: 44,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(vertical: 2.5),
                decoration: BoxDecoration(
                  color: AppColors.background,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: AppColors.border),
                ),
                child: Text(
                  '${seg.speed.toStringAsFixed(1)}x',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFA78BFA),
                  ),
                ),
              ),
            ],
          ),

          if (seg.errorMessage != null && seg.errorMessage!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                seg.errorMessage!,
                style: const TextStyle(fontSize: 11, color: AppColors.danger),
              ),
            ),
        ],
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
      color: AppColors.background,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: AppColors.border),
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
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    Text(
                      format.subtitle,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.chevron_right_rounded,
                color: AppColors.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
