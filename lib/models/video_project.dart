import 'pipeline_checkpoint.dart';
import 'srt_segment.dart';

enum ProjectStatus {
  pending,
  processing,
  completed,
  failed;

  String get khmerLabel {
    switch (this) {
      case ProjectStatus.pending:
        return 'រង់ចាំបកប្រែ';
      case ProjectStatus.processing:
        return 'កំពុងដំណើរការ...';
      case ProjectStatus.completed:
        return 'រួចរាល់ 100%';
      case ProjectStatus.failed:
        return 'មានបញ្ហា';
    }
  }
}

enum MergeResolutionMode {
  original,
  hd1080,
  hd720;

  String get title {
    switch (this) {
      case MergeResolutionMode.original:
        return 'រក្សាទំហំដើម (Original Resolution)';
      case MergeResolutionMode.hd1080:
        return '1080p Full HD (1920×1080)';
      case MergeResolutionMode.hd720:
        return '720p HD (1280×720)';
    }
  }

  String get subtitle {
    switch (this) {
      case MergeResolutionMode.original:
        return 'រក្សាទំហំដើមមិន Resize (បើ H.264 ដូចគ្នាប្រើ -c copy លឿនភ្លាមៗ • បើ H.265 បម្លែង H.264 ultrafast)';
      case MergeResolutionMode.hd1080:
        return 'បញ្ចូលជា 1080p H.264 (ultrafast)';
      case MergeResolutionMode.hd720:
        return 'បញ្ចូលជា 720p H.264 (ultrafast)';
    }
  }
}

enum ExportFormat {
  hd1080,
  hd720,
  original,
  srtOnly;

  String get title {
    switch (this) {
      case ExportFormat.hd1080:
        return '1080p H.264 (Full HD)';
      case ExportFormat.hd720:
        return '720p H.264 (HD)';
      case ExportFormat.original:
        return 'រក្សាទំហំដើម (Original Resolution)';
      case ExportFormat.srtOnly:
        return 'Export SRT';
    }
  }

  String get shortLabel {
    switch (this) {
      case ExportFormat.hd1080:
        return '1080p H.264';
      case ExportFormat.hd720:
        return '720p H.264';
      case ExportFormat.original:
        return 'រក្សាទំហំដើម (Original Resolution)';
      case ExportFormat.srtOnly:
        return 'Export SRT';
    }
  }

  String get subtitle {
    switch (this) {
      case ExportFormat.hd1080:
        return 'ច្បាស់កម្រិតខ្ពស់ 1080p • ត្រូវគ្នាគ្រប់ទូរស័ព្ទ (libx264 ultrafast)';
      case ExportFormat.hd720:
        return 'ទំហំតូច នាំចេញលឿន 720p • H.264 (libx264 ultrafast)';
      case ExportFormat.original:
        return 'រក្សាទំហំ width×height និងសមាមាត្រដើម (គ្មាន Resize • បើ H.265 បម្លែងជា H.264 ultrafast)';
      case ExportFormat.srtOnly:
        return 'រក្សាទុកតែឯកសារអក្សររត់ខ្មែរ (.srt)';
    }
  }
}

/// How original video audio is handled when mixing Khmer Edge TTS dubbing.
enum OriginalAudioMode {
  /// Remove only spoken vocals & keep BGM + SFX (`no_vocals.wav` + `amix=normalize=0` + `alimiter`).
  removeVocalsOnly,

  /// Mute original audio 100% — output pure Khmer dubbed voice only.
  muteAll,

  /// Mute original audio to 0% strictly during dialogue, then restore 100% original audio outside speech.
  muteSpeechKeep100Bg,

  /// Duck original audio down to 20% while Khmer characters speak.
  ducking20;

  String get title {
    switch (this) {
      case OriginalAudioMode.removeVocalsOnly:
        return 'លុបតែសំឡេងនិយាយ (ទុក BGM & SFX)';
      case OriginalAudioMode.muteAll:
        return 'បិទសំឡេងដើមទាំងស្រុង (Mute All)';
      case OriginalAudioMode.muteSpeechKeep100Bg:
        return 'បិទ 0% ពេលនិយាយ • ទុកដើម 100%';
      case OriginalAudioMode.ducking20:
        return 'រក្សាសំឡេងដើមតិចៗ (Ducking 20%)';
    }
  }

