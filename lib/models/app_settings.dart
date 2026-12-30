import 'gemini_key.dart';
import 'video_project.dart';

enum TranscribeEngine {
  sherpaOnnx,
  geminiAi;

  String get title {
    switch (this) {
      case TranscribeEngine.sherpaOnnx:
        return 'Sherpa-ONNX (Offline)';
      case TranscribeEngine.geminiAi:
        return 'Gemini AI (Online)';
    }
  }

  String get subtitle {
    switch (this) {
      case TranscribeEngine.sherpaOnnx:
        return 'ដំណើរការ Offline លើទូរស័ព្ទ (arm64-v8a) គ្មានការចំណាយ API';
      case TranscribeEngine.geminiAi:
        return 'ប្រើម៉ូដែល gemini-3.1-flash-lite ស្រង់ឃ្លាខ្លី ១–៣ វិនាទីច្បាស់ល្អ';
    }
  }
}

enum VocalRemoverEngine {
  uvrMdxNetHq3;

  String get title => 'UVR-MDX-NET-Inst_HQ_3.onnx';

  String get subtitle =>
      'បំបែក no_vocals.wav (BGM & SFX) ដោយ UVR-MDX-NET-Inst_HQ_3.onnx ក្នុង Background Isolate';
}

class KhmerVoiceOption {
  final String id;
  final String displayName;
  final String genderLabel;

  const KhmerVoiceOption({
    required this.id,
    required this.displayName,
    required this.genderLabel,
  });
}

class VideoOverlaySettings {
  final bool showSubtitles;
  final double subtitleFontSize;
  final int subtitleColorHex;
  final double subtitleBgOpacity;
  final double videoBrightness; // -0.35 to 0.35
  final double videoContrast; // 0.6 to 1.6
  final double videoSaturation; // 0.0 to 2.0
  final bool blurBarEnabled;
  final double blurBarY; // 0.0 to 0.90 (fraction from top)
  final double blurBarHeight; // 0.05 to 0.28 (fraction of height)
  final double blurBarStrength; // 4.0 to 22.0

  const VideoOverlaySettings({
    this.showSubtitles = true,
    this.subtitleFontSize = 12.0,
    this.subtitleColorHex = 0xFFFFFFFF,
    this.subtitleBgOpacity = 0.72,
    this.videoBrightness = 0.0,
    this.videoContrast = 1.0,
    this.videoSaturation = 1.0,
    this.blurBarEnabled = false,
    this.blurBarY = 0.78,
    this.blurBarHeight = 0.13,
    this.blurBarStrength = 12.0,
  });

  bool get hasColorAdjustments =>
      videoBrightness.abs() > 0.01 ||
      (videoContrast - 1.0).abs() > 0.01 ||
      (videoSaturation - 1.0).abs() > 0.01;

  /// Builds a 4x5 color matrix for live Flutter `ColorFiltered` video preview.
  List<double> buildColorMatrix() {
    final b = videoBrightness * 255.0;
    final c = videoContrast;
    final t = (1.0 - c) * 128.0 + b;
    final s = videoSaturation;
    const lumR = 0.2126;
    const lumG = 0.7152;
    const lumB = 0.0722;
    final sr = (1.0 - s) * lumR;
    final sg = (1.0 - s) * lumG;
    final sb = (1.0 - s) * lumB;

    return <double>[
      c * (sr + s), c * sg, c * sb, 0, t,
      c * sr, c * (sg + s), c * sb, 0, t,
      c * sr, c * sg, c * (sb + s), 0, t,
      0, 0, 0, 1, 0,
    ];
  }

