import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/batch_item.dart';
import '../models/video_project.dart';
import '../providers/app_state.dart';
import '../services/ffmpeg_service.dart';
import '../theme/app_theme.dart';

class BatchScreen extends StatelessWidget {
  const BatchScreen({super.key});

  Future<void> _handleAddVideos(BuildContext context) async {
    try {
      final count = await context.read<AppState>().addVideosToBatchQueue();
      if (!context.mounted) return;
      if (count > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('បានបន្ថែមវីដេអូ $count ទៅក្នុងជួរ Batch')),
        );
      }
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('មិនអាចបន្ថែមវីដេអូបានទេ៖ $e'),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  Future<void> _handleStartBatch(BuildContext context) async {
    try {
      await context.read<AppState>().startBatchProcessing();
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('ដំណើរការបកប្រែជាបាច់បានបញ្ចប់ 100%!'),
          backgroundColor: AppColors.success,
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  void _openAutoMergeBottomSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppPalette.of(context).cardSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => const _AutoMergeBottomSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final settings = state.settings;
    final queue = state.batchQueue;
    final failedEpisodes = state.failedBatchEpisodes;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 22),
      children: [
        // Red Summary Alert Banner listing all failed episodes + 1-tap Retry Failed
        if (failedEpisodes.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.all(14),
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              color: AppColors.danger.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: AppColors.danger,
                width: 1.5,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.warning_amber_rounded,
                      color: AppColors.danger,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'មានបញ្ហា៖ ${failedEpisodes.map((e) => 'ភាគ ${e.episodeNumber.toString().padLeft(2, '0')}').join(', ')}',
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFFCA5A5),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'ភាគដែលមានបញ្ហានឹងបន្តដំណើរការពីចំណុច Checkpoint ចុងក្រោយ ដោយមិនចាប់ផ្តើមពីដំបូងឡើយ។',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 42,
                  child: FilledButton.icon(
                    onPressed: state.isBatchRunning
                        ? null
                        : () => state.retryFailedBatchItems(),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.danger,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(11),
                      ),
                    ),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text(
                      'សាកល្បងឡើងវិញ (Retry Failed)',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],

        // Top Control Card
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AppPalette.of(context).cardSurface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: AppPalette.of(context).border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.auto_awesome_motion_rounded,
                    color: Color(0xFFA78BFA),
                    size: 20,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'បកប្រែជាបាច់ (Batch Auto-Dub)',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: AppPalette.of(context).textPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 6),
              // Toggle 1: Auto Export
              _ControlSwitchRow(
                title: 'នាំចេញស្វ័យប្រវត្តិ (Auto Export)',
                subtitle: 'Export រក្សាទំហំដើមស្វ័យប្រវត្តិបន្ទាប់ពីបង្កើតសំឡេងរួច',
                value: settings.autoExportBatch,
                onChanged: state.isBatchRunning
                    ? null
                    : (val) => state.updateSettings(
                          settings.copyWith(autoExportBatch: val),
                        ),
              ),
              // Toggle 2: Background Music
              _ControlSwitchRow(
                title: 'តន្ត្រីផ្ទៃខាងក្រោយ (Background Music)',
                subtitle: 'រក្សាសំឡេងភ្លេងដើមតិចៗនៅពីក្រោយសំឡេងខ្មែរ',
                value: settings.backgroundMusicBatch,
                onChanged: state.isBatchRunning
                    ? null
                    : (val) => state.updateSettings(
                          settings.copyWith(backgroundMusicBatch: val),
                        ),
              ),

              const SizedBox(height: 14),

