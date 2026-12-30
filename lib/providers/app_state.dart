import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_kit.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';
import '../models/batch_item.dart';
import '../models/gemini_key.dart';
import '../models/pipeline_checkpoint.dart';
import '../models/srt_segment.dart';
import '../models/video_project.dart';
import '../services/background_task_service.dart';
import '../services/edge_tts_service.dart';
import '../services/ffmpeg_service.dart';
import '../services/gallery_service.dart';
import '../services/gemini_service.dart';
import '../services/gender_ai_service.dart';
import '../services/sherpa_onnx_service.dart';
import '../services/srt_segmenter.dart';
import '../services/storage_cleanup_service.dart';
import '../services/vocal_remover_service.dart';

class PipelineStepException implements Exception {
  final PipelineStep step;
  final String message;

  const PipelineStepException(this.step, this.message);

  @override
  String toString() => message;
}

class AppState extends ChangeNotifier {
  static const String _prefsProjectsKey = 'khmerdub_projects_v1';
  static const String _prefsSettingsKey = 'khmerdub_settings_v1';

  final FfmpegService ffmpegService;
  final GeminiService geminiService;
  final GenderAiService genderAiService;
  final SherpaOnnxService sherpaOnnxService;
  final EdgeTtsService edgeTtsService;
  final BackgroundTaskService backgroundTaskService;
  final GalleryService galleryService;
  final StorageCleanupService storageCleanupService;
  final AudioPlayer _segmentAudioPlayer = AudioPlayer();

  AppState({
    FfmpegService? ffmpegService,
    GeminiService? geminiService,
    GenderAiService? genderAiService,
    SherpaOnnxService? sherpaOnnxService,
    EdgeTtsService? edgeTtsService,
    BackgroundTaskService? backgroundTaskService,
    GalleryService? galleryService,
    StorageCleanupService? storageCleanupService,
  })  : ffmpegService = ffmpegService ?? FfmpegService(),
        geminiService = geminiService ?? GeminiService(),
        genderAiService = genderAiService ?? GenderAiService(),
        sherpaOnnxService = sherpaOnnxService ?? SherpaOnnxService(),
        edgeTtsService = edgeTtsService ?? EdgeTtsService(),
        backgroundTaskService =
            backgroundTaskService ?? BackgroundTaskService(),
        galleryService = galleryService ?? GalleryService(),
        storageCleanupService =
            storageCleanupService ?? StorageCleanupService() {
    _segmentAudioPlayer.onPlayerComplete.listen((_) {
      _playingSegmentId = null;
      notifyListeners();
    });
  }

  // Navigation (0: Home, 1: Batch, 2: Editor, 3: Settings)
  int _currentTabIndex = 0;
  int get currentTabIndex => _currentTabIndex;

  // Data
  List<VideoProject> _projects = [];
  List<VideoProject> get projects => List.unmodifiable(_projects);

  /// Projects shown on the Home "គម្រោងថ្មីៗ (Recent Projects)" tab:
  /// includes single-imported videos and final merged videos, excluding
  /// individual Batch-only episodes until they are merged.
  List<VideoProject> get homeRecentProjects =>
      List.unmodifiable(_projects.where((p) => !p.isBatchOnly));

  String? _activeProjectId;
  VideoProject? get activeProject {
    if (_activeProjectId == null) {
      return _projects.isNotEmpty ? _projects.first : null;
    }
    try {
      return _projects.firstWhere((p) => p.id == _activeProjectId);
    } catch (_) {
      return _projects.isNotEmpty ? _projects.first : null;
    }
  }

  AppSettings _settings = const AppSettings();
  AppSettings get settings => _settings;

  // Editor state
  bool _isTranslatingPipeline = false;
  bool get isTranslatingPipeline => _isTranslatingPipeline;

  bool _isGeneratingVoices = false;
  bool get isGeneratingVoices => _isGeneratingVoices;

  bool _isExportingVideo = false;
  bool get isExportingVideo => _isExportingVideo;

  bool _editorCancelRequested = false;

  String _editorStatusText = '';
  String get editorStatusText => _editorStatusText;

  String? _editorErrorMessage;
  String? get editorErrorMessage => _editorErrorMessage;

  double _editorProgress = 0.0;
  double get editorProgress => _editorProgress;

  String? _playingSegmentId;
  String? get playingSegmentId => _playingSegmentId;

  // Batch Auto-Dub state
  final List<BatchQueueItem> _batchQueue = [];
  List<BatchQueueItem> get batchQueue => List.unmodifiable(_batchQueue);

  bool _isBatchRunning = false;
  bool get isBatchRunning => _isBatchRunning;

  bool _isBatchPaused = false;
  bool get isBatchPaused => _isBatchPaused;

  bool _batchCancelRequested = false;

  double _batchOverallProgress = 0.0;
  double get batchOverallProgress => _batchOverallProgress;

  String _batchStatusMessage = '';
  String get batchStatusMessage => _batchStatusMessage;

  // Batch Selection mode
  bool _isBatchSelectMode = false;
  bool get isBatchSelectMode => _isBatchSelectMode;

  final Set<String> _selectedBatchProjectIds = {};
  Set<String> get selectedBatchProjectIds =>
      Set.unmodifiable(_selectedBatchProjectIds);

  bool get areAllBatchItemsSelected =>
      _batchQueue.isNotEmpty &&
      _selectedBatchProjectIds.length == _batchQueue.length;

  /// Returns all failed episodes in the Batch queue with their 1-based episode number.
  List<({int episodeNumber, BatchQueueItem item})> get failedBatchEpisodes {
    final result = <({int episodeNumber, BatchQueueItem item})>[];
    for (int i = 0; i < _batchQueue.length; i++) {
      if (_batchQueue[i].stage == BatchStage.failed) {
        result.add((episodeNumber: i + 1, item: _batchQueue[i]));
      }
    }
    return result;
  }

  bool _isMergingVideos = false;
  bool get isMergingVideos => _isMergingVideos;

  double _mergeProgress = 0.0;
  double get mergeProgress => _mergeProgress;

  String _mergeStatusText = '';
  String get mergeStatusText => _mergeStatusText;

  void clearEditorError() {
    _editorErrorMessage = null;
    notifyListeners();
  }

  final VocalRemoverService vocalRemoverService = VocalRemoverService();

  // Local AI Models state
  List<LocalModelStatus> _localModels = const [
    LocalModelStatus(
      id: 'sherpa_onnx',
      name: 'Sherpa-ONNX ASR (Offline)',
      description: 'ម៉ូដែលស្រង់សំឡេង Offline លើ arm64-v8a (Whisper INT8 / SenseVoice)',
      builtInFallbackReady: false,
    ),
    LocalModelStatus(
      id: 'gender_ai',
      name: 'Gender AI ([ប្រុស]/[ស្រី])',
      description: 'ម៉ូដែលវិភាគភេទអ្នកនិយាយ Offline ដោយ YIN Pitch + Formant & ONNX',
      isInstalled: true,
      builtInFallbackReady: true,
    ),
    LocalModelStatus(
      id: 'vocal_remover',
      name: 'Vocal Remover Model (BGM & SFX)',
      description: 'បំបែក no_vocals.wav (ONNX / Fast FFmpeg pan=stereo|c0=c0-0.8*c1|c1=c1-0.8*c0)',
      isInstalled: true,
      builtInFallbackReady: true,
    ),
  ];
  List<LocalModelStatus> get localModels => List.unmodifiable(_localModels);

  bool get isOfflineAiReady => true;
  String get offlineHeaderStatusLabel => 'Offline AI ត្រៀមរួច';

  int _ttsCacheBytes = 0;
  int get ttsCacheBytes => _ttsCacheBytes;

  StorageUsageReport _storageUsage = const StorageUsageReport();
  StorageUsageReport get storageUsage => _storageUsage;

  bool _isCleaningStorage = false;
  bool get isCleaningStorage => _isCleaningStorage;

  bool _initialized = false;
  bool get initialized => _initialized;

