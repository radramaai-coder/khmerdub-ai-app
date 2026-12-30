import 'dart:io';

enum PipelineStep {
  audioExtract,
  vocalRemoval,
  transcribe,
  genderAi,
  translate,
  tts,
  exportVideo;

  String get shortTag {
    switch (this) {
      case PipelineStep.audioExtract:
        return 'Audio';
      case PipelineStep.vocalRemoval:
        return 'Vocal AI';
      case PipelineStep.transcribe:
        return 'Transcribe';
      case PipelineStep.genderAi:
        return 'Gender AI';
      case PipelineStep.translate:
        return 'Translate';
      case PipelineStep.tts:
        return 'TTS';
      case PipelineStep.exportVideo:
        return 'Export';
    }
  }

  static PipelineStep? fromNameOrNull(String? name) {
    if (name == null || name.isEmpty) return null;
    for (final step in PipelineStep.values) {
      if (step.name == name) return step;
    }
    return null;
  }
}

/// Persisted per-project pipeline checkpoint enabling exact-point resume
/// without ever re-running steps or SRT lines that already succeeded.
class ProjectCheckpoint {
  final String? extractedWavPath;
  final String? noVocalsWavPath;
  final bool transcribeCompleted;
  final bool genderCompleted;
  final bool translateCompleted;
  final List<String> completedTtsSegmentIds;
  final bool exportCompleted;
  final String? gallerySavedPath;
  final PipelineStep? lastFailedStep;
  final String? lastError;

  const ProjectCheckpoint({
    this.extractedWavPath,
    this.noVocalsWavPath,
    this.transcribeCompleted = false,
    this.genderCompleted = false,
    this.translateCompleted = false,
    this.completedTtsSegmentIds = const [],
    this.exportCompleted = false,
    this.gallerySavedPath,
    this.lastFailedStep,
    this.lastError,
  });

  bool get hasValidExtractedWav {
    final path = extractedWavPath;
    if (path == null || path.isEmpty) return false;
    final file = File(path);
    return file.existsSync() && file.lengthSync() > 44;
  }

  bool get hasValidNoVocalsWav {
    final path = noVocalsWavPath;
    if (path == null || path.isEmpty) return false;
    final file = File(path);
    return file.existsSync() && file.lengthSync() > 44;
  }

  ProjectCheckpoint copyWith({
    String? extractedWavPath,
    String? noVocalsWavPath,
    bool clearNoVocalsWavPath = false,
    bool? transcribeCompleted,
    bool? genderCompleted,
    bool? translateCompleted,
    List<String>? completedTtsSegmentIds,
    bool? exportCompleted,
    String? gallerySavedPath,
    PipelineStep? lastFailedStep,
    bool clearLastFailedStep = false,
    String? lastError,
    bool clearLastError = false,
  }) {
    return ProjectCheckpoint(
      extractedWavPath: extractedWavPath ?? this.extractedWavPath,
      noVocalsWavPath: clearNoVocalsWavPath
          ? null
          : (noVocalsWavPath ?? this.noVocalsWavPath),
      transcribeCompleted: transcribeCompleted ?? this.transcribeCompleted,
      genderCompleted: genderCompleted ?? this.genderCompleted,
      translateCompleted: translateCompleted ?? this.translateCompleted,
      completedTtsSegmentIds:
          completedTtsSegmentIds ?? this.completedTtsSegmentIds,
      exportCompleted: exportCompleted ?? this.exportCompleted,
      gallerySavedPath: gallerySavedPath ?? this.gallerySavedPath,
      lastFailedStep:
          clearLastFailedStep ? null : (lastFailedStep ?? this.lastFailedStep),
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }

  Map<String, dynamic> toJson() => {
        'extractedWavPath': extractedWavPath,
        'noVocalsWavPath': noVocalsWavPath,
        'transcribeCompleted': transcribeCompleted,
        'genderCompleted': genderCompleted,
        'translateCompleted': translateCompleted,
        'completedTtsSegmentIds': completedTtsSegmentIds,
        'exportCompleted': exportCompleted,
        'gallerySavedPath': gallerySavedPath,
        'lastFailedStep': lastFailedStep?.name,
        'lastError': lastError,
      };

  factory ProjectCheckpoint.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ProjectCheckpoint();
    final rawIds = json['completedTtsSegmentIds'] as List<dynamic>? ?? const [];
    return ProjectCheckpoint(
      extractedWavPath: json['extractedWavPath'] as String?,
      noVocalsWavPath: json['noVocalsWavPath'] as String?,
      transcribeCompleted: json['transcribeCompleted'] as bool? ?? false,
      genderCompleted: json['genderCompleted'] as bool? ?? false,
      translateCompleted: json['translateCompleted'] as bool? ?? false,
      completedTtsSegmentIds: rawIds.map((e) => e.toString()).toList(),
      exportCompleted: json['exportCompleted'] as bool? ?? false,
      gallerySavedPath: json['gallerySavedPath'] as String?,
      lastFailedStep:
          PipelineStep.fromNameOrNull(json['lastFailedStep'] as String?),
      lastError: json['lastError'] as String?,
    );
  }
}

/// Thrown when the user explicitly taps «បោះបង់ទាំងអស់» (Cancel All).
/// Never retried by [RetryHelper] and never shown as a red error dialog.
class OperationCancelledException implements Exception {
  final String message;
  const OperationCancelledException([this.message = 'បានបោះបង់ដំណើរការ']);

  @override
  String toString() => message;
}

/// Runs any async pipeline step with automatic retry (default: 2 retries = 3 attempts)
/// and a short delay (1.5s, 2.0s) before failing.
class RetryHelper {
  static Future<T> runWithAutoRetry<T>(
    Future<T> Function(int attempt) action, {
    int maxRetries = 2,
    Duration initialDelay = const Duration(milliseconds: 1500),
    bool Function()? isCancelled,
    void Function(int retryNumber, int maxRetries, Object error)? onRetry,
  }) async {
    Object? lastError;
    StackTrace? lastStack;

    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      if (isCancelled?.call() == true) {
        throw const OperationCancelledException();
      }
      try {
        return await action(attempt);
      } catch (e, st) {
        if (e is OperationCancelledException || isCancelled?.call() == true) {
          throw const OperationCancelledException();
        }
        lastError = e;
        lastStack = st;
        if (attempt < maxRetries) {
          final retryNumber = attempt + 1;
          onRetry?.call(retryNumber, maxRetries, e);
          final delayMs = initialDelay.inMilliseconds + (attempt * 500);
          await Future<void>.delayed(Duration(milliseconds: delayMs));
          if (isCancelled?.call() == true) {
            throw const OperationCancelledException();
          }
        }
      }
    }

    if (lastError != null && lastStack != null) {
      Error.throwWithStackTrace(lastError, lastStack);
    }
    throw Exception('Step failed after $maxRetries retries');
  }
}