  String get shortLabel {
    switch (this) {
      case OriginalAudioMode.removeVocalsOnly:
        return 'ទុក BGM & SFX';
      case OriginalAudioMode.muteAll:
        return 'Mute All';
      case OriginalAudioMode.muteSpeechKeep100Bg:
        return '0% និយាយ / 100% ដើម';
      case OriginalAudioMode.ducking20:
        return 'Ducking 20%';
    }
  }

  String get subtitle {
    switch (this) {
      case OriginalAudioMode.removeVocalsOnly:
        return 'លាយ no_vocals.wav ជាមួយ Edge TTS (amix=normalize=0 + alimiter)';
      case OriginalAudioMode.muteAll:
        return 'ទុកតែសំឡេងខ្មែរសុទ្ធ គ្មានសំឡេងដើម';
      case OriginalAudioMode.muteSpeechKeep100Bg:
        return 'ពេលតួអង្គនិយាយបិទដល់ 0% • ហួសកន្លែងនិយាយមកដើមវិញ 100%';
      case OriginalAudioMode.ducking20:
        return 'បន្ថយសំឡេងដើមមក 20% ពេលតួអង្គខ្មែរនិយាយ';
    }
  }
}

class VideoProject {
  static final RegExp _naturalTokenRegex = RegExp(r'\d+|\D+');

  /// Natural A–Z alphanumeric comparator so episode filenames sort cleanly:
  /// `EP001`..`EP100`, `EP01`..`EP10`, `01`..`10`, `1`..`10` (instead of `10` before `2`).
  static int compareNaturalAz(String a, String b) {
    final tokensA = _naturalTokenRegex.allMatches(a).map((m) => m.group(0)!).toList();
    final tokensB = _naturalTokenRegex.allMatches(b).map((m) => m.group(0)!).toList();
    final minLen = tokensA.length < tokensB.length ? tokensA.length : tokensB.length;

    for (int i = 0; i < minLen; i++) {
      final ta = tokensA[i];
      final tb = tokensB[i];
      final numA = BigInt.tryParse(ta);
      final numB = BigInt.tryParse(tb);
      if (numA != null && numB != null) {
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
        if (ta.length != tb.length) return ta.length.compareTo(tb.length);
      } else {
        final cmp = ta.toLowerCase().compareTo(tb.toLowerCase());
        if (cmp != 0) return cmp;
      }
    }
    return tokensA.length.compareTo(tokensB.length);
  }

  final String id;
  final String title;
  final String videoPath;
  final String? thumbnailPath;
  final String? previewVideoPath;
  final bool? previewRemovedOriginalVoice;
  final String? exportedVideoPath;
  final String? exportedSrtPath;
  final String sourceCodec;
  final int width;
  final int height;
  final int durationMs;
  final ProjectStatus status;
  final double progress;
  final String? statusMessage;
  final List<SrtSegment> segments;
  final bool removeOriginalVoice;
  final OriginalAudioMode originalAudioMode;
  final OriginalAudioMode? previewAudioMode;
  final bool isBatchOnly;
  final ProjectCheckpoint checkpoint;
  final int lastVideoPositionMs;
  final DateTime createdAt;
  final DateTime updatedAt;

  const VideoProject({
    required this.id,
    required this.title,
    required this.videoPath,
    this.thumbnailPath,
    this.previewVideoPath,
    this.previewRemovedOriginalVoice,
    this.exportedVideoPath,
    this.exportedSrtPath,
    this.sourceCodec = 'h264',
    this.width = 1920,
    this.height = 1080,
    this.durationMs = 0,
    this.status = ProjectStatus.pending,
    this.progress = 0.0,
    this.statusMessage,
    this.segments = const [],
    this.removeOriginalVoice = true,
    this.originalAudioMode = OriginalAudioMode.removeVocalsOnly,
    this.previewAudioMode,
    this.isBatchOnly = false,
    this.checkpoint = const ProjectCheckpoint(),
    this.lastVideoPositionMs = 0,
    required this.createdAt,
    required this.updatedAt,
  });