  Future<void> initialize() async {
    if (_initialized) return;
    await backgroundTaskService.initialize();
    final prefs = await SharedPreferences.getInstance();

    final settingsRaw = prefs.getString(_prefsSettingsKey);
    if (settingsRaw != null && settingsRaw.isNotEmpty) {
      try {
        _settings = AppSettings.fromJson(
          jsonDecode(settingsRaw) as Map<String, dynamic>,
        );
      } catch (_) {}
    }

    final projectsRaw = prefs.getString(_prefsProjectsKey);
    if (projectsRaw != null && projectsRaw.isNotEmpty) {
      try {
        final list = jsonDecode(projectsRaw) as List<dynamic>;
        _projects = list
            .whereType<Map>()
            .map((e) => VideoProject.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      } catch (_) {}
    }

    // Auto-refresh any exhausted Gemini keys whose cooldown elapsed (or stale inUse)
    final now = DateTime.now();
    bool keysChanged = false;
    final refreshedKeys = [
      for (final k in _settings.geminiKeys)
        if (k.status == ApiKeyStatus.inUse || k.isCooldownElapsed(now))
          () {
            keysChanged = true;
            return k.copyWith(
              status: ApiKeyStatus.active,
              clearError: true,
              clearExhaustedAt: true,
            );
          }()
        else
          k,
    ];
    if (keysChanged) {
      _settings = _settings.copyWith(geminiKeys: refreshedKeys);
      unawaited(_persistSettings());
    }

    _initialized = true;
    notifyListeners();
    unawaited(refreshLocalModelStatuses());
    unawaited(refreshTtsCacheSize());
    unawaited(refreshStorageUsage());
  }

  /// Updates subtitle/color/blur studio settings and persists them across restarts/updates.
  void updateVideoOverlay(VideoOverlaySettings overlay) {
    _settings = _settings.copyWith(videoOverlay: overlay);
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Resets subtitle, video color grading, and blur bar settings back to defaults.
  void resetVideoOverlay() {
    updateVideoOverlay(const VideoOverlaySettings());
  }

  void setTab(int index) {
    if (index < 0 || index > 3) return;
    _currentTabIndex = index;
    notifyListeners();
    if (index == 3) {
      unawaited(refreshStorageUsage());
      unawaited(refreshTtsCacheSize());
    }
  }

  Future<void> _persistProjects() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsProjectsKey,
      jsonEncode(_projects.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> _persistSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsSettingsKey, jsonEncode(_settings.toJson()));
  }

  // ---------------------------------------------------------------------------
  // HOME & PROJECT MANAGEMENT
  // ---------------------------------------------------------------------------

  Future<VideoProject?> importSingleVideoFromDevice() async {
    final picked = await FilePicker.pickFile(
      dialogTitle: 'ជ្រើសរើសវីដេអូពីទូរស័ព្ទ',
      type: FileType.video,
    );
    if (picked == null || picked.path == null || picked.path!.isEmpty) {
      return null;
    }

    final project = await _createProjectFromVideoPath(picked.path!);
    _projects.insert(0, project);
    _activeProjectId = project.id;
    _currentTabIndex = 2; // Auto-navigate to Editor / Video Preview
    notifyListeners();
    await _persistProjects();
    return project;
  }

  Future<VideoProject> _createProjectFromVideoPath(
    String path, {
    bool isBatchOnly = false,
  }) async {
    final now = DateTime.now();
    final id = 'proj_${now.microsecondsSinceEpoch}';
    final fileName = p.basename(path);

    final probe = await ffmpegService.probeVideo(path);
    final thumb = await ffmpegService.extractThumbnail(path, id);

    return VideoProject(
      id: id,
      title: fileName,
      videoPath: path,
      thumbnailPath: thumb,
      sourceCodec: probe.codec,
      width: probe.width,
      height: probe.height,
      durationMs: probe.durationMs,
      status: ProjectStatus.pending,
      removeOriginalVoice: _settings.removeOriginalVoiceOnExport,
      isBatchOnly: isBatchOnly,
      createdAt: now,
      updatedAt: now,
    );
  }

  void openProjectInEditor(String projectId) {
    _activeProjectId = projectId;
    _currentTabIndex = 2;
    notifyListeners();
  }

  /// Persists the player's current timestamp so returning to foreground restores position.
  void updateActiveProjectVideoPosition(int positionMs) {
    final proj = activeProject;
    if (proj == null) return;
    if ((proj.lastVideoPositionMs - positionMs).abs() < 1500) return;
    final idx = _projects.indexWhere((p) => p.id == proj.id);
    if (idx >= 0) {
      _projects[idx] = proj.copyWith(lastVideoPositionMs: positionMs);
      unawaited(_persistProjects());
    }
  }

  Future<void> deleteProject(String projectId) async {
    _projects.removeWhere((p) => p.id == projectId);
    _batchQueue.removeWhere((q) => q.projectId == projectId);
    _selectedBatchProjectIds.remove(projectId);
    if (_activeProjectId == projectId) {
      _activeProjectId = _projects.isNotEmpty ? _projects.first.id : null;
    }
    notifyListeners();
    await _persistProjects();
  }

  Future<void> clearAllProjects() async {
    final removedIds =
        _projects.where((p) => !p.isBatchOnly).map((p) => p.id).toSet();
    _projects.removeWhere((p) => !p.isBatchOnly);
    if (_activeProjectId != null && removedIds.contains(_activeProjectId)) {
      _activeProjectId = _projects.isNotEmpty ? _projects.first.id : null;
    }
    notifyListeners();
    await _persistProjects();
  }

  VideoProject? findProjectById(String id) {
    try {
      return _projects.firstWhere((p) => p.id == id);
    } catch (_) {
      return null;
    }
  }

  void _replaceProject(VideoProject updated) {
    final idx = _projects.indexWhere((p) => p.id == updated.id);
    if (idx >= 0) {
      _projects[idx] = updated;
    } else {
      _projects.insert(0, updated);
    }
    notifyListeners();
    unawaited(_persistProjects());
  }

  // ---------------------------------------------------------------------------
  // EDITOR WORKFLOW (Foreground Service + 2x Auto-Retry + Exact Checkpoint Resume)
  // ---------------------------------------------------------------------------

  void toggleActiveProjectRemoveOriginalVoice(bool value) {
    setActiveProjectOriginalAudioMode(
      value ? OriginalAudioMode.removeVocalsOnly : OriginalAudioMode.ducking20,
    );
  }

  /// Switches the active project between the 3 explicit original-audio modes:
  /// 1. `removeVocalsOnly` — លុបតែសំឡេងនិយាយ (ទុក BGM & SFX)
  /// 2. `muteAll` — បិទសំឡេងដើមទាំងស្រុង (Mute All)
  /// 3. `ducking20` — រក្សាសំឡេងដើមតិចៗ (Ducking 20%)
  void setActiveProjectOriginalAudioMode(OriginalAudioMode mode) {
    final proj = activeProject;
    if (proj == null) return;
    final updated = proj.copyWith(
      originalAudioMode: mode,
      clearPreviewVideoPath: true,
    );
    _replaceProject(updated);
    if (updated.hasGeneratedVoices && !_isGeneratingVoices && !_isExportingVideo) {
      unawaited(_rebuildPreviewVideoQuietly(updated));
    }
  }

  /// Ensures `no_vocals.wav` exists in checkpoint cache (running AI Isolate or
  /// Fast FFmpeg fallback with 2x auto-retry & instant cancel support).
  Future<VideoProject> _ensureNoVocalsWavCheckpoint(
    VideoProject project, {
    bool Function()? isCancelled,
    void Function(double progress, String status)? onProgress,
  }) async {
    if (project.originalAudioMode != OriginalAudioMode.removeVocalsOnly) {
      return project;
    }
    if (project.checkpoint.hasValidNoVocalsWav) {
      return project;
    }

    final probe = await ffmpegService.probeVideo(project.videoPath);
    if (!probe.hasAudio) return project;

    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • UVR-MDX-NET-Inst_HQ_3.onnx',
      text: 'កំពុងបំបែកភ្លេង & លុបសំឡេងនិយាយដើម...',
    );
    try {
      final result = await RetryHelper.runWithAutoRetry(
        (_) => vocalRemoverService.separateVocalsToNoVocalsWav(
          videoPath: project.videoPath,
          audioChannels: probe.audioChannels,
          durationMs: probe.durationMs,
          isCancelled: isCancelled,
          onProgress: (p, status) {
            onProgress?.call(p, status);
            unawaited(
              backgroundTaskService.updateJob(
                title: 'KhmerDub AI • Vocal Remover ${(p * 100).round()}%',
                text: status,
              ),
            );
          },
        ),
        isCancelled: isCancelled,
        onRetry: (n, max, _) => onProgress?.call(
          0.15,
          'កំពុង Refresh Vocal Remover ($n/$max)...',
        ),
      );
      final updated = project.copyWith(
        checkpoint: project.checkpoint.copyWith(
          noVocalsWavPath: result.noVocalsWavPath,
          clearLastFailedStep: true,
          clearLastError: true,
        ),
      );
      _replaceProject(updated);
      return updated;
    } on OperationCancelledException {
      rethrow;
    } catch (e) {
      final msg = e.toString().replaceFirst('Exception: ', '');
      _replaceProject(
        project.copyWith(
          checkpoint: project.checkpoint.copyWith(
            lastFailedStep: PipelineStep.vocalRemoval,
            lastError: msg,
          ),
        ),
      );
      throw PipelineStepException(PipelineStep.vocalRemoval, msg);
    } finally {
      await backgroundTaskService.endJob();
    }
  }

  /// Updates the adjustable background music/ambient volume (`0.0–1.0`),
  /// persists it in settings, and refreshes Preview MP4 when voices exist.
  void setBackgroundAudioVolume(double value, {bool rebuildPreview = false}) {
    final clamped = value.clamp(0.0, 1.0);
    _settings = _settings.copyWith(backgroundAudioVolume: clamped);
    notifyListeners();
    unawaited(_persistSettings());
    if (rebuildPreview) {
      final proj = activeProject;
      if (proj != null &&
          proj.hasGeneratedVoices &&
          !_isGeneratingVoices &&
          !_isExportingVideo) {
        final cleared = proj.copyWith(clearPreviewVideoPath: true);
        _replaceProject(cleared);
        unawaited(_rebuildPreviewVideoQuietly(cleared));
      }
    }
  }

  Future<void> _rebuildPreviewVideoQuietly(VideoProject proj) async {
    try {
      var working = proj;
      if (working.originalAudioMode == OriginalAudioMode.removeVocalsOnly &&
          !working.checkpoint.hasValidNoVocalsWav) {
        try {
          working = await _ensureNoVocalsWavCheckpoint(working);
        } catch (_) {}
      }
      final previewPath = await ffmpegService.buildDubbedPreviewVideo(
        project: working,
        removeOriginalVoice: working.removeOriginalVoice,
        keepBackgroundMusic: !working.removeOriginalVoice,
        alignSpeechSpeedPreservePitch: _settings.alignSpeechSpeedPreservePitch,
        audioMode: working.originalAudioMode,
        noVocalsWavPath: working.checkpoint.noVocalsWavPath,
        backgroundAudioVolume: _settings.backgroundAudioVolume,
        speechRestoreDelayMs: _settings.speechRestoreDelayMs,
      );
      final latest = _projects.firstWhere(
        (p) => p.id == working.id,
        orElse: () => working,
      );
      if (latest.originalAudioMode == working.originalAudioMode) {
        _replaceProject(
          latest.copyWith(
            previewVideoPath: previewPath,
            previewRemovedOriginalVoice: working.removeOriginalVoice,
            previewAudioMode: working.originalAudioMode,
          ),
        );
      }
    } catch (_) {
      // Fallback live overlay still works seamlessly if quiet rebuild fails.
    }
  }

  /// Cancels any active Editor pipeline (Translate, TTS, or Export) immediately.
  void cancelEditorOperation() {
    if (!_isTranslatingPipeline && !_isGeneratingVoices && !_isExportingVideo) {
      return;
    }
    _editorCancelRequested = true;
    _editorStatusText = 'បានបោះបង់ដំណើរការ';
    unawaited(FFmpegKit.cancel());
    notifyListeners();
  }