              // IDLE STATE vs RUNNING STATE
              if (!state.isBatchRunning) ...[
                // 2 Side-by-side buttons: Add Videos & Merge
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 46,
                        child: OutlinedButton.icon(
                          onPressed: () => _handleAddVideos(context),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppPalette.of(context).textPrimary,
                            backgroundColor: AppPalette.of(context).background,
                            side: BorderSide(color: AppPalette.of(context).border),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(13),
                            ),
                          ),
                          icon: const Icon(Icons.add_circle_outline_rounded, size: 19),
                          label: const Text(
                            'បន្ថែមវីដេអូ',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: SizedBox(
                        height: 46,
                        child: OutlinedButton.icon(
                          onPressed: () => _openAutoMergeBottomSheet(context),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: const Color(0xFFC4B5FD),
                            backgroundColor:
                                AppColors.primaryStart.withValues(alpha: 0.12),
                            side: BorderSide(
                              color: AppColors.primaryStart.withValues(alpha: 0.45),
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(13),
                            ),
                          ),
                          icon: const Icon(Icons.merge_type_rounded, size: 19),
                          label: const Text(
                            'បញ្ចូលវីដេអូ (Merge)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // Full-width Primary Gradient Start button
                GradientButton(
                  height: 52,
                  onPressed: queue.any((q) => q.stage != BatchStage.completed)
                      ? () => _handleStartBatch(context)
                      : null,
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.play_arrow_rounded, color: Colors.white, size: 24),
                      SizedBox(width: 8),
                      Text(
                        'ចាប់ផ្តើម (Start)',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ] else ...[
                // RUNNING STATE: Progress Bar + Pause / Cancel All
                // Automatically hidden once batch reaches 100% completion.
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppPalette.of(context).background,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: AppColors.primaryStart.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              state.batchStatusMessage.isEmpty
                                  ? 'កំពុងដំណើរការបកប្រែជាបាច់...'
                                  : state.batchStatusMessage,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: AppPalette.of(context).textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${(state.batchOverallProgress * 100).round()}%',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFA78BFA),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(999),
                        child: LinearProgressIndicator(
                          value: state.batchOverallProgress.clamp(0.02, 1.0),
                          minHeight: 8,
                          backgroundColor: AppPalette.of(context).border,
                          valueColor: const AlwaysStoppedAnimation<Color>(
                            AppColors.primaryStart,
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 44,
                              child: OutlinedButton(
                                onPressed: state.togglePauseBatch,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: AppColors.warning,
                                  backgroundColor:
                                      AppColors.warning.withValues(alpha: 0.12),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  side: BorderSide(
                                    color: AppColors.warning.withValues(alpha: 0.45),
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        state.isBatchPaused
                                            ? Icons.play_arrow_rounded
                                            : Icons.pause_rounded,
                                        size: 18,
                                      ),
                                      const SizedBox(width: 5),
                                      Text(
                                        state.isBatchPaused
                                            ? 'បន្ត (Resume)'
                                            : 'ផ្អាក (Pause)',
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: SizedBox(
                              height: 44,
                              child: OutlinedButton(
                                onPressed: state.cancelAllBatch,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: const Color(0xFFFCA5A5),
                                  backgroundColor:
                                      AppColors.danger.withValues(alpha: 0.14),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  side: BorderSide(
                                    color: AppColors.danger.withValues(alpha: 0.45),
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                                child: const FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.stop_circle_outlined, size: 18),
                                      SizedBox(width: 5),
                                      Text(
                                        'បោះបង់ទាំងអស់',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),

        const SizedBox(height: 22),

        // Queue List Header with Select -> Select All + Clear + បោះបង់ទាំងអស់ buttons
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 8,
          children: [
            Text(
              'បញ្ជីវីដេអូក្នុងជួរ (${queue.length})',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: AppPalette.of(context).textPrimary,
              ),
            ),
            if (queue.isNotEmpty && !state.isBatchRunning)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  TextButton(
                    onPressed: state.toggleBatchSelectMode,
                    style: TextButton.styleFrom(
                      backgroundColor: state.isBatchSelectMode
                          ? AppColors.primaryStart.withValues(alpha: 0.18)
                          : AppPalette.of(context).cardSurface,
                      foregroundColor: state.isBatchSelectMode
                          ? const Color(0xFFC4B5FD)
                          : AppPalette.of(context).textPrimary,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(
                          color: state.isBatchSelectMode
                              ? AppColors.primaryStart.withValues(alpha: 0.5)
                              : AppPalette.of(context).border,
                        ),
                      ),
                    ),
                    child: Text(
                      state.isBatchSelectMode
                          ? 'ជ្រើសរើសទាំងអស់'
                          : 'ជ្រើសរើស (Select)',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (state.isBatchSelectMode)
                    TextButton(
                      onPressed: state.selectedBatchProjectIds.isNotEmpty
                          ? state.clearSelectedBatchItems
                          : state.exitBatchSelectMode,
                      style: TextButton.styleFrom(
                        backgroundColor: AppColors.danger.withValues(alpha: 0.14),
                        foregroundColor: const Color(0xFFFCA5A5),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(
                            color: AppColors.danger.withValues(alpha: 0.35),
                          ),
                        ),
                      ),
                      child: Text(
                        state.selectedBatchProjectIds.isNotEmpty
                            ? 'Clear (${state.selectedBatchProjectIds.length})'
                            : 'Clear',
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    )
                  else
                    TextButton.icon(
                      onPressed: state.cancelAndClearAllBatchQueue,
                      style: TextButton.styleFrom(
                        backgroundColor: AppColors.danger.withValues(alpha: 0.12),
                        foregroundColor: const Color(0xFFFCA5A5),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 6,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(
                            color: AppColors.danger.withValues(alpha: 0.35),
                          ),
                        ),
                      ),
                      icon: const Icon(Icons.delete_sweep_rounded, size: 15),
                      label: const Text(
                        'បោះបង់ទាំងអស់',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),

        const SizedBox(height: 12),

        if (queue.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 20),
            decoration: BoxDecoration(
              color: AppPalette.of(context).cardSurface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppPalette.of(context).border),
            ),
            child: Column(
              children: [
                Icon(
                  Icons.playlist_add_rounded,
                  size: 46,
                  color: AppPalette.of(context).textMuted,
                ),
                SizedBox(height: 10),
                Text(
                  'ជួរបកប្រែជាបាច់ទទេ',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppPalette.of(context).textPrimary,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  'ចុច «បន្ថែមវីដេអូ» ដើម្បីរើសវីដេអូច្រើនឯកសារ ហើយបកប្រែ និង Export ដោយស្វ័យប្រវត្តិ។',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
              ],
            ),
          )
        else
          ...List.generate(queue.length, (idx) {
            final item = queue[idx];
            final project = state.findProjectById(item.projectId);
            if (project == null) return const SizedBox.shrink();
            final isSelected =
                state.selectedBatchProjectIds.contains(item.projectId);
            final canRetryItem = !state.isBatchRunning &&
                (item.stage == BatchStage.failed ||
                    item.stage == BatchStage.cancelled);
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _BatchQueueCard(
                episodeNumber: idx + 1,
                project: project,
                item: item,
                showCheckbox: state.isBatchSelectMode,
                isSelected: isSelected,
                onRetry: canRetryItem
                    ? () => state.retrySingleBatchItem(project.id)
                    : null,
                onTap: () {
                  if (state.isBatchSelectMode) {
                    state.toggleBatchItemSelected(item.projectId);
                  } else {
                    state.openProjectInEditor(project.id);
                  }
                },
                onCheckboxChanged: (_) =>
                    state.toggleBatchItemSelected(item.projectId),
              ),
            );
          }),
      ],
    );
  }
}

class _ControlSwitchRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  const _ControlSwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppPalette.of(context).textPrimary,
                  ),
                ),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 12,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _BatchQueueCard extends StatelessWidget {
  final int episodeNumber;
  final VideoProject project;
  final BatchQueueItem item;
  final bool showCheckbox;
  final bool isSelected;
  final VoidCallback? onRetry;
  final VoidCallback onTap;
  final ValueChanged<bool?> onCheckboxChanged;

  const _BatchQueueCard({
    required this.episodeNumber,
    required this.project,
    required this.item,
    required this.showCheckbox,
    required this.isSelected,
    this.onRetry,
    required this.onTap,
    required this.onCheckboxChanged,
  });

  @override
  Widget build(BuildContext context) {
    final isFailed = item.stage == BatchStage.failed;
    final epTag = 'ភាគ ${episodeNumber.toString().padLeft(2, '0')}';
    final color = switch (item.stage) {
      BatchStage.completed => AppColors.success,
      BatchStage.failed || BatchStage.cancelled => AppColors.danger,
      BatchStage.queued => AppColors.warning,
      _ => const Color(0xFFA78BFA),
    };

    return Material(
      color: isFailed
          ? AppColors.danger.withValues(alpha: 0.08)
          : AppPalette.of(context).cardSurface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: isFailed
                  ? AppColors.danger
                  : (isSelected ? AppColors.primaryStart : AppPalette.of(context).border),
              width: isFailed ? 1.8 : (isSelected ? 1.5 : 1),
            ),
          ),
          child: Row(
            children: [
              if (showCheckbox) ...[
                Checkbox(
                  value: isSelected,
                  onChanged: onCheckboxChanged,
                  activeColor: AppColors.primaryStart,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(5),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 64,
                  height: 48,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (project.thumbnailPath != null &&
                          File(project.thumbnailPath!).existsSync())
                        Image.file(
                          File(project.thumbnailPath!),
                          fit: BoxFit.cover,
                        )
                      else
                        Container(
                          color: AppPalette.of(context).background,
                          child: Icon(
                            Icons.movie_outlined,
                            color: AppPalette.of(context).textMuted,
                          ),
                        ),
                      Positioned(
                        left: 3,
                        top: 3,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: isFailed
                                ? AppColors.danger
                                : Colors.black.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            epTag,
                            style: const TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      project.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: AppPalette.of(context).textPrimary,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: isFailed
                                ? AppColors.danger
                                : color.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: isFailed
                                  ? AppColors.danger
                                  : color.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Text(
                            isFailed
                                ? item.failedBadgeLabel(episodeNumber)
                                : item.stage.khmerLabel,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: isFailed ? Colors.white : color,
                            ),
                          ),
                        ),
                        Text(
                          project.codecBadge,
                          style: TextStyle(
                            fontSize: 11,
                            color: AppPalette.of(context).textSecondary,
                          ),
                        ),
                      ],
                    ),
                    if (isFailed &&
                        item.errorMessage != null &&
                        item.errorMessage!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        item.errorMessage!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFFFCA5A5),
                        ),
                      ),
                    ],
                    if (item.progress > 0 && item.progress < 1 && !isFailed) ...[
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(99),
                        child: LinearProgressIndicator(
                          value: item.progress,
                          minHeight: 4,
                          backgroundColor: AppPalette.of(context).border,
                          valueColor: AlwaysStoppedAnimation<Color>(color),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (onRetry != null && !showCheckbox) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: 'Refresh (បន្តពីចំណុចមានបញ្ហា)',
                  child: Material(
                    color: (isFailed ? AppColors.danger : AppColors.primaryStart)
                        .withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(11),
                    child: InkWell(
                      onTap: onRetry,
                      borderRadius: BorderRadius.circular(11),
                      child: Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(
                            color: (isFailed
                                    ? AppColors.danger
                                    : AppColors.primaryStart)
                                .withValues(alpha: 0.55),
                          ),
                        ),
                        child: Icon(
                          Icons.refresh_rounded,
                          color: isFailed
                              ? const Color(0xFFFCA5A5)
                              : const Color(0xFFC4B5FD),
                          size: 21,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Auto Merge Bottom Sheet — displays **ONLY 100% completed videos**.
class _AutoMergeBottomSheet extends StatefulWidget {
  const _AutoMergeBottomSheet();

  @override
  State<_AutoMergeBottomSheet> createState() => _AutoMergeBottomSheetState();
}

class _AutoMergeBottomSheetState extends State<_AutoMergeBottomSheet> {
  final Set<String> _selectedIds = {};
  final Map<String, VideoProbeInfo> _realProbes = {};
  MergeResolutionMode _resolutionMode = MergeResolutionMode.original;
  bool _isProbingRealSizes = false;

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    final completed = state.completedProjectsForMerge;
    _selectedIds.addAll(completed.map((p) => p.id));
    _probeRealVideoMetadata(state, completed);
  }

  Future<void> _probeRealVideoMetadata(
    AppState state,
    List<VideoProject> projects,
  ) async {
    if (projects.isEmpty) return;
    setState(() => _isProbingRealSizes = true);
    try {
      await Future.wait(
        projects.map((proj) async {
          final targetPath = (proj.exportedVideoPath != null &&
                  proj.exportedVideoPath!.isNotEmpty &&
                  File(proj.exportedVideoPath!).existsSync())
              ? proj.exportedVideoPath!
              : proj.videoPath;
          final probe = await state.ffmpegService.probeVideo(targetPath);
          if (mounted) {
            setState(() {
              _realProbes[proj.id] = probe;
            });
          }
        }),
      );
    } finally {
      if (mounted) {
        setState(() => _isProbingRealSizes = false);
      }
    }
  }

  String _formatDimsForSelected(List<VideoProject> completedOnly) {
    final chosen =
        completedOnly.where((p) => _selectedIds.contains(p.id)).toList();
    if (chosen.isEmpty) return '';

    int totalBytes = 0;
    final Set<String> dimsSet = {};
    for (final p in chosen) {
      final probe = _realProbes[p.id];
      final w = probe?.width ?? p.width;
      final h = probe?.height ?? p.height;
      if (w > 0 && h > 0) dimsSet.add('$w×$h');
      if (probe != null && probe.fileSizeBytes > 0) {
        totalBytes += probe.fileSizeBytes;
      } else {
        final fp = p.exportedVideoPath ?? p.videoPath;
        try {
          final f = File(fp);
          if (f.existsSync()) totalBytes += f.lengthSync();
        } catch (_) {}
      }
    }

    final dimLabel = dimsSet.isEmpty
        ? ''
        : (dimsSet.length == 1
            ? dimsSet.first
            : '${dimsSet.first} (+${dimsSet.length - 1} ទំហំ)');
    final sizeLabel =
        totalBytes > 0 ? VideoProbeInfo.formatBytes(totalBytes) : '';
    if (dimLabel.isNotEmpty && sizeLabel.isNotEmpty) {
      return 'ទំហំពិត៖ $dimLabel • សរុប $sizeLabel';
    }
    if (dimLabel.isNotEmpty) return 'ទំហំពិត៖ $dimLabel';
    if (sizeLabel.isNotEmpty) return 'ទំហំសរុប៖ $sizeLabel';
    return '';
  }

  Future<void> _mergeSelected() async {
    final state = context.read<AppState>();
    final chosen = state.completedProjectsForMerge
        .where((p) => _selectedIds.contains(p.id))
        .toList();

    try {
      final merged = await state.mergeSelectedCompletedVideos(
        chosen,
        resolutionMode: _resolutionMode,
      );
      if (!mounted) return;
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('បញ្ចូលវីដេអូរួចរាល់៖ ${merged.title}'),
          backgroundColor: AppColors.success,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final errText = e.toString().replaceFirst('Exception: ', '');
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: AppPalette.of(context).cardSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: AppColors.danger.withValues(alpha: 0.5)),
          ),
          title: const Row(
            children: [
              Icon(Icons.error_outline_rounded, color: AppColors.danger),
              SizedBox(width: 8),
              Expanded(child: Text('បញ្ចូលវីដេអូបរាជ័យ (FFmpeg)')),
            ],
          ),
          content: SingleChildScrollView(
            child: SelectableText(
              errText,
              style: const TextStyle(
                fontSize: 12,
                height: 1.45,
                color: Color(0xFFFCA5A5),
              ),
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('យល់ព្រម'),
            ),
          ],
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    // Strictly pull ONLY 100% completed videos!
    final completedOnly = state.completedProjectsForMerge;
    final realSummary = _formatDimsForSelected(completedOnly);

    return SafeArea(
      child: SingleChildScrollView(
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
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(Icons.merge_type_rounded, color: Color(0xFFA78BFA)),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'បញ្ចូលវីដេអូស្វ័យប្រវត្តិ (Auto Merge)',
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w700,
                      color: AppPalette.of(context).textPrimary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'បង្ហាញតែវីដេអូដែលបានបកប្រែ និង Export រួចរាល់ 100% ប៉ុណ្ណោះ',
                    style: TextStyle(fontSize: 12.5, color: AppPalette.of(context).textSecondary),
                  ),
                ),
                if (_isProbingRealSizes)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: 14),

            // Merge Resolution Selector (with real detected width×height & total MB!)
            Text(
              'ទំហំវីដេអូពេលបញ្ចូល (Merge Resolution)',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: AppPalette.of(context).textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            ...MergeResolutionMode.values.map((mode) {
              final selected = _resolutionMode == mode;
              final titleText = mode == MergeResolutionMode.original &&
                      realSummary.isNotEmpty
                  ? 'រក្សាទំហំដើម ($realSummary)'
                  : mode.title;
              return Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: state.isMergingVideos
                      ? null
                      : () => setState(() => _resolutionMode = mode),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: selected
                          ? AppColors.primaryStart.withValues(alpha: 0.14)
                          : AppPalette.of(context).background,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: selected
                            ? AppColors.primaryStart
                            : AppPalette.of(context).border,
                        width: selected ? 1.5 : 1,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          selected
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_off_rounded,
                          size: 19,
                          color: selected
                              ? const Color(0xFFA78BFA)
                              : AppPalette.of(context).textMuted,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                titleText,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  color: AppPalette.of(context).textPrimary,
                                ),
                              ),
                              Text(
                                mode.subtitle,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppPalette.of(context).textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),

            const SizedBox(height: 12),

            if (completedOnly.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: AppPalette.of(context).background,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppPalette.of(context).border),
                ),
                child: Column(
                  children: [
                    Icon(
                      Icons.check_circle_outline_rounded,
                      size: 38,
                      color: AppPalette.of(context).textMuted,
                    ),
                    SizedBox(height: 8),
                    Text(
                      'មិនទាន់មានវីដេអូរួចរាល់ 100% ទេ',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppPalette.of(context).textPrimary,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      'សូមបកប្រែ និង Export វីដេអូយ៉ាងតិច ២ ឱ្យរួចរាល់ 100% ជាមុនសិន។',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: AppPalette.of(context).textSecondary,
                      ),
                    ),
                  ],
                ),
              )
            else ...[
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: completedOnly.length,
                  separatorBuilder: (context, index) => const SizedBox(height: 8),
                  itemBuilder: (_, idx) {
                    final proj = completedOnly[idx];
                    final checked = _selectedIds.contains(proj.id);
                    final probe = _realProbes[proj.id];
                    final realW = probe?.width ?? proj.width;
                    final realH = probe?.height ?? proj.height;
                    final realCodec = probe != null
                        ? (probe.isH264 ? 'H.264' : probe.codec.toUpperCase())
                        : proj.codecBadge;
                    int bytes = probe?.fileSizeBytes ?? 0;
                    if (bytes <= 0) {
                      final fp = proj.exportedVideoPath ?? proj.videoPath;
                      try {
                        final f = File(fp);
                        if (f.existsSync()) bytes = f.lengthSync();
                      } catch (_) {}
                    }
                    final sizeStr =
                        bytes > 0 ? ' • ${VideoProbeInfo.formatBytes(bytes)}' : '';

                    return InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        setState(() {
                          if (checked) {
                            _selectedIds.remove(proj.id);
                          } else {
                            _selectedIds.add(proj.id);
                          }
                        });
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: AppPalette.of(context).background,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: checked
                                ? AppColors.success
                                : AppPalette.of(context).border,
                          ),
                        ),
                        child: Row(
                          children: [
                            Checkbox(
                              value: checked,
                              activeColor: AppColors.success,
                              onChanged: (_) {
                                setState(() {
                                  if (checked) {
                                    _selectedIds.remove(proj.id);
                                  } else {
                                    _selectedIds.add(proj.id);
                                  }
                                });
                              },
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    proj.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'ទំហំពិត $realW×$realH$sizeStr • $realCodec • ${proj.formattedDuration}',
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.success,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (state.isMergingVideos && state.mergeStatusText.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  state.mergeStatusText,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFFC4B5FD),
                  ),
                ),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: state.mergeProgress.clamp(0.03, 1.0),
                    minHeight: 5,
                    backgroundColor: AppPalette.of(context).border,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      AppColors.primaryStart,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              GradientButton(
                height: 50,
                onPressed: state.isMergingVideos || _selectedIds.length < 2
                    ? null
                    : _mergeSelected,
                child: state.isMergingVideos
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.2,
                              color: Colors.white,
                            ),
                          ),
                          SizedBox(width: 10),
                          Text(
                            'កំពុងបញ្ចូលវីដេអូ...',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      )
                    : Text(
                        'បញ្ចូលវីដេអូទាំង ${_selectedIds.length} (Merge MP4)',
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