  /// True when the original video uses HEVC / H.265 and must be transcoded to H.264.
  bool get isHevc {
    final c = sourceCodec.toLowerCase();
    return c.contains('hevc') ||
        c.contains('h265') ||
        c.contains('265') ||
        c.contains('hev1') ||
        c.contains('hvc1');
  }

  bool get isCompleted => status == ProjectStatus.completed;

  bool get hasTranslatedSegments =>
      segments.isNotEmpty &&
      segments.any((s) => s.khmerText.trim().isNotEmpty);

  bool get hasGeneratedVoices =>
      segments.isNotEmpty &&
      segments.any((s) => s.ttsAudioPath != null && s.ttsAudioPath!.isNotEmpty);

  String get resolutionTag {
    final maxDim = width > height ? height : width;
    if (maxDim >= 2160) return '4K';
    if (maxDim >= 1080) return '1080p';
    if (maxDim >= 720) return '720p';
    if (maxDim > 0) return '${maxDim}p';
    return 'HD';
  }

  String get codecBadge {
    if (isHevc) {
      return 'H.265 -> H.264';
    }
    final normalized = sourceCodec.toLowerCase();
    if (normalized.contains('264') || normalized.contains('avc')) {
      return '$resolutionTag H.264';
    }
    return '$resolutionTag ${sourceCodec.toUpperCase()}';
  }