  /// Smart Refresh for Button 1 («១. បកប្រែរឿង»):
  /// - If there was a failure OR any lines are missing Khmer text -> resumes
  ///   strictly from the exact failed step / untranslated lines!
  /// - If already 100% translated -> clears Khmer text (keeping WAV & Transcribe
  ///   & Gender checkpoints) and re-translates cleanly so user gets fresh Khmer!
  Future<void> refreshEditorTranslateStory() async {
    final proj = activeProject;
    if (proj == null) {
      throw Exception('សូមជ្រើសរើសវីដេអូជាមុនសិន');
    }
    if (_isTranslatingPipeline || _isGeneratingVoices || _isExportingVideo) {
      return;
    }

    final hasUntranslated = proj.segments.any(
      (s) => s.originalText.trim().isNotEmpty && s.khmerText.trim().isEmpty,
    );
    final hasFailedStep = proj.checkpoint.lastFailedStep != null;

    if (!hasUntranslated && !hasFailedStep && proj.segments.isNotEmpty) {
      // Already complete: refresh Gemini translation cleanly while keeping timestamps & gender.
      final resetSegs = proj.segments
          .map((s) => s.copyWith(khmerText: '', clearTtsAudioPath: true, clearError: true))
          .toList();
      _replaceProject(
        proj.copyWith(
          segments: resetSegs,
          checkpoint: proj.checkpoint.copyWith(
            translateCompleted: false,
            completedTtsSegmentIds: const [],
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        ),
      );
    }
    await runEditorTranslateStoryPipeline();
  }

  /// Smart Refresh for Button 2 («២. បង្កើតសំឡេង»):
  /// - If any lines failed or lack Edge TTS audio -> synthesizes ONLY those
  ///   missing/failed lines (checkpoint resume)!
  /// - If all lines already succeeded -> resets TTS paths on this project and
  ///   regenerates fresh Edge TTS voices cleanly!
  Future<void> refreshEditorGenerateVoices() async {
    final proj = activeProject;
    if (proj == null || proj.segments.isEmpty) {
      throw Exception('សូមចុច «១. បកប្រែរឿង» ជាមុនសិន');
    }
    if (_isTranslatingPipeline || _isGeneratingVoices || _isExportingVideo) {
      return;
    }

    final hasPendingOrFailed = proj.segments.any(
      (s) =>
          s.displayText.trim().isNotEmpty &&
          (s.errorMessage != null ||
              s.ttsAudioPath == null ||
              s.ttsAudioPath!.isEmpty ||
              !File(s.ttsAudioPath!).existsSync()),
    );

    if (!hasPendingOrFailed) {
      // All lines already have audio -> regenerate cleanly.
      final resetSegs = proj.segments
          .map((s) => s.copyWith(clearTtsAudioPath: true, clearError: true))
          .toList();
      _replaceProject(
        proj.copyWith(
          segments: resetSegs,
          checkpoint: proj.checkpoint.copyWith(
            completedTtsSegmentIds: const [],
            exportCompleted: false,
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        ),
      );
    } else {
      // Clear error flags on failed lines only so checkpoint skips all succeeded lines!
      final cleanedSegs = proj.segments
          .map((s) => s.errorMessage != null ? s.copyWith(clearError: true) : s)
          .toList();
      _replaceProject(proj.copyWith(segments: cleanedSegs));
    }
    await runEditorGenerateVoices();
  }

  /// Retries Edge TTS synthesis for a single failed SRT segment directly.
  Future<void> retrySingleSegmentTts(String segmentId) async {
    final proj = activeProject;
    if (proj == null) return;
    final idx = proj.segments.indexWhere((s) => s.id == segmentId);
    if (idx < 0) return;

    final seg = proj.segments[idx];
    final text = seg.displayText.trim();
    if (text.isEmpty) return;

    final voiceId = seg.gender == SpeakerGender.female
        ? _settings.femaleVoice
        : _settings.maleVoice;

    final loadingSegs = List<SrtSegment>.from(proj.segments);
    loadingSegs[idx] = seg.copyWith(isGeneratingTts: true, clearError: true);
    _replaceProject(proj.copyWith(segments: loadingSegs));

    try {
      final audioPath = await RetryHelper.runWithAutoRetry(
        (_) => edgeTtsService.synthesizePhrase(
          text: text,
          voiceOptionId: voiceId,
          speed: seg.speed,
          maxRetries: 2,
        ),
        maxRetries: 1,
        initialDelay: const Duration(milliseconds: 1500),
      );
      final currentProj = activeProject ?? proj;
      final doneSegs = List<SrtSegment>.from(currentProj.segments);
      final latestIdx = doneSegs.indexWhere((s) => s.id == segmentId);
      if (latestIdx >= 0) {
        doneSegs[latestIdx] = doneSegs[latestIdx].copyWith(
          ttsAudioPath: audioPath,
          isGeneratingTts: false,
          clearError: true,
        );
      }
      final completedIds =
          Set<String>.from(currentProj.checkpoint.completedTtsSegmentIds)
            ..add(segmentId);
      _replaceProject(
        currentProj.copyWith(
          segments: doneSegs,
          checkpoint: currentProj.checkpoint.copyWith(
            completedTtsSegmentIds: completedIds.toList(),
          ),
        ),
      );
    } catch (e) {
      final currentProj = activeProject ?? proj;
      final errSegs = List<SrtSegment>.from(currentProj.segments);
      final latestIdx = errSegs.indexWhere((s) => s.id == segmentId);
      if (latestIdx >= 0) {
        errSegs[latestIdx] = errSegs[latestIdx].copyWith(
          isGeneratingTts: false,
          errorMessage: e.toString().replaceFirst('Exception: ', ''),
        );
      }
      _replaceProject(currentProj.copyWith(segments: errSegs));
      rethrow;
    }
  }

  /// Button 1 («១. បកប្រែរឿង»):
  /// Runs with Android Foreground Service, 2x Auto-Retry, and strict checkpoint
  /// resume (never re-runs completed Audio Extract / Transcribe / Gender / Translate).
  Future<void> runEditorTranslateStoryPipeline() async {
    final proj = activeProject;
    if (proj == null) {
      throw Exception('សូមជ្រើសរើសវីដេអូជាមុនសិន');
    }
    if (_isTranslatingPipeline || _isGeneratingVoices) return;

    _isTranslatingPipeline = true;
    _editorCancelRequested = false;
    _editorErrorMessage = null;
    _editorProgress = 0.05;
    _editorStatusText = 'ជំហាន ១/៣៖ កំពុងចាប់ផ្តើមបកប្រែរឿង...';
    notifyListeners();

    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • កំពុងបកប្រែរឿង',
      text: proj.title,
    );

    try {
      final updated = await _executeTranslatePipelineWithCheckpoints(
        proj,
        isCancelled: () => _editorCancelRequested,
        onStatus: (progress, status) {
          _editorProgress = progress;
          _editorStatusText = status;
          notifyListeners();
          unawaited(
            backgroundTaskService.updateJob(
              title: 'KhmerDub AI • កំពុងបកប្រែរឿង (${(progress * 100).round()}%)',
              text: status,
            ),
          );
        },
      );
      _replaceProject(updated);
      _editorProgress = 1.0;
      _editorStatusText = 'បកប្រែរឿងរួចរាល់ 100% (${updated.segments.length} ឃ្លា)';
    } catch (e) {
      if (_editorCancelRequested) {
        _editorErrorMessage = null;
        _editorStatusText = 'បានបោះបង់ការបកប្រែ (រក្សា Checkpoint រួចហើយ)';
        return;
      }
      final cleanMsg = e.toString().replaceFirst('Exception: ', '');
      _editorErrorMessage = cleanMsg;
      _editorStatusText = 'បកប្រែរឿងមានបញ្ហា (ចុច Refresh ដើម្បីបន្តពីចំណុចមានបញ្ហា)';
      rethrow;
    } finally {
      _isTranslatingPipeline = false;
      _editorCancelRequested = false;
      await backgroundTaskService.endJob();
      notifyListeners();
    }
  }

  /// Executes Audio Extract -> Transcribe -> Gender AI -> Gemini Translate
  /// with 2x auto-retry per step and exact checkpoint persistence & resume.
  Future<VideoProject> _executeTranslatePipelineWithCheckpoints(
    VideoProject initialProject, {
    required void Function(double progress, String status) onStatus,
    bool Function()? isCancelled,
  }) async {
    var project = initialProject;

    // ── STEP A: Extract 16kHz Mono PCM WAV (skip if valid checkpoint WAV exists) ──
    String wav16kPath;
    if (project.checkpoint.hasValidExtractedWav) {
      wav16kPath = project.checkpoint.extractedWavPath!;
      onStatus(0.12, 'ប្រើ WAV Cache ដែលបានស្រង់រួច...');
    } else {
      onStatus(0.08, 'ជំហាន ១/៣៖ កំពុងស្រង់សំឡេង 16kHz WAV...');
      try {
        wav16kPath = await RetryHelper.runWithAutoRetry(
          (_) => ffmpegService.extractAudioWav16k(
            project.videoPath,
            project.id,
            isCancelled: isCancelled,
          ),
          isCancelled: isCancelled,
          onRetry: (n, max, _) =>
              onStatus(0.08, 'កំពុង Refresh ស្វ័យប្រវត្តិ WAV ($n/$max)...'),
        );
        project = project.copyWith(
          checkpoint: project.checkpoint.copyWith(
            extractedWavPath: wav16kPath,
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        );
        _replaceProject(project);
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        _replaceProject(
          project.copyWith(
            checkpoint: project.checkpoint.copyWith(
              lastFailedStep: PipelineStep.audioExtract,
              lastError: msg,
            ),
          ),
        );
        throw PipelineStepException(PipelineStep.audioExtract, msg);
      }
    }

    if (isCancelled?.call() == true) {
      throw Exception('បានបោះបង់ដំណើរការ');
    }

    // ── STEP B: Transcribe (skip if checkpoint transcribeCompleted && segments exist) ──
    if (project.checkpoint.transcribeCompleted && project.segments.isNotEmpty) {
      onStatus(0.42, 'រំលង Transcribe (មានទិន្នន័យ Checkpoint ${project.segments.length} ឃ្លា)');
    } else {
      try {
        final List<SrtSegment> segments = await RetryHelper.runWithAutoRetry(
          (_) async {
            if (_settings.transcribeEngine == TranscribeEngine.sherpaOnnx) {
              return sherpaOnnxService.transcribeWav16k(
                wavPath: wav16kPath,
                onProgress: (p, s) =>
                    onStatus(0.12 + (p * 0.30), 'ជំហាន ១/៣៖ $s'),
              );
            } else {
              onStatus(
                0.14,
                'ជំហាន ១/៣៖ កំពុងរៀបចំចែកសំឡេងជាភាគ ១ នាទី (Gemini)...',
              );
              return geminiService.transcribeAudio(
                audioPath: wav16kPath,
                keys: _settings.geminiKeys,
                autoSwitchKey: _settings.autoSwitchKey,
                onKeysUpdated: _handleGeminiKeysUpdated,
                isCancelled: isCancelled,
                onChunkProgress: (current, total, startMs, endMs) {
                  String fmt(int ms) {
                    final s = ms ~/ 1000;
                    final m = (s ~/ 60).toString().padLeft(2, '0');
                    final rem = (s % 60).toString().padLeft(2, '0');
                    return '$m:$rem';
                  }
                  final frac = total > 0 ? ((current - 1) / total) : 0.0;
                  onStatus(
                    0.14 + (frac * 0.28),
                    'ជំហាន ១/៣៖ Gemini ស្រង់សំឡេង $current/$total (${fmt(startMs)}–${fmt(endMs)})...',
                  );
                },
              );
            }
          },
          isCancelled: isCancelled,
          onRetry: (n, max, _) =>
              onStatus(0.20, 'កំពុង Refresh ស្វ័យប្រវត្តិ Transcribe ($n/$max)...'),
        );

        if (segments.isEmpty) {
          throw Exception('រកមិនឃើញសំឡេងនិយាយនៅក្នុងវីដេអូនេះទេ');
        }

        project = project.copyWith(
          segments: segments,
          checkpoint: project.checkpoint.copyWith(
            transcribeCompleted: true,
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        );
        _replaceProject(project);
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        _replaceProject(
          project.copyWith(
            checkpoint: project.checkpoint.copyWith(
              lastFailedStep: PipelineStep.transcribe,
              lastError: msg,
            ),
          ),
        );
        throw PipelineStepException(PipelineStep.transcribe, msg);
      }
    }

    if (isCancelled?.call() == true) {
      throw Exception('បានបោះបង់ដំណើរការ');
    }

    // ── STEP C: Offline Gender AI in Isolate (skip if already completed) ──
    if (project.checkpoint.genderCompleted && project.segments.isNotEmpty) {
      onStatus(0.55, 'រំលង Gender AI (មាន Checkpoint រួចហើយ)');
    } else {
      onStatus(0.48, 'ជំហាន ២/៣៖ Gender AI & បំបែកពេលប្តូរតួអង្គ [ប្រុស]/[ស្រី]...');
      try {
        final gendered = await RetryHelper.runWithAutoRetry(
          (_) => genderAiService.detectGendersForSegments(
            wav16kPath: wav16kPath,
            segments: project.segments,
            hasNeuralPrior:
                _settings.transcribeEngine == TranscribeEngine.geminiAi,
            splitOnSpeakerChanges: true,
          ),
          isCancelled: isCancelled,
          onRetry: (n, max, _) =>
              onStatus(0.48, 'កំពុង Refresh ស្វ័យប្រវត្តិ Gender AI ($n/$max)...'),
        );
        project = project.copyWith(
          segments: gendered,
          checkpoint: project.checkpoint.copyWith(
            genderCompleted: true,
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        );
        _replaceProject(project);
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        _replaceProject(
          project.copyWith(
            checkpoint: project.checkpoint.copyWith(
              lastFailedStep: PipelineStep.genderAi,
              lastError: msg,
            ),
          ),
        );
        throw PipelineStepException(PipelineStep.genderAi, msg);
      }
    }

    if (isCancelled?.call() == true) {
      throw Exception('បានបោះបង់ដំណើរការ');
    }

    // ── STEP D: Batched Gemini Translate (guarantees 100% of spoken lines translated!) ──
    final hasUntranslated = project.segments.any(
      (s) => s.originalText.trim().isNotEmpty && s.khmerText.trim().isEmpty,
    );
    if (project.checkpoint.translateCompleted && !hasUntranslated) {
      onStatus(0.96, 'រំលងការបកប្រែ (បានបកប្រែរួច ${project.segments.length} ឃ្លា)');
    } else {
      onStatus(
        0.60,
        'ជំហាន ៣/៣៖ Gemini (${AppSettings.geminiModel}) កំពុងបកប្រែជាភាសាខ្មែរ...',
      );
      try {
        final translated = await RetryHelper.runWithAutoRetry(
          (_) => geminiService.translateSegmentsToKhmer(
            segments: project.segments,
            keys: _settings.geminiKeys,
            autoSwitchKey: _settings.autoSwitchKey,
            onKeysUpdated: _handleGeminiKeysUpdated,
            onBatchCompleted: (done, total, partial) {
              // Persist partial translated batches immediately so failure resumes mid-script!
              project = project.copyWith(segments: partial);
              _replaceProject(project);
              final pct = total > 0 ? done / total : 1.0;
              onStatus(
                0.60 + (pct * 0.38),
                'ជំហាន ៣/៣៖ បកប្រែខ្មែរ $done/$total ឃ្លា...',
              );
            },
          ),
          isCancelled: isCancelled,
          onRetry: (n, max, _) => onStatus(
            0.65,
            'កំពុង Refresh ស្វ័យប្រវត្តិបកប្រែឃ្លានៅសល់ ($n/$max)...',
          ),
        );

        project = project.copyWith(
          segments: translated,
          status: ProjectStatus.pending,
          progress: 0.5,
          statusMessage: 'បកប្រែរួច 100% (${translated.length} ឃ្លា)',
          checkpoint: project.checkpoint.copyWith(
            translateCompleted: true,
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        );
        _replaceProject(project);
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        _replaceProject(
          project.copyWith(
            checkpoint: project.checkpoint.copyWith(
              translateCompleted: false,
              lastFailedStep: PipelineStep.translate,
              lastError: msg,
            ),
          ),
        );
        throw PipelineStepException(PipelineStep.translate, msg);
      }
    }

    return project;
  }

  /// Button 2 («២. បង្កើតសំឡេង»):
  /// Runs Edge TTS parallel pool inside Foreground Service, automatically
  /// refreshes any failed lines before surfacing an error, and skips
  /// already-synthesized lines (checkpoint resume).
  Future<void> runEditorGenerateVoices() async {
    final proj = activeProject;
    if (proj == null || proj.segments.isEmpty) {
      throw Exception('សូមចុច «១. បកប្រែរឿង» ជាមុនសិន');
    }
    if (_isGeneratingVoices || _isTranslatingPipeline) return;

    _isGeneratingVoices = true;
    _editorCancelRequested = false;
    _editorErrorMessage = null;
    _editorProgress = 0.05;
    _editorStatusText =
        'កំពុងបង្កើតសំឡេង Edge TTS (Piseth / Sreymom)...';
    notifyListeners();

    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • Parallel Edge TTS',
      text: 'កំពុងបង្កើតសំឡេង 0/${proj.segments.length} ឃ្លា',
    );

    try {
      var updatedProj = await _executeTtsWithCheckpoints(
        proj,
        isCancelled: () => _editorCancelRequested,
        onStatusMessage: (msg) {
          _editorStatusText = msg;
          notifyListeners();
        },
        onProgress: (done, total, seg) {
          _editorProgress = total > 0 ? (done / total) * 0.80 : 0.80;
          _editorStatusText = 'Edge TTS: $done/$total ឃ្លា';
          notifyListeners();
          unawaited(
            backgroundTaskService.updateJob(
              title: 'KhmerDub AI • Edge TTS',
              text: 'Edge TTS: $done/$total ឃ្លា',
            ),
          );
        },
      );

      _replaceProject(updatedProj);

      // Automatically bake synchronized Khmer audio into Preview MP4 (-c:v copy ~1-2s)
      // so Editor Video Player previews the REAL dubbed video BEFORE Export!
      if (!_editorCancelRequested && updatedProj.hasGeneratedVoices) {
        if (updatedProj.originalAudioMode == OriginalAudioMode.removeVocalsOnly &&
            !updatedProj.checkpoint.hasValidNoVocalsWav) {
          _editorProgress = 0.80;
          _editorStatusText = 'AI Vocal Remover៖ កំពុងបំបែក no_vocals.wav (BGM & SFX)...';
          notifyListeners();
          try {
            updatedProj = await _ensureNoVocalsWavCheckpoint(
              updatedProj,
              isCancelled: () => _editorCancelRequested,
              onProgress: (p, status) {
                _editorProgress = 0.78 + (p.clamp(0.0, 1.0) * 0.08);
                _editorStatusText = status;
                notifyListeners();
              },
            );
          } on OperationCancelledException {
            _editorStatusText = 'បានបោះបង់ Vocal Remover (រក្សា Checkpoint រួចហើយ)';
            return;
          } catch (_) {
            // Fall back cleanly to inline dialogue-gated Mid-Side filter if separation fails.
          }
        }
        _editorProgress = 0.86;
        _editorStatusText = 'កំពុងបញ្ចូលសំឡេងខ្មែរទៅក្នុងវីដេអូ Preview...';
        notifyListeners();
        try {
          final previewPath = await ffmpegService.buildDubbedPreviewVideo(
            project: updatedProj,
            removeOriginalVoice: updatedProj.removeOriginalVoice,
            keepBackgroundMusic: !updatedProj.removeOriginalVoice,
            alignSpeechSpeedPreservePitch:
                _settings.alignSpeechSpeedPreservePitch,
            audioMode: updatedProj.originalAudioMode,
            noVocalsWavPath: updatedProj.checkpoint.noVocalsWavPath,
            backgroundAudioVolume: _settings.backgroundAudioVolume,
        speechRestoreDelayMs: _settings.speechRestoreDelayMs,
            isCancelled: () => _editorCancelRequested,
            onProgress: (p, status) {
              _editorProgress = 0.86 + (p.clamp(0.0, 1.0) * 0.13);
              _editorStatusText = status;
              notifyListeners();
            },
          );
          updatedProj = updatedProj.copyWith(
            previewVideoPath: previewPath,
            previewRemovedOriginalVoice: updatedProj.removeOriginalVoice,
            previewAudioMode: updatedProj.originalAudioMode,
            statusMessage: 'Preview សំឡេងខ្មែររួចរាល់ (មុន Export)',
          );
          _replaceProject(updatedProj);
          _editorStatusText = 'បានបញ្ចូលសំឡេងទៅវីដេអូ Preview រួចរាល់ 100% — ចុច Play ស្តាប់មុន Export!';
        } on OperationCancelledException {
          _editorStatusText = 'បានបោះបង់ការបង្កើត Preview (សំឡេង TTS រក្សាទុករួចហើយ)';
          return;
        } catch (_) {
          // Keep all generated TTS clips safe even if preview mux fails on exotic container.
          _editorStatusText = 'បង្កើតសំឡេង Edge TTS រួចរាល់ 100%';
        }
      } else {
        _editorStatusText = 'បង្កើតសំឡេង Edge TTS រួចរាល់ 100%';
      }

      _editorProgress = 1.0;
      unawaited(refreshTtsCacheSize());
    } catch (e) {
      if (_editorCancelRequested || e is OperationCancelledException) {
        _editorErrorMessage = null;
        _editorStatusText = 'បានបោះបង់ការបង្កើតសំឡេង (រក្សា Checkpoint រួចហើយ)';
        return;
      }
      final msg = e.toString().replaceFirst('Exception: ', '');
      _editorErrorMessage = msg;
      _editorStatusText = 'បង្កើតសំឡេងមានបញ្ហា (ចុច Refresh ដើម្បីបន្តពីឃ្លាដែលខ្វះ)';
      rethrow;
    } finally {
      _isGeneratingVoices = false;
      _editorCancelRequested = false;
      await backgroundTaskService.endJob();
      notifyListeners();
    }
  }

  /// Synthesizes all pending SRT lines via Edge TTS and automatically performs
  /// up to 2 Auto-Refresh recovery passes (cooldown + reduced concurrency 2 -> 1)
  /// strictly on any failed lines BEFORE marking the job failed!
  Future<VideoProject> _executeTtsWithCheckpoints(
    VideoProject initialProject, {
    bool Function()? isCancelled,
    void Function(String status)? onStatusMessage,
    void Function(int done, int total, SrtSegment updated)? onProgress,
  }) async {
    var project = initialProject;
    final completedIds = Set<String>.from(project.checkpoint.completedTtsSegmentIds);

    Future<List<SrtSegment>> runSinglePass(
      List<SrtSegment> inputSegs, {
      required int concurrency,
    }) {
      return edgeTtsService.synthesizeBatchParallel(
        segments: inputSegs,
        maleVoice: _settings.maleVoice,
        femaleVoice: _settings.femaleVoice,
        concurrency: concurrency,
        geminiKeys: _settings.geminiKeys,
        autoSwitchKey: _settings.autoSwitchKey,
        onKeysUpdated: _handleGeminiKeysUpdated,
        isCancelled: isCancelled,
        onSegmentDone: (done, total, seg) {
          if (seg.ttsAudioPath != null && seg.ttsAudioPath!.isNotEmpty) {
            completedIds.add(seg.id);
          }
          final nextSegs = List<SrtSegment>.from(project.segments);
          final segIdx = nextSegs.indexWhere((s) => s.id == seg.id);
          if (segIdx >= 0) {
            nextSegs[segIdx] = seg;
          }
          project = project.copyWith(
            segments: nextSegs,
            checkpoint: project.checkpoint.copyWith(
              completedTtsSegmentIds: completedIds.toList(),
            ),
          );
          _replaceProject(project);
          onProgress?.call(done, total, seg);
        },
      );
    }

    // Main parallel pass
    var updatedSegments = await runSinglePass(
      project.segments,
      concurrency: _settings.parallelTtsConcurrency,
    );

    if (isCancelled?.call() == true) {
      throw Exception('បានបោះបង់ដំណើរការ');
    }

    List<SrtSegment> findFailed(List<SrtSegment> segs) => segs
        .where(
          (s) =>
              s.displayText.trim().isNotEmpty &&
              (s.errorMessage != null ||
                  s.ttsAudioPath == null ||
                  s.ttsAudioPath!.isEmpty),
        )
        .toList();

    var failedLines = findFailed(updatedSegments);

    // Automatic Refresh Recovery Passes (up to 2 passes!) BEFORE ever showing red error!
    // Only retries the failed/missing lines with cooldown + lower concurrency (2 -> 1).
    for (int autoPass = 1; autoPass <= 2 && failedLines.isNotEmpty; autoPass++) {
      if (isCancelled?.call() == true) {
        throw Exception('បានបោះបង់ដំណើរការ');
      }
      onStatusMessage?.call(
        'កំពុង Refresh ស្វ័យប្រវត្តិ ${failedLines.length} ឃ្លាដែលមានបញ្ហា (ជុំ $autoPass/2)...',
      );
      await Future<void>.delayed(
        Duration(milliseconds: autoPass == 1 ? 2200 : 3200),
      );
      if (isCancelled?.call() == true) {
        throw Exception('បានបោះបង់ដំណើរការ');
      }

      final clearedForRetry = updatedSegments
          .map((s) => s.errorMessage != null ? s.copyWith(clearError: true) : s)
          .toList();
      project = project.copyWith(segments: clearedForRetry);
      updatedSegments = await runSinglePass(
        clearedForRetry,
        concurrency: autoPass == 1 ? 2 : 1,
      );
      failedLines = findFailed(updatedSegments);
    }

    if (failedLines.isNotEmpty) {
      final firstErr = failedLines.first.errorMessage ?? 'Edge TTS error';
      final errSummary =
          'មាន ${failedLines.length} ឃ្លាបង្កើតសំឡេងមិនបាន (#${failedLines.first.index}): $firstErr';
      project = project.copyWith(
        segments: updatedSegments,
        checkpoint: project.checkpoint.copyWith(
          completedTtsSegmentIds: completedIds.toList(),
          lastFailedStep: PipelineStep.tts,
          lastError: errSummary,
        ),
      );
      _replaceProject(project);
      throw PipelineStepException(PipelineStep.tts, errSummary);
    }

    return project.copyWith(
      segments: updatedSegments,
      progress: 0.85,
      statusMessage: 'បង្កើតសំឡេងរួចរាល់ 100%',
      checkpoint: project.checkpoint.copyWith(
        completedTtsSegmentIds: completedIds.toList(),
        clearLastFailedStep: true,
        clearLastError: true,
      ),
    );
  }

  /// Edits Khmer text of a single SRT segment directly.
  void updateSegmentKhmerText(String segmentId, String newText) {
    final proj = activeProject;
    if (proj == null) return;
    final nextSegs = proj.segments.map((s) {
      if (s.id != segmentId) return s;
      return s.copyWith(khmerText: newText, clearTtsAudioPath: true);
    }).toList();
    final nextCompletedIds =
        proj.checkpoint.completedTtsSegmentIds.where((id) => id != segmentId).toList();
    _replaceProject(
      proj.copyWith(
        segments: nextSegs,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(
          completedTtsSegmentIds: nextCompletedIds,
          exportCompleted: false,
        ),
      ),
    );
  }

  /// Switches a single SRT segment between `[ប្រុស]` and `[ស្រី]`.
  void toggleSegmentGender(String segmentId) {
    final proj = activeProject;
    if (proj == null) return;
    final nextSegs = proj.segments.map((s) {
      if (s.id != segmentId) return s;
      final nextGender = s.gender == SpeakerGender.male
          ? SpeakerGender.female
          : SpeakerGender.male;
      return s.copyWith(gender: nextGender, clearTtsAudioPath: true);
    }).toList();
    final nextCompletedIds =
        proj.checkpoint.completedTtsSegmentIds.where((id) => id != segmentId).toList();
    _replaceProject(
      proj.copyWith(
        segments: nextSegs,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(
          completedTtsSegmentIds: nextCompletedIds,
          exportCompleted: false,
        ),
      ),
    );
  }

  /// Updates the speed slider (1.0x–2.0x) for an individual SRT segment.
  void updateSegmentSpeed(String segmentId, double newSpeed) {
    final proj = activeProject;
    if (proj == null) return;
    final clamped = (newSpeed * 10).round() / 10.0;
    final nextSegs = proj.segments.map((s) {
      if (s.id != segmentId) return s;
      return s.copyWith(
        speed: clamped.clamp(1.0, 2.0),
        clearTtsAudioPath: true,
      );
    }).toList();
    final nextCompletedIds =
        proj.checkpoint.completedTtsSegmentIds.where((id) => id != segmentId).toList();
    _replaceProject(
      proj.copyWith(
        segments: nextSegs,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(
          completedTtsSegmentIds: nextCompletedIds,
          exportCompleted: false,
        ),
      ),
    );
  }

  /// Toggles between Dark and Light mode and persists the user's preference.
  void toggleThemeMode() {
    setDarkMode(!_settings.isDarkMode);
  }

  /// Explicitly sets Dark (`true`) or Light (`false`) theme mode and persists it.
  void setDarkMode(bool value) {
    if (_settings.isDarkMode == value) return;
    _settings = _settings.copyWith(isDarkMode: value);
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Shifts all SRT segment timestamps by [deltaMs] (e.g. `-100` or `+100`)
  /// so users can fine-tune global subtitle & voice lip-sync in one tap.
  void shiftAllSegmentsTiming(int deltaMs) {
    final proj = activeProject;
    if (proj == null || proj.segments.isEmpty || deltaMs == 0) return;
    final shifted = proj.segments.map((seg) {
      final duration = (seg.endMs - seg.startMs).clamp(150, 600000);
      final newStart = (seg.startMs + deltaMs).clamp(0, 86400000);
      final newEnd = newStart + duration;
      return seg.copyWith(startMs: newStart, endMs: newEnd);
    }).toList();
    _replaceProject(
      proj.copyWith(
        segments: shifted,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(exportCompleted: false),
      ),
    );
  }

  /// Deletes a single SRT segment card and returns the removed entry & index
  /// so the UI can offer a 1-tap Undo SnackBar.
  ({SrtSegment segment, int index})? deleteSegmentWithUndo(String segmentId) {
    final proj = activeProject;
    if (proj == null) return null;
    final idx = proj.segments.indexWhere((s) => s.id == segmentId);
    if (idx < 0) return null;
    final removed = proj.segments[idx];
    deleteSegment(segmentId);
    return (segment: removed, index: idx);
  }

  /// Restores a previously deleted SRT segment back to [originalIndex] and
  /// re-indexes all phrases `1..N`.
  void restoreDeletedSegment(SrtSegment segment, int originalIndex) {
    final proj = activeProject;
    if (proj == null) return;
    final list = List<SrtSegment>.from(proj.segments);
    final insertAt = originalIndex.clamp(0, list.length);
    list.insert(insertAt, segment);
    final reindexed = List<SrtSegment>.generate(list.length, (i) {
      return list[i].copyWith(index: i + 1);
    });
    final nextCompletedIds = List<String>.from(
      proj.checkpoint.completedTtsSegmentIds,
    );
    if (segment.ttsAudioPath != null &&
        segment.ttsAudioPath!.isNotEmpty &&
        !nextCompletedIds.contains(segment.id)) {
      nextCompletedIds.add(segment.id);
    }
    _replaceProject(
      proj.copyWith(
        segments: reindexed,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(
          completedTtsSegmentIds: nextCompletedIds,
          exportCompleted: false,
        ),
      ),
    );
  }

  /// Deletes a single SRT segment card and re-indexes remaining phrases `1..N`.
  void deleteSegment(String segmentId) {
    final proj = activeProject;
    if (proj == null) return;
    if (_playingSegmentId == segmentId) {
      unawaited(_segmentAudioPlayer.stop());
      _playingSegmentId = null;
    }
    final remaining = proj.segments.where((s) => s.id != segmentId).toList();
    final reindexed = List<SrtSegment>.generate(remaining.length, (i) {
      return remaining[i].copyWith(index: i + 1);
    });
    final nextCompletedIds = proj.checkpoint.completedTtsSegmentIds
        .where((id) => id != segmentId)
        .toList();
    _replaceProject(
      proj.copyWith(
        segments: reindexed,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(
          completedTtsSegmentIds: nextCompletedIds,
          exportCompleted: false,
        ),
      ),
    );
  }

  /// Splits a long SRT segment into 2 shorter phrases right in the Editor so
  /// lip-sync timing stays tight and easy to manage.
  void splitSegmentInHalf(String segmentId) {
    final proj = activeProject;
    if (proj == null) return;
    final idx = proj.segments.indexWhere((s) => s.id == segmentId);
    if (idx < 0) return;
    final seg = proj.segments[idx];
    final duration = seg.endMs - seg.startMs;
    if (duration < 900) return;

    final origParts = seg.originalText.trim().isNotEmpty
        ? SrtSegmenter.splitTextIntoParts(seg.originalText.trim(), 2)
        : const ['', ''];
    final khParts = seg.khmerText.trim().isNotEmpty
        ? SrtSegmenter.splitTextIntoParts(seg.khmerText.trim(), 2)
        : const ['', ''];

    final midMs = seg.startMs + (duration ~/ 2);
    final first = seg.copyWith(
      id: '${seg.id}_a_${DateTime.now().millisecondsSinceEpoch}',
      endMs: midMs,
      originalText: origParts.isNotEmpty ? origParts[0] : seg.originalText,
      khmerText: khParts.isNotEmpty ? khParts[0] : seg.khmerText,
      clearTtsAudioPath: true,
      clearError: true,
    );
    final second = seg.copyWith(
      id: '${seg.id}_b_${DateTime.now().millisecondsSinceEpoch}',
      startMs: midMs,
      originalText: origParts.length > 1 ? origParts[1] : '',
      khmerText: khParts.length > 1 ? khParts[1] : '',
      clearTtsAudioPath: true,
      clearError: true,
    );

    final nextList = <SrtSegment>[
      ...proj.segments.sublist(0, idx),
      first,
      second,
      ...proj.segments.sublist(idx + 1),
    ];
    final reindexed = List<SrtSegment>.generate(nextList.length, (i) {
      return nextList[i].copyWith(index: i + 1);
    });
    final nextCompletedIds = proj.checkpoint.completedTtsSegmentIds
        .where((id) => id != segmentId)
        .toList();
    _replaceProject(
      proj.copyWith(
        segments: reindexed,
        clearPreviewVideoPath: true,
        checkpoint: proj.checkpoint.copyWith(
          completedTtsSegmentIds: nextCompletedIds,
          exportCompleted: false,
        ),
      ),
    );
  }

  /// Plays (or synthesizes on-demand via cache & plays) a single SRT segment audio.
  Future<void> playOrStopSegment(String segmentId) async {
    if (_playingSegmentId == segmentId) {
      await _segmentAudioPlayer.stop();
      _playingSegmentId = null;
      notifyListeners();
      return;
    }

    final proj = activeProject;
    if (proj == null) return;
    final segIdx = proj.segments.indexWhere((s) => s.id == segmentId);
    if (segIdx < 0) return;

    var seg = proj.segments[segIdx];
    String? audioPath = seg.ttsAudioPath;

    if (audioPath == null || !File(audioPath).existsSync()) {
      final text = seg.displayText.trim();
      if (text.isEmpty) return;

      final loadingSegs = List<SrtSegment>.from(proj.segments);
      loadingSegs[segIdx] = seg.copyWith(isGeneratingTts: true);
      _replaceProject(proj.copyWith(segments: loadingSegs));

      final voiceId = seg.gender == SpeakerGender.female
          ? _settings.femaleVoice
          : _settings.maleVoice;
      try {
        audioPath = await edgeTtsService.synthesizePhrase(
          text: text,
          voiceOptionId: voiceId,
          speed: seg.speed,
          geminiKeys: _settings.geminiKeys,
          autoSwitchKey: _settings.autoSwitchKey,
          onKeysUpdated: _handleGeminiKeysUpdated,
        );
        seg = seg.copyWith(
          ttsAudioPath: audioPath,
          isGeneratingTts: false,
          clearError: true,
        );
        final doneSegs =
            List<SrtSegment>.from(activeProject?.segments ?? proj.segments);
        if (segIdx < doneSegs.length) {
          doneSegs[segIdx] = seg;
          _replaceProject(
            (activeProject ?? proj).copyWith(segments: doneSegs),
          );
        }
      } catch (e) {
        final errSegs =
            List<SrtSegment>.from(activeProject?.segments ?? proj.segments);
        if (segIdx < errSegs.length) {
          errSegs[segIdx] = seg.copyWith(
            isGeneratingTts: false,
            errorMessage: e.toString(),
          );
          _replaceProject(
            (activeProject ?? proj).copyWith(segments: errSegs),
          );
        }
        rethrow;
      }
    }

    await _segmentAudioPlayer.stop();
    _playingSegmentId = segmentId;
    notifyListeners();
    await _segmentAudioPlayer.play(DeviceFileSource(audioPath));
  }

  /// Exports active project, saves immediately to public phone Gallery
  /// (`Movies/KhmerDubAI/`), and runs inside Foreground Service with 2x auto-retry.
  Future<String?> exportActiveProject(ExportFormat format) async {
    final proj = activeProject;
    if (proj == null) {
      throw Exception('មិនមានវីដេអូសម្រាប់ Export ទេ');
    }

    _isExportingVideo = true;
    _editorCancelRequested = false;
    _editorErrorMessage = null;
    _editorProgress = 0.05;
    _editorStatusText = 'កំពុង Export (${format.shortLabel})...';
    notifyListeners();

    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • Exporting Video',
      text: 'កំពុង Export ${proj.title} (5%)',
    );

    var workingProj = proj;
    try {
      // ZERO-SKIP DUB GUARD: Before exporting video, ensure EVERY spoken line
      // with Khmer text has a valid synthesized Edge TTS clip (e.g. if user
      // edited a line or toggled gender right before hitting Export!).
      if (format != ExportFormat.srtOnly && workingProj.segments.isNotEmpty) {
        final hasMissingTts = workingProj.segments.any(
          (s) =>
              s.displayText.trim().isNotEmpty &&
              !FfmpegService.isValidAudioFile(s.ttsAudioPath),
        );
        if (hasMissingTts) {
          _editorStatusText = 'កំពុងបំពេញសំឡេងឃ្លាដែលនៅខ្វះឱ្យគ្រប់ 100% មុន Export...';
          notifyListeners();
          workingProj = await _executeTtsWithCheckpoints(
            workingProj,
            isCancelled: () => _editorCancelRequested,
            onStatusMessage: (msg) {
              _editorStatusText = msg;
              notifyListeners();
            },
            onProgress: (done, total, _) {
              _editorProgress = 0.05 + (total > 0 ? (done / total) * 0.15 : 0.0);
              _editorStatusText = 'បំពេញសំឡេង Edge TTS: $done/$total ឃ្លា...';
              notifyListeners();
            },
          );
          _replaceProject(workingProj);
        }
      }

      if (format != ExportFormat.srtOnly &&
          workingProj.originalAudioMode == OriginalAudioMode.removeVocalsOnly &&
          !workingProj.checkpoint.hasValidNoVocalsWav) {
        _editorStatusText = 'AI Vocal Remover៖ កំពុងបំបែក no_vocals.wav (BGM & SFX)...';
        notifyListeners();
        workingProj = await _ensureNoVocalsWavCheckpoint(
          workingProj,
          isCancelled: () => _editorCancelRequested,
          onProgress: (p, status) {
            if (_editorCancelRequested) return;
            _editorProgress = 0.08 + (p.clamp(0.0, 1.0) * 0.14);
            _editorStatusText = status;
            notifyListeners();
            unawaited(
              backgroundTaskService.updateJob(
                title: 'KhmerDub AI • Vocal Remover (${(p * 100).round()}%)',
                text: status,
              ),
            );
          },
        );
      }

      if (_editorCancelRequested) {
        throw const OperationCancelledException();
      }

      final outPath = await RetryHelper.runWithAutoRetry(
        (_) => ffmpegService.exportDubbedVideo(
          project: workingProj,
          format: format,
          removeOriginalVoice: workingProj.removeOriginalVoice,
          keepBackgroundMusic: !workingProj.removeOriginalVoice,
          alignSpeechSpeedPreservePitch:
              _settings.alignSpeechSpeedPreservePitch,
          audioMode: workingProj.originalAudioMode,
          noVocalsWavPath: workingProj.checkpoint.noVocalsWavPath,
          backgroundAudioVolume: _settings.backgroundAudioVolume,
        speechRestoreDelayMs: _settings.speechRestoreDelayMs,
          videoOverlay: _settings.videoOverlay,
          isCancelled: () => _editorCancelRequested,
          onProgress: (p, status) {
            if (_editorCancelRequested) return;
            _editorProgress = p;
            _editorStatusText = status;
            notifyListeners();
            unawaited(
              backgroundTaskService.updateJob(
                title: 'KhmerDub AI • Exporting Video: ${(p * 100).round()}%',
                text: status,
              ),
            );
          },
        ),
        isCancelled: () => _editorCancelRequested,
        onRetry: (n, max, _) {
          _editorStatusText = 'Export សាកល្បងឡើងវិញ ($n/$max)...';
          notifyListeners();
        },
      );

      if (_editorCancelRequested) {
        throw const OperationCancelledException();
      }

      if (format == ExportFormat.srtOnly) {
        _replaceProject(
          workingProj.copyWith(
            exportedSrtPath: outPath,
            statusMessage: 'បាន Export SRT',
          ),
        );
        _editorProgress = 1.0;
        _editorStatusText = 'Export SRT រួចរាល់៖ ${p.basename(outPath)}';
        return outPath;
      }

      // Save to public phone Gallery (`Movies/KhmerDubAI/`) + MediaStore scan!
      _editorStatusText = 'កំពុងរក្សាទុកចូល Gallery (Movies/KhmerDubAI/)...';
      notifyListeners();
      final galleryPath = await galleryService.saveVideoToGallery(outPath);

      _replaceProject(
        workingProj.copyWith(
          exportedVideoPath: outPath,
          status: ProjectStatus.completed,
          progress: 1.0,
          statusMessage: 'រួចរាល់ 100%',
          checkpoint: workingProj.checkpoint.copyWith(
            exportCompleted: true,
            gallerySavedPath: galleryPath,
            clearLastFailedStep: true,
            clearLastError: true,
          ),
        ),
      );
      _editorProgress = 1.0;
      _editorStatusText = 'បានរក្សាទុកក្នុង Gallery៖ $galleryPath';
      return galleryPath;
    } catch (e) {
      if (_editorCancelRequested || e is OperationCancelledException) {
        _editorErrorMessage = null;
        _editorProgress = 0.0;
        _editorStatusText = 'បានបោះបង់ការ Export វីដេអូ';
        return null;
      }
      final cleanMsg = e.toString().replaceFirst('Exception: ', '');
      _editorErrorMessage = cleanMsg;
      _editorStatusText = 'Export វីដេអូបរាជ័យ';
      _replaceProject(
        workingProj.copyWith(
          checkpoint: workingProj.checkpoint.copyWith(
            lastFailedStep: PipelineStep.exportVideo,
            lastError: cleanMsg,
          ),
        ),
      );
      rethrow;
    } finally {
      _isExportingVideo = false;
      _editorCancelRequested = false;
      await backgroundTaskService.endJob();
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // BATCH AUTO-DUB WORKFLOW (Checkpoint Resume + Red Error Badges + Retry Failed)
  // ---------------------------------------------------------------------------

  Future<int> addVideosToBatchQueue() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'បន្ថែមវីដេអូទៅក្នុងជួរ Batch',
      type: FileType.video,
    );
    if (files.isEmpty) return 0;

    // Sort picked files naturally A–Z (EP001-EP100, EP01-EP10, 01-10) before adding.
    final sortedFiles = List.of(files)
      ..sort(
        (a, b) => VideoProject.compareNaturalAz(
          p.basename(a.path ?? a.name),
          p.basename(b.path ?? b.name),
        ),
      );

    int added = 0;
    for (final f in sortedFiles) {
      final path = f.path;
      if (path == null || path.isEmpty) continue;

      VideoProject? existing;
      for (final pItem in _projects) {
        if (pItem.videoPath == path) {
          existing = pItem;
          break;
        }
      }
      final project = existing ??
          await _createProjectFromVideoPath(path, isBatchOnly: true);
      if (existing == null) {
        _projects.insert(0, project);
      }

      if (!_batchQueue.any((q) => q.projectId == project.id)) {
        _batchQueue.add(
          BatchQueueItem(
            projectId: project.id,
            stage: project.isCompleted
                ? BatchStage.completed
                : BatchStage.queued,
            progress: project.isCompleted ? 1.0 : 0.0,
          ),
        );
        added++;
      }
    }

    // Keep the entire Batch queue sorted A–Z (EP001..EP100, EP01..EP10, 01..10).
    _sortBatchQueueNaturalAz();

    notifyListeners();
    await _persistProjects();
    return added;
  }

  void _sortBatchQueueNaturalAz() {
    _batchQueue.sort((a, b) {
      final titleA = findProjectById(a.projectId)?.title ?? a.projectId;
      final titleB = findProjectById(b.projectId)?.title ?? b.projectId;
      return VideoProject.compareNaturalAz(titleA, titleB);
    });
  }

  void toggleBatchSelectMode() {
    if (!_isBatchSelectMode) {
      _isBatchSelectMode = true;
      notifyListeners();
      return;
    }
    if (areAllBatchItemsSelected) {
      _selectedBatchProjectIds.clear();
    } else {
      _selectedBatchProjectIds
        ..clear()
        ..addAll(_batchQueue.map((e) => e.projectId));
    }
    notifyListeners();
  }

  void exitBatchSelectMode() {
    _isBatchSelectMode = false;
    _selectedBatchProjectIds.clear();
    notifyListeners();
  }

  void toggleBatchItemSelected(String projectId) {
    if (!_isBatchSelectMode) {
      _isBatchSelectMode = true;
    }
    if (_selectedBatchProjectIds.contains(projectId)) {
      _selectedBatchProjectIds.remove(projectId);
    } else {
      _selectedBatchProjectIds.add(projectId);
    }
    notifyListeners();
  }

  void clearSelectedBatchItems() {
    if (_selectedBatchProjectIds.isEmpty) return;
    _batchQueue.removeWhere(
      (item) => _selectedBatchProjectIds.contains(item.projectId),
    );
    _selectedBatchProjectIds.clear();
    if (_batchQueue.isEmpty) {
      _isBatchSelectMode = false;
    }
    notifyListeners();
  }

  /// Returns ONLY videos that are 100% completed for Auto Merge,
  /// sorted in strict Natural A–Z order (EP001–EP100, EP01–EP10, 01–10).
  List<VideoProject> get completedProjectsForMerge {
    final completed = _projects
        .where(
          (p) =>
              p.status == ProjectStatus.completed &&
              p.progress >= 0.999 &&
              p.exportedVideoPath != null &&
              p.exportedVideoPath!.isNotEmpty,
        )
        .toList();
    completed.sort((a, b) => VideoProject.compareNaturalAz(a.title, b.title));
    return completed;
  }

  /// Starts sequential batch auto-dubbing for all non-completed videos.
  Future<void> startBatchProcessing() async {
    final indices = <int>[];
    for (int i = 0; i < _batchQueue.length; i++) {
      if (_batchQueue[i].stage != BatchStage.completed) {
        indices.add(i);
      }
    }
    if (indices.isEmpty) {
      throw Exception('មិនមានវីដេអូរង់ចាំបកប្រែនៅក្នុងជួរទេ');
    }
    await _runBatchForIndices(indices);
  }

  /// 1-tap **"សាកល្បងឡើងវិញ (Retry Failed)"** — resumes ONLY failed episodes
  /// strictly from their saved checkpoint (never restarting completed steps/lines!).
  Future<void> retryFailedBatchItems() async {
    final failedIndices = <int>[];
    for (int i = 0; i < _batchQueue.length; i++) {
      if (_batchQueue[i].stage == BatchStage.failed) {
        failedIndices.add(i);
      }
    }
    if (failedIndices.isEmpty) return;
    await _runBatchForIndices(failedIndices);
  }

  /// 1-tap Refresh on a SINGLE failed/cancelled episode card — resumes strictly
  /// from its exact saved checkpoint (e.g. only failed TTS lines or failed step).
  Future<void> retrySingleBatchItem(String projectId) async {
    if (_isBatchRunning) return;
    final idx = _batchQueue.indexWhere((q) => q.projectId == projectId);
    if (idx < 0) return;
    await _runBatchForIndices([idx]);
  }

  /// Clears and cancels the entire Batch queue when idle («បោះបង់ទាំងអស់»).
  void cancelAndClearAllBatchQueue() {
    if (_isBatchRunning) {
      cancelAllBatch();
      return;
    }
    _batchQueue.clear();
    _selectedBatchProjectIds.clear();
    _isBatchSelectMode = false;
    _batchStatusMessage = '';
    _batchOverallProgress = 0.0;
    notifyListeners();
  }

  Future<void> _runBatchForIndices(List<int> targetIndices) async {
    if (_isBatchRunning) return;

    _isBatchSelectMode = false;
    _selectedBatchProjectIds.clear();
    _isBatchRunning = true;
    _isBatchPaused = false;
    _batchCancelRequested = false;
    _batchOverallProgress = 0.0;
    _batchStatusMessage = 'កំពុងចាប់ផ្តើមបកប្រែជាបាច់...';
    notifyListeners();

    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • បកប្រែជាបាច់',
      text: 'កំពុងដំណើរការ ${targetIndices.length} ភាគ...',
    );

    try {
      final totalTasks = targetIndices.length;
      for (int taskPos = 0; taskPos < totalTasks; taskPos++) {
        if (_batchCancelRequested) break;
        await _waitIfBatchPaused();
        if (_batchCancelRequested) break;

        final qIndex = targetIndices[taskPos];
        if (qIndex >= _batchQueue.length) continue;
        final epNum = (qIndex + 1).toString().padLeft(2, '0');
        final projId = _batchQueue[qIndex].projectId;
        var project = findProjectById(projId);
        if (project == null) continue;

        void updateItem(BatchStage stage, double itemPct, String msg) {
          if (qIndex < _batchQueue.length &&
              _batchQueue[qIndex].projectId == projId) {
            _batchQueue[qIndex] = _batchQueue[qIndex].copyWith(
              stage: stage,
              progress: itemPct,
              clearError: true,
              clearFailedStep: true,
            );
          }
          _batchOverallProgress =
              ((taskPos + itemPct) / totalTasks).clamp(0.0, 1.0);
          _batchStatusMessage = 'ភាគ $epNum (${project!.title}): $msg';
          notifyListeners();
          unawaited(
            backgroundTaskService.updateJob(
              title:
                  'KhmerDub AI • ភាគ $epNum (${(_batchOverallProgress * 100).round()}%)',
              text: msg,
            ),
          );
        }

        PipelineStep currentStep = PipelineStep.audioExtract;

        try {
          _replaceProject(
            project.copyWith(
              status: ProjectStatus.processing,
              progress: 0.05,
            ),
          );

          // 1–3: Audio Extract -> Transcribe -> Gender AI -> Gemini Translate (checkpoint-resumed!)
          updateItem(BatchStage.transcribing, 0.10, 'កំពុងដំណើរការបកប្រែ...');
          project = await _executeTranslatePipelineWithCheckpoints(
            project,
            isCancelled: () => _batchCancelRequested,
            onStatus: (p, status) {
              if (p < 0.45) {
                currentStep = PipelineStep.transcribe;
                updateItem(BatchStage.transcribing, 0.05 + p * 0.45, status);
              } else if (p < 0.60) {
                currentStep = PipelineStep.genderAi;
                updateItem(BatchStage.genderDetection, 0.05 + p * 0.45, status);
              } else {
                currentStep = PipelineStep.translate;
                updateItem(BatchStage.translating, 0.05 + p * 0.45, status);
              }
            },
          );
          _replaceProject(project);

          await _waitIfBatchPaused();
          if (_batchCancelRequested) break;

          // 4: Edge TTS (skips already-completed SRT lines + auto-refreshes failed lines!)
          currentStep = PipelineStep.tts;
          updateItem(
            BatchStage.synthesizing,
            0.55,
            'កំពុងបង្កើតសំឡេង Edge TTS...',
          );
          project = await _executeTtsWithCheckpoints(
            project,
            isCancelled: () => _batchCancelRequested,
            onStatusMessage: (status) {
              updateItem(BatchStage.synthesizing, 0.72, status);
            },
            onProgress: (done, total, _) {
              final frac = total > 0 ? done / total : 1.0;
              updateItem(
                BatchStage.synthesizing,
                0.55 + frac * 0.25,
                'Edge TTS: $done/$total ឃ្លា',
              );
            },
          );
          _replaceProject(project);

          await _waitIfBatchPaused();
          if (_batchCancelRequested) break;

          // 5: Auto Export + Gallery Save (skip if already exported in checkpoint!)
          if (_settings.autoExportBatch) {
            currentStep = PipelineStep.exportVideo;
            String exportedPath;
            if (project.checkpoint.exportCompleted &&
                project.exportedVideoPath != null &&
                File(project.exportedVideoPath!).existsSync()) {
              exportedPath = project.exportedVideoPath!;
              updateItem(BatchStage.exporting, 0.95, 'ប្រើឯកសារ Export រួចហើយ...');
            } else {
              final batchAudioMode = _settings.defaultOriginalAudioMode;
              if (batchAudioMode == OriginalAudioMode.removeVocalsOnly &&
                  !project.checkpoint.hasValidNoVocalsWav) {
                currentStep = PipelineStep.vocalRemoval;
                updateItem(
                  BatchStage.exporting,
                  0.80,
                  'AI Vocal Remover៖ កំពុងបំបែក no_vocals.wav...',
                );
                project = await _ensureNoVocalsWavCheckpoint(
                  project.copyWith(originalAudioMode: batchAudioMode),
                  isCancelled: () => _batchCancelRequested,
                  onProgress: (p, status) {
                    if (_batchCancelRequested) return;
                    updateItem(
                      BatchStage.exporting,
                      0.80 + p * 0.05,
                      status,
                    );
                  },
                );
              }
              currentStep = PipelineStep.exportVideo;
              updateItem(
                BatchStage.exporting,
                0.85,
                'Exporting Video (${_settings.defaultExportFormat.shortLabel})...',
              );
              exportedPath = await RetryHelper.runWithAutoRetry(
                (_) => ffmpegService.exportDubbedVideo(
                  project: project!,
                  format: _settings.defaultExportFormat,
                  removeOriginalVoice: _settings.removeOriginalVoiceOnExport,
                  keepBackgroundMusic: _settings.backgroundMusicBatch,
                  alignSpeechSpeedPreservePitch:
                      _settings.alignSpeechSpeedPreservePitch,
                  audioMode: batchAudioMode,
                  noVocalsWavPath: project.checkpoint.noVocalsWavPath,
                  backgroundAudioVolume: _settings.backgroundAudioVolume,
        speechRestoreDelayMs: _settings.speechRestoreDelayMs,
                  videoOverlay: _settings.videoOverlay,
                  isCancelled: () => _batchCancelRequested,
                  onProgress: (p, status) {
                    if (_batchCancelRequested) return;
                    updateItem(
                      BatchStage.exporting,
                      0.85 + p * 0.11,
                      'Exporting Video: ${(p * 100).round()}%',
                    );
                  },
                ),
                isCancelled: () => _batchCancelRequested,
                onRetry: (n, max, _) => updateItem(
                  BatchStage.exporting,
                  0.84,
                  'កំពុង Refresh ស្វ័យប្រវត្តិ Export ($n/$max)...',
                ),
              );
            }

            final galleryPath =
                await galleryService.saveVideoToGallery(exportedPath);
            project = project.copyWith(
              exportedVideoPath: exportedPath,
              status: ProjectStatus.completed,
              progress: 1.0,
              statusMessage: 'រួចរាល់ 100% ($galleryPath)',
              checkpoint: project.checkpoint.copyWith(
                exportCompleted: true,
                gallerySavedPath: galleryPath,
                clearLastFailedStep: true,
                clearLastError: true,
              ),
            );
          } else {
            project = project.copyWith(
              status: ProjectStatus.completed,
              progress: 1.0,
              statusMessage: 'រួចរាល់ 100%',
            );
          }

          _replaceProject(project);
          updateItem(BatchStage.completed, 1.0, 'រួចរាល់ 100%');
        } catch (e) {
          if (_batchCancelRequested || e is OperationCancelledException) {
            if (qIndex < _batchQueue.length) {
              _batchQueue[qIndex] = _batchQueue[qIndex].copyWith(
                stage: BatchStage.cancelled,
                progress: 0.0,
                clearError: true,
                clearFailedStep: true,
              );
            }
            notifyListeners();
            break;
          }
          // Do NOT crash or stop the batch! Mark this episode red & continue to next episode.
          final failedStep =
              e is PipelineStepException ? e.step : currentStep;
          final errText = e.toString().replaceFirst('Exception: ', '');
          if (qIndex < _batchQueue.length) {
            _batchQueue[qIndex] = _batchQueue[qIndex].copyWith(
              stage: BatchStage.failed,
              failedStep: failedStep,
              errorMessage: errText,
            );
          }
          _replaceProject(
            project!.copyWith(
              status: ProjectStatus.failed,
              statusMessage: 'ភាគ $epNum មានបញ្ហា (${failedStep.shortTag})',
              checkpoint: project.checkpoint.copyWith(
                lastFailedStep: failedStep,
                lastError: errText,
              ),
            ),
          );
          notifyListeners();
        }
      }
    } finally {
      _isBatchRunning = false;
      _isBatchPaused = false;
      _batchCancelRequested = false;
      _batchOverallProgress = 0.0;
      _batchStatusMessage = '';
      await backgroundTaskService.endJob();
      notifyListeners();
    }
  }

  Future<void> _waitIfBatchPaused() async {
    while (_isBatchPaused && !_batchCancelRequested) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  void togglePauseBatch() {
    if (!_isBatchRunning) return;
    _isBatchPaused = !_isBatchPaused;
    _batchStatusMessage =
        _isBatchPaused ? 'បានផ្អាកបណ្តោះអាសន្ន...' : 'កំពុងបន្តដំណើរការ...';
    notifyListeners();
  }

  void cancelAllBatch() {
    if (!_isBatchRunning) return;
    _batchCancelRequested = true;
    _isBatchPaused = false;
    unawaited(FFmpegKit.cancel());
    for (int i = 0; i < _batchQueue.length; i++) {
      if (_batchQueue[i].stage != BatchStage.completed &&
          _batchQueue[i].stage != BatchStage.failed) {
        _batchQueue[i] = _batchQueue[i].copyWith(
          stage: BatchStage.cancelled,
          progress: 0.0,
          clearError: true,
          clearFailedStep: true,
        );
      }
    }
    notifyListeners();
  }

  /// Merges the selected 100%-completed projects in strict Natural A–Z order
  /// (EP001–EP100, EP01–EP10, 01–10), saves to public Gallery, and adds the
  /// merged video to Home Recent Projects.
  Future<VideoProject> mergeSelectedCompletedVideos(
    List<VideoProject> completedProjects, {
    MergeResolutionMode resolutionMode = MergeResolutionMode.original,
  }) async {
    final ordered = List<VideoProject>.from(completedProjects)
      ..sort((a, b) => VideoProject.compareNaturalAz(a.title, b.title));
    final validPaths = ordered
        .where((p) => p.isCompleted && p.exportedVideoPath != null)
        .map((p) => p.exportedVideoPath!)
        .toList();
    if (validPaths.length < 2) {
      throw Exception('សូមជ្រើសរើសវីដេអូដែលរួចរាល់ 100% យ៉ាងតិច ២');
    }

    _isMergingVideos = true;
    _mergeProgress = 0.05;
    _mergeStatusText = 'កំពុងរៀបចំបញ្ចូលវីដេអូ (${resolutionMode.title})...';
    notifyListeners();

    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • Merging Videos',
      text: 'កំពុងបញ្ចូលវីដេអូ ${validPaths.length} ឯកសារ...',
    );

    try {
      final mergedPath = await RetryHelper.runWithAutoRetry(
        (_) => ffmpegService.mergeCompletedVideos(
          videoPaths: validPaths,
          resolutionMode: resolutionMode,
          onProgress: (prog, status) {
            _mergeProgress = prog;
            _mergeStatusText = status;
            notifyListeners();
            unawaited(
              backgroundTaskService.updateJob(
                title:
                    'KhmerDub AI • Merging (${(prog * 100).round()}%)',
                text: status,
              ),
            );
          },
        ),
      );

      final galleryPath = await galleryService.saveVideoToGallery(mergedPath);
      final probe = await ffmpegService.probeVideo(mergedPath);
      final now = DateTime.now();
      final id = 'merged_${now.microsecondsSinceEpoch}';
      final thumb = await ffmpegService.extractThumbnail(mergedPath, id);

      final mergedProject = VideoProject(
        id: id,
        title: p.basename(mergedPath),
        videoPath: mergedPath,
        exportedVideoPath: mergedPath,
        thumbnailPath: thumb,
        sourceCodec: probe.codec,
        width: probe.width,
        height: probe.height,
        durationMs: probe.durationMs,
        status: ProjectStatus.completed,
        progress: 1.0,
        statusMessage: 'រួចរាល់ 100% ($galleryPath)',
        isBatchOnly: false, // Merged video appears in Home Recent Projects!
        checkpoint: ProjectCheckpoint(
          exportCompleted: true,
          gallerySavedPath: galleryPath,
        ),
        createdAt: now,
        updatedAt: now,
      );

      _projects.insert(0, mergedProject);
      notifyListeners();
      await _persistProjects();
      return mergedProject;
    } finally {
      _isMergingVideos = false;
      _mergeProgress = 0.0;
      _mergeStatusText = '';
      await backgroundTaskService.endJob();
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // SETTINGS, MULTI-KEY GEMINI API & LOCAL AI MODELS
  // ---------------------------------------------------------------------------

  Future<void> updateSettings(AppSettings updated) async {
    _settings = updated;
    notifyListeners();
    await _persistSettings();
  }

  void _handleGeminiKeysUpdated(List<GeminiApiKey> updatedKeys) {
    _settings = _settings.copyWith(geminiKeys: updatedKeys);
    notifyListeners();
    unawaited(_persistSettings());
  }

  Future<void> addGeminiApiKey({
    required String label,
    required String apiKey,
  }) async {
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) return;
    final cleanLabel = label.trim().isEmpty
        ? 'Key #${_settings.geminiKeys.length + 1}'
        : label.trim();

    final newKey = GeminiApiKey(
      id: 'key_${DateTime.now().microsecondsSinceEpoch}',
      label: cleanLabel,
      apiKey: trimmedKey,
      status: _settings.geminiKeys.isEmpty
          ? ApiKeyStatus.inUse
          : ApiKeyStatus.active,
    );

    await updateSettings(
      _settings.copyWith(geminiKeys: [..._settings.geminiKeys, newKey]),
    );
  }

  Future<void> deleteGeminiApiKey(String keyId) async {
    final next = _settings.geminiKeys.where((k) => k.id != keyId).toList();
    await updateSettings(_settings.copyWith(geminiKeys: next));
  }

  Future<void> resetExhaustedGeminiKeys() async {
    final next = _settings.geminiKeys
        .map(
          (k) => k.status == ApiKeyStatus.exhausted
              ? k.copyWith(status: ApiKeyStatus.active, clearError: true)
              : k,
        )
        .toList();
    await updateSettings(_settings.copyWith(geminiKeys: next));
  }

  Future<void> refreshLocalModelStatuses() async {
    final sherpaInfo = await sherpaOnnxService.inspectModel();
    final genderInfo = await genderAiService.inspectModel();
    final vocalInfo = await vocalRemoverService.inspectModel();

    final sherpaDesc = !sherpaInfo.isInstalled
        ? 'SenseVoice-Small HD (zh/en/ja/ko/yue) • ស្រង់សំឡេង Offline ច្បាស់បំផុតលើ arm64-v8a'
        : sherpaInfo.isHighPrecisionSenseVoice
            ? 'SenseVoice HD (ច្បាស់បំផុត + Adaptive VAD + លុប BGM) • ត្រៀមរួច Offline'
            : 'កំពុងប្រើ ${sherpaInfo.detectedType} (ចាស់) • ណែនាំ Upgrade ទៅ SenseVoice HD ដើម្បីស្រង់សំឡេងច្បាស់ជាង 5x';

    _localModels = [
      LocalModelStatus(
        id: 'sherpa_onnx',
        name: 'Sherpa-ONNX ASR (Offline)',
        description: sherpaDesc,
        isInstalled: sherpaInfo.isInstalled,
        sizeBytes: sherpaInfo.sizeBytes,
        localPath: sherpaInfo.modelDir,
        builtInFallbackReady: sherpaInfo.isHighPrecisionSenseVoice,
      ),
      LocalModelStatus(
        id: 'gender_ai',
        name: 'Gender AI ([ប្រុស]/[ស្រី])',
        description: genderInfo.hasCustomOnnx
            ? 'ប្រើ ONNX Gender Model + YIN Pitch + Formant (Offline)'
            : 'ប្រើ YIN Pitch + Formant Offline ត្រៀមរួចជាស្រេច',
        isInstalled: true,
        sizeBytes: genderInfo.sizeBytes,
        localPath: genderInfo.path,
        builtInFallbackReady: true,
      ),
      LocalModelStatus(
        id: 'vocal_remover',
        name: 'UVR-MDX-NET-Inst_HQ_3.onnx',
        description: vocalInfo.isInstalled
            ? 'បានដំឡើង ${vocalInfo.modelFileName ?? "UVR-MDX-NET-Inst_HQ_3.onnx"} • ដំណើរការក្នុង Background Isolate'
            : 'សូមទាញយក ឬនាំចូល UVR-MDX-NET-Inst_HQ_3.onnx (~63.7 MB) ដើម្បីលុបសំឡេងនិយាយ',
        isInstalled: vocalInfo.isInstalled,
        sizeBytes: vocalInfo.sizeBytes,
        localPath: vocalInfo.modelPath ?? vocalInfo.modelDir,
        builtInFallbackReady: false,
      ),
    ];
    notifyListeners();
  }

  /// Downloads `UVR-MDX-NET-Inst_HQ_3.onnx` (~63.7 MB) with Android Foreground
  /// Service so downloading keeps running safely if the user leaves the app.
  Future<void> downloadVocalRemoverModel() async {
    _updateLocalModel(
      'vocal_remover',
      (m) => m.copyWith(isDownloading: true, downloadProgress: 0.02),
    );
    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • ទាញយក UVR-MDX-NET-Inst_HQ_3.onnx',
      text: 'កំពុងចាប់ផ្តើមទាញយកម៉ូដែល...',
    );
    try {
      await vocalRemoverService.downloadModel(
        onProgress: (progress, status) {
          _updateLocalModel(
            'vocal_remover',
            (m) => m.copyWith(isDownloading: true, downloadProgress: progress),
          );
          unawaited(
            backgroundTaskService.updateJob(
              title:
                  'KhmerDub AI • ទាញយក UVR HQ3 ${(progress * 100).round()}%',
              text: status,
            ),
          );
        },
      );
      await refreshLocalModelStatuses();
    } catch (e) {
      _updateLocalModel(
        'vocal_remover',
        (m) => m.copyWith(isDownloading: false, downloadProgress: 0.0),
      );
      rethrow;
    } finally {
      await backgroundTaskService.endJob();
    }
  }

  Future<void> importVocalRemoverModelFile() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'ជ្រើសរើសម៉ូដែល UVR-MDX-NET-Inst_HQ_3.onnx',
      type: FileType.any,
    );
    final firstPath = files
        .map((f) => f.path)
        .whereType<String>()
        .firstWhere((p) => p.isNotEmpty, orElse: () => '');
    if (firstPath.isEmpty) return;

    await vocalRemoverService.importModelFile(firstPath);
    await refreshLocalModelStatuses();
  }

  Future<void> deleteVocalRemoverModel() async {
    await vocalRemoverService.deleteModels();
    await refreshLocalModelStatuses();
  }

  Future<void> downloadSherpaOnnxModel() async {
    _updateLocalModel(
      'sherpa_onnx',
      (m) => m.copyWith(isDownloading: true, downloadProgress: 0.02),
    );
    await backgroundTaskService.beginJob(
      title: 'KhmerDub AI • ទាញយក SenseVoice HD',
      text: 'កំពុងទាញយកម៉ូដែល Transcribe Offline...',
    );
    try {
      await sherpaOnnxService.downloadDefaultHighPrecisionModel(
        onProgress: (progress, status) {
          _updateLocalModel(
            'sherpa_onnx',
            (m) => m.copyWith(isDownloading: true, downloadProgress: progress),
          );
          unawaited(
            backgroundTaskService.updateJob(
              title:
                  'KhmerDub AI • ទាញយក Sherpa-ONNX ${(progress * 100).round()}%',
              text: status,
            ),
          );
        },
      );
      await refreshLocalModelStatuses();
    } catch (e) {
      _updateLocalModel(
        'sherpa_onnx',
        (m) => m.copyWith(isDownloading: false, downloadProgress: 0.0),
      );
      rethrow;
    } finally {
      await backgroundTaskService.endJob();
    }
  }

  Future<void> importSherpaOnnxModelFiles() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'ជ្រើសរើសឯកសារ .onnx និង tokens.txt',
      type: FileType.any,
    );
    final paths = files
        .map((f) => f.path)
        .whereType<String>()
        .where((p) => p.isNotEmpty)
        .toList();
    if (paths.isEmpty) return;

