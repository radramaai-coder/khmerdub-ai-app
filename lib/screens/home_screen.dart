import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/video_project.dart';
import '../providers/app_state.dart';
import '../theme/app_theme.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _isImporting = false;

  Future<void> _handleImportVideo() async {
    if (_isImporting) return;
    setState(() => _isImporting = true);
    try {
      final state = context.read<AppState>();
      await state.importSingleVideoFromDevice();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('មិនអាចនាំចូលវីដេអូបានទេ៖ $e'),
          backgroundColor: AppColors.danger,
        ),
      );
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _confirmClearAll() async {
    final state = context.read<AppState>();
    if (state.homeRecentProjects.isEmpty) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppPalette.of(context).cardSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: AppPalette.of(context).border),
        ),
        title: const Text('សម្អាតគម្រោងថ្មីៗទាំងអស់?'),
        content: const Text(
          'តើអ្នកពិតជាចង់លុបបញ្ជីគម្រោងថ្មីៗទាំងអស់មែនទេ? ឯកសារវីដេអូដើមលើទូរស័ព្ទនឹងមិនត្រូវបានលុបឡើយ។',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('បោះបង់'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('សម្អាតទាំងអស់'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await state.clearAllProjects();
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final projects = state.homeRecentProjects;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 22),
      children: [
        // Hero Card: Import Video (Primary Gradient + White CTA button, NO demo button)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            gradient: AppColors.primaryGradient,
            borderRadius: BorderRadius.circular(18),
            boxShadow: [
              BoxShadow(
                color: AppColors.primaryStart.withValues(alpha: 0.3),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: const Icon(
                      Icons.video_call_rounded,
                      color: Colors.white,
                      size: 23,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'នាំចូលវីដេអូ (Import Video)',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                            height: 1.3,
                          ),
                        ),
                        SizedBox(height: 1),
                        Text(
                          'បកប្រែ និងបញ្ចូលសំឡេងខ្មែរ AI ស្វ័យប្រវត្តិ (H.265 → H.264)',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFFE0E7FF),
                            height: 1.35,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  onPressed: _isImporting ? null : _handleImportVideo,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: AppColors.primaryEnd,
                    disabledBackgroundColor: Colors.white70,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  icon: _isImporting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: AppColors.primaryEnd,
                          ),
                        )
                      : const Icon(Icons.folder_open_rounded, size: 22),
                  label: Text(
                    _isImporting
                        ? 'កំពុងវិភាគវីដេអូ...'
                        : 'ជ្រើសរើសវីដេអូពីទូរស័ព្ទ',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      height: 1.3,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 24),

        // Recent Projects Header with light-red Clear button
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Text(
                  'គម្រោងថ្មីៗ (Recent Projects)',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: AppPalette.of(context).textPrimary,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: AppPalette.of(context).cardSurface,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: AppPalette.of(context).border),
                  ),
                  child: Text(
                    '${projects.length}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: AppPalette.of(context).textSecondary,
                    ),
                  ),
                ),
              ],
            ),
            if (projects.isNotEmpty)
              TextButton.icon(
                onPressed: _confirmClearAll,
                style: TextButton.styleFrom(
                  backgroundColor: AppColors.danger.withValues(alpha: 0.12),
                  foregroundColor: const Color(0xFFFCA5A5),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(
                      color: AppColors.danger.withValues(alpha: 0.3),
                    ),
                  ),
                ),
                icon: const Icon(Icons.delete_sweep_rounded, size: 16),
                label: const Text(
                  'Clear',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),

        const SizedBox(height: 12),

        if (projects.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 42, horizontal: 20),
            decoration: BoxDecoration(
              color: AppPalette.of(context).cardSurface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppPalette.of(context).border),
            ),
            child: Column(
              children: [
                Icon(
                  Icons.video_library_outlined,
                  size: 46,
                  color: AppPalette.of(context).textMuted,
                ),
                SizedBox(height: 12),
                Text(
                  'មិនទាន់មានគម្រោងវីដេអូនៅឡើយទេ',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppPalette.of(context).textPrimary,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  'ចុច «ជ្រើសរើសវីដេអូពីទូរស័ព្ទ» ខាងលើ ដើម្បីចាប់ផ្តើមបកប្រែ និងបញ្ចូលសំឡេងខ្មែរ។',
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
          ...projects.map(
            (project) => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _RecentProjectCard(
                project: project,
                onTap: () => state.openProjectInEditor(project.id),
                onDelete: () => state.deleteProject(project.id),
              ),
            ),
          ),
      ],
    );
  }
}

class _RecentProjectCard extends StatelessWidget {
  final VideoProject project;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  const _RecentProjectCard({
    required this.project,
    required this.onTap,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final isDone = project.status == ProjectStatus.completed;
    final isFailed = project.status == ProjectStatus.failed;
    final statusColor = isDone
        ? AppColors.success
        : (isFailed ? AppColors.danger : AppColors.warning);

    return Material(
      color: AppPalette.of(context).cardSurface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppPalette.of(context).border),
          ),
          child: Row(
            children: [
              // Video Thumbnail
              ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: SizedBox(
                  width: 82,
                  height: 60,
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
                            Icons.play_circle_outline_rounded,
                            color: AppPalette.of(context).textMuted,
                            size: 28,
                          ),
                        ),
                      Positioned(
                        right: 4,
                        bottom: 4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            project.formattedDuration,
                            style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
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
              // Info + Codec + Status badges
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      project.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppPalette.of(context).textPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        // Codec badge (H.265 -> H.264 / 1080p H.264)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: project.isHevc
                                ? AppColors.primaryStart.withValues(alpha: 0.18)
                                : AppPalette.of(context).background,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                              color: project.isHevc
                                  ? AppColors.primaryStart.withValues(alpha: 0.5)
                                  : AppPalette.of(context).border,
                            ),
                          ),
                          child: Text(
                            project.codecBadge,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: project.isHevc
                                  ? const Color(0xFFC4B5FD)
                                  : AppPalette.of(context).textSecondary,
                            ),
                          ),
                        ),
                        // Status badge (រួចរាល់ 100% / រង់ចាំបកប្រែ)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: statusColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                              color: statusColor.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Text(
                            project.status.khmerLabel,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: statusColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              // Individual Delete Trash Icon
              IconButton(
                tooltip: 'លុបគម្រោង',
                onPressed: onDelete,
                icon: const Icon(
                  Icons.delete_outline_rounded,
                  color: Color(0xFFF87171),
                  size: 21,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