  VideoOverlaySettings copyWith({
    bool? showSubtitles,
    double? subtitleFontSize,
    int? subtitleColorHex,
    double? subtitleBgOpacity,
    double? videoBrightness,
    double? videoContrast,
    double? videoSaturation,
    bool? blurBarEnabled,
    double? blurBarY,
    double? blurBarHeight,
    double? blurBarStrength,
  }) {
    return VideoOverlaySettings(
      showSubtitles: showSubtitles ?? this.showSubtitles,
      subtitleFontSize:
          (subtitleFontSize ?? this.subtitleFontSize).clamp(9.0, 22.0),
      subtitleColorHex: subtitleColorHex ?? this.subtitleColorHex,
      subtitleBgOpacity:
          (subtitleBgOpacity ?? this.subtitleBgOpacity).clamp(0.0, 1.0),
      videoBrightness:
          (videoBrightness ?? this.videoBrightness).clamp(-0.35, 0.35),
      videoContrast: (videoContrast ?? this.videoContrast).clamp(0.6, 1.6),
      videoSaturation:
          (videoSaturation ?? this.videoSaturation).clamp(0.0, 2.0),
      blurBarEnabled: blurBarEnabled ?? this.blurBarEnabled,
      blurBarY: (blurBarY ?? this.blurBarY).clamp(0.0, 0.90),
      blurBarHeight: (blurBarHeight ?? this.blurBarHeight).clamp(0.05, 0.28),
      blurBarStrength:
          (blurBarStrength ?? this.blurBarStrength).clamp(4.0, 22.0),
    );
  }

  Map<String, dynamic> toJson() => {
        'showSubtitles': showSubtitles,
        'subtitleFontSize': subtitleFontSize,
        'subtitleColorHex': subtitleColorHex,
        'subtitleBgOpacity': subtitleBgOpacity,
        'videoBrightness': videoBrightness,
        'videoContrast': videoContrast,
        'videoSaturation': videoSaturation,
        'blurBarEnabled': blurBarEnabled,
        'blurBarY': blurBarY,
        'blurBarHeight': blurBarHeight,
        'blurBarStrength': blurBarStrength,
      };

  factory VideoOverlaySettings.fromJson(Map<String, dynamic> json) {
    return VideoOverlaySettings(
      showSubtitles: json['showSubtitles'] as bool? ?? true,
      subtitleFontSize:
          ((json['subtitleFontSize'] as num?)?.toDouble() ?? 12.0)
              .clamp(9.0, 22.0),
      subtitleColorHex: (json['subtitleColorHex'] as num?)?.toInt() ?? 0xFFFFFFFF,
      subtitleBgOpacity:
          ((json['subtitleBgOpacity'] as num?)?.toDouble() ?? 0.72)
              .clamp(0.0, 1.0),
      videoBrightness:
          ((json['videoBrightness'] as num?)?.toDouble() ?? 0.0)
              .clamp(-0.35, 0.35),
      videoContrast:
          ((json['videoContrast'] as num?)?.toDouble() ?? 1.0).clamp(0.6, 1.6),
      videoSaturation:
          ((json['videoSaturation'] as num?)?.toDouble() ?? 1.0)
              .clamp(0.0, 2.0),
      blurBarEnabled: json['blurBarEnabled'] as bool? ?? false,
      blurBarY:
          ((json['blurBarY'] as num?)?.toDouble() ?? 0.78).clamp(0.0, 0.90),
      blurBarHeight:
          ((json['blurBarHeight'] as num?)?.toDouble() ?? 0.13)
              .clamp(0.05, 0.28),
      blurBarStrength:
          ((json['blurBarStrength'] as num?)?.toDouble() ?? 12.0)
              .clamp(4.0, 22.0),
    );
  }
}

class AppSettings {
  static const String geminiModel = 'gemini-3.1-flash-lite';

  static const List<KhmerVoiceOption> maleVoices = [
    KhmerVoiceOption(
      id: 'km-KH-PisethNeural',
      displayName: 'km-KH-PisethNeural (ពិសិដ្ឋ - សំឡេងប្រុសធម្មជាតិ)',
      genderLabel: 'ប្រុស',
    ),
    KhmerVoiceOption(
      id: 'km-KH-PisethNeural#deep',
      displayName: 'km-KH-PisethNeural (ពិសិដ្ឋ - សំឡេងធ្ងន់បន្តិច)',
      genderLabel: 'ប្រុស',
    ),
  ];

  static const List<KhmerVoiceOption> femaleVoices = [
    KhmerVoiceOption(
      id: 'km-KH-SreymomNeural',
      displayName: 'km-KH-SreymomNeural (ស្រីមុំ - សំឡេងស្រីធម្មជាតិ)',
      genderLabel: 'ស្រី',
    ),
    KhmerVoiceOption(
      id: 'km-KH-SreymomNeural#bright',
      displayName: 'km-KH-SreymomNeural (ស្រីមុំ - សំឡេងស្រស់ថ្លា)',
      genderLabel: 'ស្រី',
    ),
  ];

