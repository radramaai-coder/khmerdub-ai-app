enum ApiKeyStatus {
  active,
  inUse,
  exhausted;

  String get label {
    switch (this) {
      case ApiKeyStatus.active:
        return 'Active';
      case ApiKeyStatus.inUse:
        return 'In Use';
      case ApiKeyStatus.exhausted:
        return 'Exhausted';
    }
  }
}

class GeminiApiKey {
  final String id;
  final String label;
  final String apiKey;
  final ApiKeyStatus status;
  final String? lastError;
  final DateTime? lastUsedAt;
  final DateTime? exhaustedAt;

  const GeminiApiKey({
    required this.id,
    required this.label,
    required this.apiKey,
    this.status = ApiKeyStatus.active,
    this.lastError,
    this.lastUsedAt,
    this.exhaustedAt,
  });

  String get maskedKey {
    final trimmed = apiKey.trim();
    if (trimmed.length <= 10) return '••••••••';
    return '${trimmed.substring(0, 6)}••••••${trimmed.substring(trimmed.length - 4)}';
  }

  /// Returns true when an exhausted key's cooldown period has elapsed and it
  /// can be automatically refreshed back to [ApiKeyStatus.active].
  bool isCooldownElapsed([DateTime? now]) {
    if (status != ApiKeyStatus.exhausted) return false;
    final current = now ?? DateTime.now();
    final refTime = exhaustedAt ?? lastUsedAt;
    if (refTime == null) return true;
    final err = lastError ?? '';
    final cooldown = err.contains('5')
        ? const Duration(seconds: 15)
        : const Duration(seconds: 60);
    return current.difference(refTime) >= cooldown;
  }

  GeminiApiKey copyWith({
    String? id,
    String? label,
    String? apiKey,
    ApiKeyStatus? status,
    String? lastError,
    bool clearError = false,
    DateTime? lastUsedAt,
    DateTime? exhaustedAt,
    bool clearExhaustedAt = false,
  }) {
    return GeminiApiKey(
      id: id ?? this.id,
      label: label ?? this.label,
      apiKey: apiKey ?? this.apiKey,
      status: status ?? this.status,
      lastError: clearError ? null : (lastError ?? this.lastError),
      lastUsedAt: lastUsedAt ?? this.lastUsedAt,
      exhaustedAt:
          clearExhaustedAt ? null : (exhaustedAt ?? this.exhaustedAt),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'apiKey': apiKey,
        'status': status.name,
        'lastError': lastError,
        'lastUsedAt': lastUsedAt?.toIso8601String(),
        'exhaustedAt': exhaustedAt?.toIso8601String(),
      };

  factory GeminiApiKey.fromJson(Map<String, dynamic> json) {
    final statusName = json['status'] as String? ?? 'active';
    final status = ApiKeyStatus.values.firstWhere(
      (s) => s.name == statusName,
      orElse: () => ApiKeyStatus.active,
    );
    return GeminiApiKey(
      id: json['id'] as String? ?? '',
      label: json['label'] as String? ?? 'Gemini Key',
      apiKey: json['apiKey'] as String? ?? '',
      status: status,
      lastError: json['lastError'] as String?,
      lastUsedAt: json['lastUsedAt'] != null
          ? DateTime.tryParse(json['lastUsedAt'] as String)
          : null,
      exhaustedAt: json['exhaustedAt'] != null
          ? DateTime.tryParse(json['exhaustedAt'] as String)
          : null,
    );
  }
}