    await sherpaOnnxService.importModelFiles(paths);
    await refreshLocalModelStatuses();
  }

  Future<void> deleteSherpaOnnxModel() async {
    await sherpaOnnxService.deleteModel();
    await refreshLocalModelStatuses();
  }

  void _updateLocalModel(
    String id,
    LocalModelStatus Function(LocalModelStatus) transform,
  ) {
    _localModels = _localModels
        .map((m) => m.id == id ? transform(m) : m)
        .toList();
    notifyListeners();
  }

  Future<void> refreshTtsCacheSize() async {
    _ttsCacheBytes = await edgeTtsService.getCacheSizeBytes();
    notifyListeners();
  }

  Future<int> clearTtsCache() async {
    final deleted = await edgeTtsService.clearCache();
    await refreshTtsCacheSize();
    await refreshStorageUsage();
    return deleted;
  }

  Future<void> refreshStorageUsage() async {
    try {
      _storageUsage = await storageCleanupService.inspectStorage(_projects);
      notifyListeners();
    } catch (_) {}
  }

  Future<StorageCleanupResult> cleanTemporaryFiles() async {
    if (_isCleaningStorage) {
      return const StorageCleanupResult(deletedFiles: 0, freedBytes: 0);
    }
    _isCleaningStorage = true;
    notifyListeners();
    try {
      final result = await storageCleanupService.cleanTemporaryFiles(_projects);
      await refreshTtsCacheSize();
      await refreshStorageUsage();
      return result;
    } finally {
      _isCleaningStorage = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    sherpaOnnxService.disposeWarmWorker();
    _segmentAudioPlayer.dispose();
    super.dispose();
  }
}