  final TranscribeEngine transcribeEngine;
  final List<GeminiApiKey> geminiKeys;
  final bool autoSwitchKey;
  final String maleVoice;
  final String femaleVoice;
  final bool removeOriginalVoiceOnExport;
  final bool alignSpeechSpeedPreservePitch;
  final ExportFormat defaultExportFormat;
  final bool autoExportBatch;
  final bool backgroundMusicBatch;
  final int parallelTtsConcurrency;
  final double backgroundAudioVolume;
  final VocalRemoverEngine vocalRemoverEngine;
  final bool isDarkMode;
  final VideoOverlaySettings videoOverlay;
  final OriginalAudioMode defaultOriginalAudioMode;
  final int speechRestoreDelayMs; // 0..1000ms hold after speech before original audio returns 100%

  const AppSettings({
    this.transcribeEngine = TranscribeEngine.sherpaOnnx,
    this.geminiKeys = const [],
    this.autoSwitchKey = true,
    this.maleVoice = 'km-KH-PisethNeural',
    this.femaleVoice = 'km-KH-SreymomNeural',
    this.removeOriginalVoiceOnExport = true,
    this.alignSpeechSpeedPreservePitch = true,
    this.defaultExportFormat = ExportFormat.original,
    this.autoExportBatch = true,
    this.backgroundMusicBatch = false,
    this.parallelTtsConcurrency = 3,
    this.backgroundAudioVolume = 0.32,
    this.vocalRemoverEngine = VocalRemoverEngine.uvrMdxNetHq3,
    this.isDarkMode = true,
    this.videoOverlay = const VideoOverlaySettings(),
    this.defaultOriginalAudioMode = OriginalAudioMode.muteSpeechKeep100Bg,
    this.speechRestoreDelayMs = 1000,
  });

  AppSettings copyWith({
    TranscribeEngine? transcribeEngine,
    List<GeminiApiKey>? geminiKeys,
    bool? autoSwitchKey,
    String? maleVoice,
    String? femaleVoice,
    bool? removeOriginalVoiceOnExport,
    bool? alignSpeechSpeedPreservePitch,
    ExportFormat? defaultExportFormat,
    bool? autoExportBatch,
    bool? backgroundMusicBatch,
    int? parallelTtsConcurrency,
    double? backgroundAudioVolume,
    VocalRemoverEngine? vocalRemoverEngine,
    bool? isDarkMode,
    VideoOverlaySettings? videoOverlay,
    OriginalAudioMode? defaultOriginalAudioMode,
    int? speechRestoreDelayMs,
  }) {
    return AppSettings(
      transcribeEngine: transcribeEngine ?? this.transcribeEngine,
      geminiKeys: geminiKeys ?? this.geminiKeys,
      autoSwitchKey: autoSwitchKey ?? this.autoSwitchKey,
      maleVoice: maleVoice ?? this.maleVoice,
      femaleVoice: femaleVoice ?? this.femaleVoice,
      removeOriginalVoiceOnExport:
          removeOriginalVoiceOnExport ?? this.removeOriginalVoiceOnExport,
      alignSpeechSpeedPreservePitch:
          alignSpeechSpeedPreservePitch ?? this.alignSpeechSpeedPreservePitch,
      defaultExportFormat: defaultExportFormat ?? this.defaultExportFormat,
      autoExportBatch: autoExportBatch ?? this.autoExportBatch,
      backgroundMusicBatch: backgroundMusicBatch ?? this.backgroundMusicBatch,
      parallelTtsConcurrency:
          (parallelTtsConcurrency ?? this.parallelTtsConcurrency).clamp(2, 3),
      backgroundAudioVolume:
          (backgroundAudioVolume ?? this.backgroundAudioVolume).clamp(0.0, 1.0),
      vocalRemoverEngine: vocalRemoverEngine ?? this.vocalRemoverEngine,
      isDarkMode: isDarkMode ?? this.isDarkMode,
      videoOverlay: videoOverlay ?? this.videoOverlay,
      defaultOriginalAudioMode:
          defaultOriginalAudioMode ?? this.defaultOriginalAudioMode,
      speechRestoreDelayMs:
          (speechRestoreDelayMs ?? this.speechRestoreDelayMs).clamp(0, 1000),
    );
  }

