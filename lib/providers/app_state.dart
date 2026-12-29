import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';
import '../models/batch_item.dart';
import '../models/gemini_key.dart';
import '../models/srt_segment.dart';
import '../models/video_project.dart';
import '../services/edge_tts_service.dart';
import '../services/ffmpeg_service.dart';
import '../services/gemini_service.dart';
import '../services/gender_ai_service.dart';
import '../services/sherpa_onnx_service.dart';

class AppState extends ChangeNotifier {
  static const String _prefsProjectsKey = 'khmerdub_projects_v1';
  static const String _prefsSettingsKey = 'khmerdub_settings_v1';

  final FfmpegService ffmpegService;
  final GeminiService geminiService;
  final GenderAiService genderAiService;
  final SherpaOnnxService sherpaOnnxService;
  final EdgeTtsService edgeTtsService;
  final AudioPlayer _segmentAudioPlayer = AudioPlayer();

  AppState({
    FfmpegService? ffmpegService,
    GeminiService? geminiService,
    GenderAiService? genderAiService,
    SherpaOnnxService? sherpaOnnxService,
    EdgeTtsService? edgeTtsService,
  })  : ffmpegService = ffmpegService ?? FfmpegService(),
        geminiService = geminiService ?? GeminiService(),
        genderAiService = genderAiService ?? GenderAiService(),
        sherpaOnnxService = sherpaOnnxService ?? SherpaOnnxService(),
        edgeTtsService = edgeTtsService ?? EdgeTtsService() {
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
      description: 'ម៉ូដែលវិភាគភេទអ្នកនិយាយ Offline ដោយ F0 Pitch DSP & ONNX',
      isInstalled: true,
      builtInFallbackReady: true,
    ),
  ];
  List<LocalModelStatus> get localModels => List.unmodifiable(_localModels);

  bool get isOfflineAiReady {
    final sherpa = _localModels.firstWhere(
      (m) => m.id == 'sherpa_onnx',
      orElse: () => _localModels.first,
    );
    return sherpa.isInstalled || true; // Gender AI + FFmpeg arm64-v8a always ready
  }

  String get offlineHeaderStatusLabel {
    final sherpa = _localModels.firstWhere(
      (m) => m.id == 'sherpa_onnx',
      orElse: () => _localModels.first,
    );
    return sherpa.isInstalled ? 'Offline AI ត្រៀមរួច' : 'Offline AI ត្រៀមរួច';
  }

  int _ttsCacheBytes = 0;
  int get ttsCacheBytes => _ttsCacheBytes;

  bool _initialized = false;
  bool get initialized => _initialized;

  Future<void> initialize() async {
    if (_initialized) return;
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

    _initialized = true;
    notifyListeners();
    unawaited(refreshLocalModelStatuses());
    unawaited(refreshTtsCacheSize());
  }

  void setTab(int index) {
    if (index < 0 || index > 3) return;
    _currentTabIndex = index;
    notifyListeners();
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

  /// Picks a real video from device storage via `file_picker` and opens Editor tab.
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

  Future<VideoProject> _createProjectFromVideoPath(String path) async {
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
      createdAt: now,
      updatedAt: now,
    );
  }

  void openProjectInEditor(String projectId) {
    _activeProjectId = projectId;
    _currentTabIndex = 2;
    notifyListeners();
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
    _projects.clear();
    _batchQueue.clear();
    _selectedBatchProjectIds.clear();
    _activeProjectId = null;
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
  // EDITOR WORKFLOW (Step 1: Translate Story | Step 2: Generate Voice | Export)
  // ---------------------------------------------------------------------------

  void toggleActiveProjectRemoveOriginalVoice(bool value) {
    final proj = activeProject;
    if (proj == null) return;
    _replaceProject(proj.copyWith(removeOriginalVoice: value));
  }

  /// Button 1 («១. បកប្រែរឿង»):
  /// Sequentially runs:
  /// 1) Transcribe (Sherpa-ONNX Offline OR Gemini 3.1 Flash Lite Online) into 1–3s short phrases
  /// 2) Gender AI (`[ប្រុស]`/`[ស្រី]`)
  /// 3) Gemini Translate (`gemini-3.1-flash-lite`) into spoken Khmer
  Future<void> runEditorTranslateStoryPipeline() async {
    final proj = activeProject;
    if (proj == null) {
      throw Exception('សូមជ្រើសរើសវីដេអូជាមុនសិន');
    }
    if (_isTranslatingPipeline || _isGeneratingVoices) return;

    _isTranslatingPipeline = true;
    _editorErrorMessage = null;
    _editorProgress = 0.05;
    _editorStatusText = 'ជំហាន ១/៣៖ កំពុងស្រង់សំឡេង 16kHz WAV ពីវីដេអូ...';
    notifyListeners();

    try {
      final updated = await _executeTranslatePipelineForProject(
        proj,
        onStatus: (progress, status) {
          _editorProgress = progress;
          _editorStatusText = status;
          notifyListeners();
        },
      );
      _replaceProject(updated);
      _editorProgress = 1.0;
      _editorStatusText = 'បកប្រែរឿងរួចរាល់ (${updated.segments.length} ឃ្លា)';
    } catch (e) {
      final cleanMsg = e.toString().replaceFirst('Exception: ', '');
      _editorErrorMessage = cleanMsg;
      _editorStatusText = 'បកប្រែរឿងបរាជ័យ';
      rethrow;
    } finally {
      _isTranslatingPipeline = false;
      notifyListeners();
    }
  }

  Future<VideoProject> _executeTranslatePipelineForProject(
    VideoProject project, {
    required void Function(double progress, String status) onStatus,
  }) async {
    // Always extract 16kHz mono 16-bit PCM WAV (compatible with Gemini audio/wav,
    // Sherpa-ONNX, and Gender AI — avoids missing libmp3lame in min-gpl).
    onStatus(0.10, 'ជំហាន ១/៣៖ កំពុងស្រង់សំឡេង 16kHz WAV...');
    final wav16kPath = await ffmpegService.extractAudioWav16k(
      project.videoPath,
      project.id,
    );

    List<SrtSegment> segments;
    if (_settings.transcribeEngine == TranscribeEngine.sherpaOnnx) {
      segments = await sherpaOnnxService.transcribeWav16k(
        wavPath: wav16kPath,
        onProgress: (p, s) => onStatus(0.12 + (p * 0.32), 'ជំហាន ១/៣៖ $s'),
      );
    } else {
      onStatus(
        0.25,
        'ជំហាន ១/៣៖ Gemini AI (${AppSettings.geminiModel}) កំពុងស្រង់ឃ្លាខ្លី ១–៣ វិនាទី (WAV)...',
      );
      segments = await geminiService.transcribeAudio(
        audioPath: wav16kPath,
        keys: _settings.geminiKeys,
        autoSwitchKey: _settings.autoSwitchKey,
        onKeysUpdated: _handleGeminiKeysUpdated,
      );
    }

    if (segments.isEmpty) {
      throw Exception('រកមិនឃើញសំឡេងនិយាយនៅក្នុងវីដេអូនេះទេ');
    }

    // Step 2: Offline Gender AI ([ប្រុស]/[ស្រី])
    onStatus(0.48, 'ជំហាន ២/៣៖ Gender AI កំពុងវិភាគភេទ [ប្រុស]/[ស្រី]...');
    segments = await genderAiService.detectGendersForSegments(
      wav16kPath: wav16kPath,
      segments: segments,
    );

    // Step 3: Gemini Translate (pure Gemini API using gemini-3.1-flash-lite)
    onStatus(
      0.62,
      'ជំហាន ៣/៣៖ Gemini (${AppSettings.geminiModel}) កំពុងបកប្រែជាភាសាខ្មែរ...',
    );
    segments = await geminiService.translateSegmentsToKhmer(
      segments: segments,
      keys: _settings.geminiKeys,
      autoSwitchKey: _settings.autoSwitchKey,
      onKeysUpdated: _handleGeminiKeysUpdated,
      onProgress: (done, total) {
        final pct = total > 0 ? done / total : 1.0;
        onStatus(
          0.62 + (pct * 0.36),
          'ជំហាន ៣/៣៖ បកប្រែខ្មែរ $done/$total ឃ្លា...',
        );
      },
    );

    return project.copyWith(
      segments: segments,
      status: ProjectStatus.pending,
      progress: 0.5,
      statusMessage: 'បកប្រែរួច ${segments.length} ឃ្លា',
    );
  }

  /// Button 2 («២. បង្កើតសំឡេង»):
  /// Runs Fast Parallel Edge TTS (4–6 concurrent workers + SHA-256 disk cache).
  Future<void> runEditorGenerateVoices() async {
    final proj = activeProject;
    if (proj == null || proj.segments.isEmpty) {
      throw Exception('សូមចុច «១. បកប្រែរឿង» ជាមុនសិន');
    }
    if (_isGeneratingVoices || _isTranslatingPipeline) return;

    _isGeneratingVoices = true;
    _editorProgress = 0.05;
    _editorStatusText =
        'កំពុងបង្កើតសំឡេង Parallel Edge TTS (${_settings.parallelTtsConcurrency} ឃ្លាព្រមគ្នា)...';
    notifyListeners();

    try {
      final updatedSegments = await edgeTtsService.synthesizeBatchParallel(
        segments: proj.segments,
        maleVoice: _settings.maleVoice,
        femaleVoice: _settings.femaleVoice,
        concurrency: _settings.parallelTtsConcurrency,
        onSegmentDone: (done, total, seg) {
          _editorProgress = total > 0 ? done / total : 1.0;
          _editorStatusText = 'បង្កើតសំឡេង Parallel TTS៖ $done/$total ឃ្លា';
          // Update individual segment live in UI
          final current = activeProject;
          if (current != null && current.id == proj.id) {
            final nextSegs = List<SrtSegment>.from(current.segments);
            final segIdx = nextSegs.indexWhere((s) => s.id == seg.id);
            if (segIdx >= 0) {
              nextSegs[segIdx] = seg;
              _replaceProject(current.copyWith(segments: nextSegs));
            }
          }
          notifyListeners();
        },
      );

      _replaceProject(
        proj.copyWith(
          segments: updatedSegments,
          progress: 0.85,
          statusMessage: 'បង្កើតសំឡេងរួចរាល់',
        ),
      );
      _editorProgress = 1.0;
      _editorStatusText = 'បង្កើតសំឡេងរួចរាល់ 100%';
      unawaited(refreshTtsCacheSize());
    } finally {
      _isGeneratingVoices = false;
      notifyListeners();
    }
  }

  /// Edits Khmer text of a single SRT segment directly.
  void updateSegmentKhmerText(String segmentId, String newText) {
    final proj = activeProject;
    if (proj == null) return;
    final nextSegs = proj.segments.map((s) {
      if (s.id != segmentId) return s;
      return s.copyWith(khmerText: newText, clearTtsAudioPath: true);
    }).toList();
    _replaceProject(proj.copyWith(segments: nextSegs));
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
    _replaceProject(proj.copyWith(segments: nextSegs));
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
    _replaceProject(proj.copyWith(segments: nextSegs));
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
        );
        seg = seg.copyWith(
          ttsAudioPath: audioPath,
          isGeneratingTts: false,
          clearError: true,
        );
        final doneSegs = List<SrtSegment>.from(activeProject?.segments ?? proj.segments);
        if (segIdx < doneSegs.length) {
          doneSegs[segIdx] = seg;
          _replaceProject(
            (activeProject ?? proj).copyWith(segments: doneSegs),
          );
        }
      } catch (e) {
        final errSegs = List<SrtSegment>.from(activeProject?.segments ?? proj.segments);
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

  /// Exports active project in the chosen [ExportFormat] (`1080p H.264`,
  /// `720p H.264`, `Original Video` with auto H.265→H.264, or `Export SRT`).
  Future<String> exportActiveProject(ExportFormat format) async {
    final proj = activeProject;
    if (proj == null) {
      throw Exception('មិនមានវីដេអូសម្រាប់ Export ទេ');
    }

    _isExportingVideo = true;
    _editorErrorMessage = null;
    _editorProgress = 0.05;
    _editorStatusText = 'កំពុង Export (${format.shortLabel})...';
    notifyListeners();

    try {
      final outPath = await ffmpegService.exportDubbedVideo(
        project: proj,
        format: format,
        removeOriginalVoice: proj.removeOriginalVoice,
        keepBackgroundMusic: !proj.removeOriginalVoice,
        alignSpeechSpeedPreservePitch: _settings.alignSpeechSpeedPreservePitch,
        onProgress: (p, status) {
          _editorProgress = p;
          _editorStatusText = status;
          notifyListeners();
        },
      );

      if (format == ExportFormat.srtOnly) {
        _replaceProject(
          proj.copyWith(
            exportedSrtPath: outPath,
            statusMessage: 'បាន Export SRT',
          ),
        );
      } else {
        _replaceProject(
          proj.copyWith(
            exportedVideoPath: outPath,
            status: ProjectStatus.completed,
            progress: 1.0,
            statusMessage: 'រួចរាល់ 100%',
          ),
        );
      }
      _editorProgress = 1.0;
      _editorStatusText = 'Export រួចរាល់៖ ${p.basename(outPath)}';
      return outPath;
    } catch (e) {
      final cleanMsg = e.toString().replaceFirst('Exception: ', '');
      _editorErrorMessage = cleanMsg;
      _editorStatusText = 'Export វីដេអូបរាជ័យ';
      rethrow;
    } finally {
      _isExportingVideo = false;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // BATCH AUTO-DUB WORKFLOW
  // ---------------------------------------------------------------------------

  Future<int> addVideosToBatchQueue() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'បន្ថែមវីដេអូទៅក្នុងជួរ Batch',
      type: FileType.video,
    );
    if (files.isEmpty) return 0;

    int added = 0;
    for (final f in files) {
      final path = f.path;
      if (path == null || path.isEmpty) continue;

      // Reuse existing project if same video path already imported, else create new.
      VideoProject? existing;
      for (final pItem in _projects) {
        if (pItem.videoPath == path) {
          existing = pItem;
          break;
        }
      }
      final project = existing ?? await _createProjectFromVideoPath(path);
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

    notifyListeners();
    await _persistProjects();
    return added;
  }

  void toggleBatchSelectMode() {
    if (!_isBatchSelectMode) {
      _isBatchSelectMode = true;
      notifyListeners();
      return;
    }
    // When already in Select mode, tapping the header button acts as Select All / Deselect All!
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

  /// Returns ONLY videos that are 100% completed (never unfinished videos) for Auto Merge.
  List<VideoProject> get completedProjectsForMerge {
    return _projects
        .where(
          (p) =>
              p.status == ProjectStatus.completed &&
              p.progress >= 0.999 &&
              p.exportedVideoPath != null &&
              p.exportedVideoPath!.isNotEmpty,
        )
        .toList();
  }

  /// Starts sequential batch auto-dubbing for queued videos.
  /// Automatically hides running state (Pause / Cancel All) upon 100% completion.
  Future<void> startBatchProcessing() async {
    if (_isBatchRunning) return;
    final pendingIndices = <int>[];
    for (int i = 0; i < _batchQueue.length; i++) {
      if (_batchQueue[i].stage != BatchStage.completed) {
        pendingIndices.add(i);
      }
    }
    if (pendingIndices.isEmpty) {
      throw Exception('មិនមានវីដេអូរង់ចាំបកប្រែនៅក្នុងជួរទេ');
    }

    _isBatchSelectMode = false;
    _selectedBatchProjectIds.clear();
    _isBatchRunning = true;
    _isBatchPaused = false;
    _batchCancelRequested = false;
    _batchOverallProgress = 0.0;
    _batchStatusMessage = 'កំពុងចាប់ផ្តើមបកប្រែជាបាច់...';
    notifyListeners();

    try {
      final totalTasks = pendingIndices.length;
      for (int taskPos = 0; taskPos < totalTasks; taskPos++) {
        if (_batchCancelRequested) break;
        await _waitIfBatchPaused();
        if (_batchCancelRequested) break;

        final qIndex = pendingIndices[taskPos];
        if (qIndex >= _batchQueue.length) continue;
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
            );
          }
          _batchOverallProgress =
              ((taskPos + itemPct) / totalTasks).clamp(0.0, 1.0);
          _batchStatusMessage =
              '[${taskPos + 1}/$totalTasks] ${project!.title}: $msg';
          notifyListeners();
        }

        try {
          _replaceProject(
            project.copyWith(
              status: ProjectStatus.processing,
              progress: 0.05,
            ),
          );

          // 1-3: Transcribe -> Gender AI -> Gemini Translate
          updateItem(BatchStage.transcribing, 0.10, 'កំពុងស្រង់អត្ថបទ...');
          project = await _executeTranslatePipelineForProject(
            project,
            onStatus: (p, status) {
              final stage = p < 0.45
                  ? BatchStage.transcribing
                  : (p < 0.60
                      ? BatchStage.genderDetection
                      : BatchStage.translating);
              updateItem(stage, 0.05 + p * 0.45, status);
            },
          );
          _replaceProject(project);

          await _waitIfBatchPaused();
          if (_batchCancelRequested) break;

          // 4: Fast Parallel Edge TTS
          updateItem(
            BatchStage.synthesizing,
            0.55,
            'កំពុងបង្កើតសំឡេង Parallel Edge TTS...',
          );
          final voicedSegments = await edgeTtsService.synthesizeBatchParallel(
            segments: project.segments,
            maleVoice: _settings.maleVoice,
            femaleVoice: _settings.femaleVoice,
            concurrency: _settings.parallelTtsConcurrency,
            isCancelled: () => _batchCancelRequested,
            onSegmentDone: (done, total, _) {
              final frac = total > 0 ? done / total : 1.0;
              updateItem(
                BatchStage.synthesizing,
                0.55 + frac * 0.25,
                'Parallel TTS $done/$total ឃ្លា',
              );
            },
          );
          project = project.copyWith(segments: voicedSegments);
          _replaceProject(project);

          await _waitIfBatchPaused();
          if (_batchCancelRequested) break;

          // 5: Auto Export (if enabled)
          if (_settings.autoExportBatch) {
            updateItem(
              BatchStage.exporting,
              0.82,
              'កំពុង Export (${_settings.defaultExportFormat.shortLabel})...',
            );
            final exportedPath = await ffmpegService.exportDubbedVideo(
              project: project,
              format: _settings.defaultExportFormat,
              removeOriginalVoice: _settings.removeOriginalVoiceOnExport,
              keepBackgroundMusic: _settings.backgroundMusicBatch,
              alignSpeechSpeedPreservePitch:
                  _settings.alignSpeechSpeedPreservePitch,
              onProgress: (p, status) {
                updateItem(BatchStage.exporting, 0.82 + p * 0.17, status);
              },
            );
            project = project.copyWith(
              exportedVideoPath: exportedPath,
              status: ProjectStatus.completed,
              progress: 1.0,
              statusMessage: 'រួចរាល់ 100%',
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
          final errText = e.toString().replaceFirst('Exception: ', '');
          if (qIndex < _batchQueue.length) {
            _batchQueue[qIndex] = _batchQueue[qIndex].copyWith(
              stage: BatchStage.failed,
              errorMessage: errText,
            );
          }
          _replaceProject(
            project!.copyWith(
              status: ProjectStatus.failed,
              statusMessage: errText,
            ),
          );
        }
      }
    } finally {
      // Automatically hide Running State (Pause / Cancel All) when 100% finished or cancelled!
      _isBatchRunning = false;
      _isBatchPaused = false;
      _batchCancelRequested = false;
      _batchOverallProgress = 0.0;
      _batchStatusMessage = '';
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
    for (int i = 0; i < _batchQueue.length; i++) {
      if (_batchQueue[i].stage != BatchStage.completed) {
        _batchQueue[i] = _batchQueue[i].copyWith(
          stage: BatchStage.cancelled,
          progress: 0.0,
        );
      }
    }
    notifyListeners();
  }

  /// Merges the selected 100%-completed projects into one final video.
  Future<VideoProject> mergeSelectedCompletedVideos(
    List<VideoProject> completedProjects, {
    MergeResolutionMode resolutionMode = MergeResolutionMode.original,
  }) async {
    final validPaths = completedProjects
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
    try {
      final mergedPath = await ffmpegService.mergeCompletedVideos(
        videoPaths: validPaths,
        resolutionMode: resolutionMode,
        onProgress: (prog, status) {
          _mergeProgress = prog;
          _mergeStatusText = status;
          notifyListeners();
        },
      );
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
        statusMessage: 'រួចរាល់ 100% (Merged)',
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
    final cleanLabel =
        label.trim().isEmpty ? 'Key #${_settings.geminiKeys.length + 1}' : label.trim();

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

    _localModels = [
      LocalModelStatus(
        id: 'sherpa_onnx',
        name: 'Sherpa-ONNX ASR (Offline)',
        description: sherpaInfo.isInstalled
            ? 'ប្រភេទម៉ូដែល៖ ${sherpaInfo.detectedType} • ដំណើរការ Offline លើ arm64-v8a'
            : 'ម៉ូដែលស្រង់សំឡេង Offline លើ arm64-v8a (Whisper INT8 / SenseVoice)',
        isInstalled: sherpaInfo.isInstalled,
        sizeBytes: sherpaInfo.sizeBytes,
        localPath: sherpaInfo.modelDir,
      ),
      LocalModelStatus(
        id: 'gender_ai',
        name: 'Gender AI ([ប្រុស]/[ស្រី])',
        description: genderInfo.hasCustomOnnx
            ? 'ប្រើ ONNX Gender Model + F0 Pitch DSP (Offline)'
            : 'ប្រើ Acoustic F0 Pitch DSP Offline ត្រៀមរួចជាស្រេច',
        isInstalled: true,
        sizeBytes: genderInfo.sizeBytes,
        localPath: genderInfo.path,
        builtInFallbackReady: true,
      ),
    ];
    notifyListeners();
  }

  Future<void> downloadSherpaOnnxModel() async {
    _updateLocalModel(
      'sherpa_onnx',
      (m) => m.copyWith(isDownloading: true, downloadProgress: 0.02),
    );
    try {
      await sherpaOnnxService.downloadDefaultWhisperModel(
        onProgress: (progress, _) {
          _updateLocalModel(
            'sherpa_onnx',
            (m) => m.copyWith(isDownloading: true, downloadProgress: progress),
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
    return deleted;
  }

  @override
  void dispose() {
    _segmentAudioPlayer.dispose();
    super.dispose();
  }
}