  String get formattedDuration {
    if (durationMs <= 0) return '00:00';
    final totalSeconds = durationMs ~/ 1000;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:'
          '${minutes.toString().padLeft(2, '0')}:'
          '${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  VideoProject copyWith({
    String? id,
    String? title,
    String? videoPath,
    String? thumbnailPath,
    String? previewVideoPath,
    bool? previewRemovedOriginalVoice,
    OriginalAudioMode? previewAudioMode,
    bool clearPreviewVideoPath = false,
    String? exportedVideoPath,
    String? exportedSrtPath,
    String? sourceCodec,
    int? width,
    int? height,
    int? durationMs,
    ProjectStatus? status,
    double? progress,
    String? statusMessage,
    bool clearStatusMessage = false,
    List<SrtSegment>? segments,
    bool? removeOriginalVoice,
    OriginalAudioMode? originalAudioMode,
    bool? isBatchOnly,
    ProjectCheckpoint? checkpoint,
    int? lastVideoPositionMs,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    final nextMode = originalAudioMode ??
        (removeOriginalVoice != null
            ? (removeOriginalVoice
                ? OriginalAudioMode.removeVocalsOnly
                : OriginalAudioMode.ducking20)
            : this.originalAudioMode);
    final nextRemoveFlag = removeOriginalVoice ??
        (originalAudioMode != null
            ? originalAudioMode != OriginalAudioMode.ducking20
            : this.removeOriginalVoice);
    return VideoProject(
      id: id ?? this.id,
      title: title ?? this.title,
      videoPath: videoPath ?? this.videoPath,
      thumbnailPath: thumbnailPath ?? this.thumbnailPath,
      previewVideoPath: clearPreviewVideoPath
          ? null
          : (previewVideoPath ?? this.previewVideoPath),
      previewRemovedOriginalVoice: clearPreviewVideoPath
          ? null
          : (previewRemovedOriginalVoice ?? this.previewRemovedOriginalVoice),
      previewAudioMode: clearPreviewVideoPath
          ? null
          : (previewAudioMode ?? this.previewAudioMode),
      exportedVideoPath: exportedVideoPath ?? this.exportedVideoPath,
      exportedSrtPath: exportedSrtPath ?? this.exportedSrtPath,
      sourceCodec: sourceCodec ?? this.sourceCodec,
      width: width ?? this.width,
      height: height ?? this.height,
      durationMs: durationMs ?? this.durationMs,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      statusMessage:
          clearStatusMessage ? null : (statusMessage ?? this.statusMessage),
      segments: segments ?? this.segments,
      removeOriginalVoice: nextRemoveFlag,
      originalAudioMode: nextMode,
      isBatchOnly: isBatchOnly ?? this.isBatchOnly,
      checkpoint: checkpoint ?? this.checkpoint,
      lastVideoPositionMs: lastVideoPositionMs ?? this.lastVideoPositionMs,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'videoPath': videoPath,
        'thumbnailPath': thumbnailPath,
        'previewVideoPath': previewVideoPath,
        'previewRemovedOriginalVoice': previewRemovedOriginalVoice,
        'previewAudioMode': previewAudioMode?.name,
        'exportedVideoPath': exportedVideoPath,
        'exportedSrtPath': exportedSrtPath,
        'sourceCodec': sourceCodec,
        'width': width,
        'height': height,
        'durationMs': durationMs,
        'status': status.name,
        'progress': progress,
        'statusMessage': statusMessage,
        'segments': segments.map((s) => s.toJson()).toList(),
        'removeOriginalVoice': removeOriginalVoice,
        'originalAudioMode': originalAudioMode.name,
        'isBatchOnly': isBatchOnly,
        'checkpoint': checkpoint.toJson(),
        'lastVideoPositionMs': lastVideoPositionMs,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory VideoProject.fromJson(Map<String, dynamic> json) {
    final statusStr = json['status'] as String? ?? 'pending';
    final status = ProjectStatus.values.firstWhere(
      (e) => e.name == statusStr,
      orElse: () => ProjectStatus.pending,
    );
    final rawSegments = json['segments'] as List<dynamic>? ?? const [];
    final rawCheckpoint = json['checkpoint'];
    final legacyRemove = json['removeOriginalVoice'] as bool? ?? true;
    final modeStr = json['originalAudioMode'] as String?;
    final mode = modeStr != null
        ? OriginalAudioMode.values.firstWhere(
            (e) => e.name == modeStr,
            orElse: () => legacyRemove
                ? OriginalAudioMode.removeVocalsOnly
                : OriginalAudioMode.ducking20,
          )
        : (legacyRemove
            ? OriginalAudioMode.removeVocalsOnly
            : OriginalAudioMode.ducking20);
    final previewModeStr = json['previewAudioMode'] as String?;
    final previewMode = previewModeStr != null
        ? OriginalAudioMode.values.firstWhere(
            (e) => e.name == previewModeStr,
            orElse: () => OriginalAudioMode.removeVocalsOnly,
          )
        : null;
    return VideoProject(
      id: json['id'] as String? ?? '',
      title: json['title'] as String? ?? 'Untitled Video',
      videoPath: json['videoPath'] as String? ?? '',
      thumbnailPath: json['thumbnailPath'] as String?,
      previewVideoPath: json['previewVideoPath'] as String?,
      previewRemovedOriginalVoice:
          json['previewRemovedOriginalVoice'] as bool?,
      previewAudioMode: previewMode,
      exportedVideoPath: json['exportedVideoPath'] as String?,
      exportedSrtPath: json['exportedSrtPath'] as String?,
      sourceCodec: json['sourceCodec'] as String? ?? 'h264',
      width: (json['width'] as num?)?.toInt() ?? 1920,
      height: (json['height'] as num?)?.toInt() ?? 1080,
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      status: status,
      progress: (json['progress'] as num?)?.toDouble() ?? 0.0,
      statusMessage: json['statusMessage'] as String?,
      segments: rawSegments
          .map((e) => SrtSegment.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      removeOriginalVoice: legacyRemove,
      originalAudioMode: mode,
      isBatchOnly: json['isBatchOnly'] as bool? ?? false,
      checkpoint: rawCheckpoint is Map
          ? ProjectCheckpoint.fromJson(Map<String, dynamic>.from(rawCheckpoint))
          : const ProjectCheckpoint(),
      lastVideoPositionMs: (json['lastVideoPositionMs'] as num?)?.toInt() ?? 0,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}