  Map<String, dynamic> toJson() => {
        'transcribeEngine': transcribeEngine.name,
        'geminiKeys': geminiKeys.map((k) => k.toJson()).toList(),
        'autoSwitchKey': autoSwitchKey,
        'maleVoice': maleVoice,
        'femaleVoice': femaleVoice,
        'removeOriginalVoiceOnExport': removeOriginalVoiceOnExport,
        'alignSpeechSpeedPreservePitch': alignSpeechSpeedPreservePitch,
        'defaultExportFormat': defaultExportFormat.name,
        'autoExportBatch': autoExportBatch,
        'backgroundMusicBatch': backgroundMusicBatch,
        'parallelTtsConcurrency': parallelTtsConcurrency,
        'backgroundAudioVolume': backgroundAudioVolume,
        'vocalRemoverEngine': vocalRemoverEngine.name,
        'isDarkMode': isDarkMode,
        'videoOverlay': videoOverlay.toJson(),
        'defaultOriginalAudioMode': defaultOriginalAudioMode.name,
        'speechRestoreDelayMs': speechRestoreDelayMs,
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final engineName = json['transcribeEngine'] as String? ?? 'sherpaOnnx';
    final engine = TranscribeEngine.values.firstWhere(
      (e) => e.name == engineName,
      orElse: () => TranscribeEngine.sherpaOnnx,
    );
    final vocalEngineName =
        json['vocalRemoverEngine'] as String? ?? 'uvrMdxNetHq3';
    final vocalEngine = VocalRemoverEngine.values.firstWhere(
      (e) => e.name == vocalEngineName,
      orElse: () => VocalRemoverEngine.uvrMdxNetHq3,
    );
    final exportName = json['defaultExportFormat'] as String? ?? 'original';
    final defaultExport = ExportFormat.values.firstWhere(
      (e) => e.name == exportName && e != ExportFormat.srtOnly,
      orElse: () => ExportFormat.original,
    );
    final audioModeName =
        json['defaultOriginalAudioMode'] as String? ?? 'muteSpeechKeep100Bg';
    final defaultAudioMode = OriginalAudioMode.values.firstWhere(
      (e) => e.name == audioModeName,
      orElse: () => OriginalAudioMode.muteSpeechKeep100Bg,
    );
    final rawKeys = json['geminiKeys'] as List<dynamic>? ?? const [];
    final rawOverlay = json['videoOverlay'];
    return AppSettings(
      transcribeEngine: engine,
      geminiKeys: rawKeys
          .map(
            (e) => GeminiApiKey.fromJson(Map<String, dynamic>.from(e as Map)),
          )
          .toList(),
      autoSwitchKey: json['autoSwitchKey'] as bool? ?? true,
      maleVoice: json['maleVoice'] as String? ?? 'km-KH-PisethNeural',
      femaleVoice: json['femaleVoice'] as String? ?? 'km-KH-SreymomNeural',
      removeOriginalVoiceOnExport:
          json['removeOriginalVoiceOnExport'] as bool? ?? true,
      alignSpeechSpeedPreservePitch:
          json['alignSpeechSpeedPreservePitch'] as bool? ?? true,
      defaultExportFormat: defaultExport,
      autoExportBatch: json['autoExportBatch'] as bool? ?? true,
      backgroundMusicBatch: json['backgroundMusicBatch'] as bool? ?? false,
      parallelTtsConcurrency:
          ((json['parallelTtsConcurrency'] as num?)?.toInt() ?? 3).clamp(2, 3),
      backgroundAudioVolume:
          ((json['backgroundAudioVolume'] as num?)?.toDouble() ?? 0.32)
              .clamp(0.0, 1.0),
      vocalRemoverEngine: vocalEngine,
      isDarkMode: json['isDarkMode'] as bool? ?? true,
      videoOverlay: rawOverlay is Map
          ? VideoOverlaySettings.fromJson(Map<String, dynamic>.from(rawOverlay))
          : const VideoOverlaySettings(),
      defaultOriginalAudioMode: defaultAudioMode,
      speechRestoreDelayMs:
          ((json['speechRestoreDelayMs'] as num?)?.toInt() ?? 1000)
              .clamp(0, 1000),
    );
  }
}
