enum SpeakerGender {
  male,
  female;

  String get khmerTag => this == SpeakerGender.male ? '[ប្រុស]' : '[ស្រី]';
  String get khmerLabel => this == SpeakerGender.male ? 'ប្រុស' : 'ស្រី';

  static SpeakerGender fromString(String? value) {
    final normalized = (value ?? '').toLowerCase().trim();
    if (normalized == 'female' ||
        normalized == 'f' ||
        normalized.contains('ស្រី')) {
      return SpeakerGender.female;
    }
    return SpeakerGender.male;
  }
}

class SrtSegment {
  final String id;
  final int index;
  final int startMs;
  final int endMs;
  final String originalText;
  final String khmerText;
  final SpeakerGender gender;
  final double speed; // 1.0x - 2.0x
  final String? ttsAudioPath;
  final int? ttsDurationMs;
  final bool isGeneratingTts;
  final String? errorMessage;

  const SrtSegment({
    required this.id,
    required this.index,
    required this.startMs,
    required this.endMs,
    required this.originalText,
    required this.khmerText,
    this.gender = SpeakerGender.male,
    this.speed = 1.0,
    this.ttsAudioPath,
    this.ttsDurationMs,
    this.isGeneratingTts = false,
    this.errorMessage,
  });

  int get durationMs => (endMs - startMs).clamp(100, 600000);

  String get displayText =>
      khmerText.trim().isNotEmpty ? khmerText : originalText;

  String get startTimecode => formatSrtTime(startMs);
  String get endTimecode => formatSrtTime(endMs);
  String get compactRange =>
      '${formatCompactTime(startMs)} – ${formatCompactTime(endMs)}';

  SrtSegment copyWith({
    String? id,
    int? index,
    int? startMs,
    int? endMs,
    String? originalText,
    String? khmerText,
    SpeakerGender? gender,
    double? speed,
    String? ttsAudioPath,
    bool clearTtsAudioPath = false,
    int? ttsDurationMs,
    bool? isGeneratingTts,
    String? errorMessage,
    bool clearError = false,
  }) {
    return SrtSegment(
      id: id ?? this.id,
      index: index ?? this.index,
      startMs: startMs ?? this.startMs,
      endMs: endMs ?? this.endMs,
      originalText: originalText ?? this.originalText,
      khmerText: khmerText ?? this.khmerText,
      gender: gender ?? this.gender,
      speed: (speed ?? this.speed).clamp(1.0, 2.0),
      ttsAudioPath:
          clearTtsAudioPath ? null : (ttsAudioPath ?? this.ttsAudioPath),
      ttsDurationMs: ttsDurationMs ?? this.ttsDurationMs,
      isGeneratingTts: isGeneratingTts ?? this.isGeneratingTts,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'index': index,
        'startMs': startMs,
        'endMs': endMs,
        'originalText': originalText,
        'khmerText': khmerText,
        'gender': gender.name,
        'speed': speed,
        'ttsAudioPath': ttsAudioPath,
        'ttsDurationMs': ttsDurationMs,
      };

  factory SrtSegment.fromJson(Map<String, dynamic> json) {
    return SrtSegment(
      id: json['id'] as String? ?? 'seg_${json['index'] ?? 0}',
      index: (json['index'] as num?)?.toInt() ?? 1,
      startMs: (json['startMs'] as num?)?.toInt() ?? 0,
      endMs: (json['endMs'] as num?)?.toInt() ?? 2000,
      originalText: json['originalText'] as String? ?? '',
      khmerText: json['khmerText'] as String? ?? '',
      gender: SpeakerGender.fromString(json['gender'] as String?),
      speed: ((json['speed'] as num?)?.toDouble() ?? 1.0).clamp(1.0, 2.0),
      ttsAudioPath: json['ttsAudioPath'] as String?,
      ttsDurationMs: (json['ttsDurationMs'] as num?)?.toInt(),
    );
  }

  static String formatSrtTime(int ms) {
    final clamped = ms < 0 ? 0 : ms;
    final hours = clamped ~/ 3600000;
    final minutes = (clamped % 3600000) ~/ 60000;
    final seconds = (clamped % 60000) ~/ 1000;
    final millis = clamped % 1000;
    return '${hours.toString().padLeft(2, '0')}:'
        '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')},'
        '${millis.toString().padLeft(3, '0')}';
  }

  static String formatCompactTime(int ms) {
    final clamped = ms < 0 ? 0 : ms;
    final hours = clamped ~/ 3600000;
    final minutes = (clamped % 3600000) ~/ 60000;
    final seconds = (clamped % 60000) ~/ 1000;
    final tenths = (clamped % 1000) ~/ 100;
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:'
          '${minutes.toString().padLeft(2, '0')}:'
          '${seconds.toString().padLeft(2, '0')}.$tenths';
    }
    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}.$tenths';
  }
}
