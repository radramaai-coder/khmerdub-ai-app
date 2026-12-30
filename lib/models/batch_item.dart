import 'pipeline_checkpoint.dart';

enum BatchStage {
  queued,
  transcribing,
  genderDetection,
  translating,
  synthesizing,
  exporting,
  completed,
  failed,
  cancelled;

  String get khmerLabel {
    switch (this) {
      case BatchStage.queued:
        return 'រង់ចាំបកប្រែ';
      case BatchStage.transcribing:
        return 'កំពុងស្រង់អត្ថបទ...';
      case BatchStage.genderDetection:
        return 'កំពុងវិភាគភេទ [ប្រុស]/[ស្រី]...';
      case BatchStage.translating:
        return 'កំពុងបកប្រែខ្មែរ (Gemini)...';
      case BatchStage.synthesizing:
        return 'កំពុងបង្កើតសំឡេង Edge TTS...';
      case BatchStage.exporting:
        return 'កំពុង Export វីដេអូ...';
      case BatchStage.completed:
        return 'រួចរាល់ 100%';
      case BatchStage.failed:
        return 'មានបញ្ហា';
      case BatchStage.cancelled:
        return 'បានបោះបង់';
    }
  }
}

class BatchQueueItem {
  final String projectId;
  final BatchStage stage;
  final double progress;
  final PipelineStep? failedStep;
  final String? errorMessage;

  const BatchQueueItem({
    required this.projectId,
    this.stage = BatchStage.queued,
    this.progress = 0.0,
    this.failedStep,
    this.errorMessage,
  });

  /// Formats e.g. `ភាគ 03 មានបញ្ហា (TTS)` for red error badge on queue card.
  String failedBadgeLabel(int episodeNumber) {
    final ep = episodeNumber.toString().padLeft(2, '0');
    final stepTag = failedStep?.shortTag ?? 'Error';
    return 'ភាគ $ep មានបញ្ហា ($stepTag)';
  }

  BatchQueueItem copyWith({
    String? projectId,
    BatchStage? stage,
    double? progress,
    PipelineStep? failedStep,
    bool clearFailedStep = false,
    String? errorMessage,
    bool clearError = false,
  }) {
    return BatchQueueItem(
      projectId: projectId ?? this.projectId,
      stage: stage ?? this.stage,
      progress: progress ?? this.progress,
      failedStep: clearFailedStep ? null : (failedStep ?? this.failedStep),
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class LocalModelStatus {
  final String id;
  final String name;
  final String description;
  final bool isInstalled;
  final int sizeBytes;
  final bool isDownloading;
  final double downloadProgress;
  final String? localPath;
  final bool builtInFallbackReady;

  const LocalModelStatus({
    required this.id,
    required this.name,
    required this.description,
    this.isInstalled = false,
    this.sizeBytes = 0,
    this.isDownloading = false,
    this.downloadProgress = 0.0,
    this.localPath,
    this.builtInFallbackReady = false,
  });

  String get formattedSize {
    if (sizeBytes <= 0) return builtInFallbackReady ? 'Built-in DSP' : '0 MB';
    final mb = sizeBytes / (1024 * 1024);
    if (mb >= 1) return '${mb.toStringAsFixed(1)} MB';
    final kb = sizeBytes / 1024;
    return '${kb.toStringAsFixed(0)} KB';
  }

  LocalModelStatus copyWith({
    bool? isInstalled,
    int? sizeBytes,
    bool? isDownloading,
    double? downloadProgress,
    String? localPath,
    bool clearLocalPath = false,
  }) {
    return LocalModelStatus(
      id: id,
      name: name,
      description: description,
      isInstalled: isInstalled ?? this.isInstalled,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      isDownloading: isDownloading ?? this.isDownloading,
      downloadProgress: downloadProgress ?? this.downloadProgress,
      localPath: clearLocalPath ? null : (localPath ?? this.localPath),
      builtInFallbackReady: builtInFallbackReady,
    );
  }
}
