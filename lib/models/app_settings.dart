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
  aiOnnx,
  fastFfmpeg;

  String get title {
    switch (this) {
      case VocalRemoverEngine.aiOnnx:
        return 'AI Vocal Remover (Offline)';
      case VocalRemoverEngine.fastFfmpeg:
        return 'Fast FFmpeg Filter';
    }
  }

  String get subtitle {
    switch (this) {
      case VocalRemoverEngine.aiOnnx:
        return 'បំបែក no_vocals.wav ក្នុង Isolate (គុណភាពខ្ពស់ • ប្រើ ONNX បើមាន)';
      case VocalRemoverEngine.fastFfmpeg:
        return 'លឿនបំផុត (pan=stereo|c0=c0-0.8*c1|c1=c1-0.8*c0)';
    }
  }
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
    this.vocalRemoverEngine = VocalRemoverEngine.aiOnnx,
    this.isDarkMode = true,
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
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final engineName = json['transcribeEngine'] as String? ?? 'sherpaOnnx';
    final engine = TranscribeEngine.values.firstWhere(
      (e) => e.name == engineName,
      orElse: () => TranscribeEngine.sherpaOnnx,
    );
    final vocalEngineName = json['vocalRemoverEngine'] as String? ?? 'aiOnnx';
    final vocalEngine = VocalRemoverEngine.values.firstWhere(
      (e) => e.name == vocalEngineName,
      orElse: () => VocalRemoverEngine.aiOnnx,
    );
    final exportName = json['defaultExportFormat'] as String? ?? 'original';
    final defaultExport = ExportFormat.values.firstWhere(
      (e) => e.name == exportName && e != ExportFormat.srtOnly,
      orElse: () => ExportFormat.original,
    );
    final rawKeys = json['geminiKeys'] as List<dynamic>? ?? const [];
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
    );
  }
}
