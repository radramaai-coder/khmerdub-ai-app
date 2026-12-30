import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/app_settings.dart';
import '../models/batch_item.dart';
import '../models/gemini_key.dart';
import '../models/video_project.dart';
import '../providers/app_state.dart';
import '../services/storage_cleanup_service.dart';
import '../theme/app_theme.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  Future<void> _showAddKeyDialog(BuildContext context) async {
    final labelCtrl = TextEditingController();
    final keyCtrl = TextEditingController();

    final added = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppPalette.of(context).cardSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: AppPalette.of(context).border),
        ),
        title: const Text('បន្ថែម Gemini API Key'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: labelCtrl,
              decoration: const InputDecoration(
                labelText: 'ឈ្មោះ Key (ឧ. Key ទី ១)',
                hintText: 'Key ផ្ទាល់ខ្លួន ឬ Key បម្រុង',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: keyCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Gemini API Key',
                hintText: 'AIzaSy...',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('បោះបង់'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primaryStart,
            ),
            onPressed: () {
              if (keyCtrl.text.trim().isEmpty) return;
              Navigator.pop(ctx, true);
            },
            child: const Text('រក្សាទុក'),
          ),
        ],
      ),
    );

    if (added == true && context.mounted) {
      await context.read<AppState>().addGeminiApiKey(
            label: labelCtrl.text,
            apiKey: keyCtrl.text,
          );
    }
    labelCtrl.dispose();
    keyCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final settings = state.settings;

    final palette = AppPalette.of(context);
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
      children: [
        // 0. Theme Mode (Light / Dark)
        _SettingsSectionCard(
          icon: settings.isDarkMode
              ? Icons.dark_mode_rounded
              : Icons.light_mode_rounded,
          title: 'រូបរាងកម្មវិធី (Dark / Light Mode)',
          child: Row(
            children: [
              Expanded(
                child: Text(
                  settings.isDarkMode
                      ? 'ពណ៌ខ្មៅ (Dark Mode) • ងាយស្រួលមើលពេលយប់'
                      : 'ពណ៌ស (Light Mode) • ច្បាស់ស្រឡះពេលថ្ងៃ',
                  style: TextStyle(
                    fontSize: 12,
                    color: palette.textSecondary,
                  ),
                ),
              ),
              Switch(
                value: settings.isDarkMode,
                onChanged: state.setDarkMode,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // 1. Transcribe Engine (Sherpa-ONNX Offline vs Gemini AI Online)
        _SettingsSectionCard(
          icon: Icons.mic_rounded,
          title: 'ម៉ាស៊ីនស្រង់អត្ថបទ (Transcribe Engine)',
          child: Column(
            children: TranscribeEngine.values.map((engine) {
              final selected = settings.transcribeEngine == engine;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(13),
                  onTap: () => state.updateSettings(
                    settings.copyWith(transcribeEngine: engine),
                  ),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: selected
                          ? AppColors.primaryStart.withValues(alpha: 0.14)
                          : AppPalette.of(context).background,
                      borderRadius: BorderRadius.circular(13),
                      border: Border.all(
                        color: selected
                            ? AppColors.primaryStart
                            : AppPalette.of(context).border,
                        width: selected ? 1.5 : 1,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          selected
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_off_rounded,
                          color: selected
                              ? const Color(0xFFA78BFA)
                              : AppPalette.of(context).textMuted,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                engine.title,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  color: AppPalette.of(context).textPrimary,
                                ),
                              ),
                              Text(
                                engine.subtitle,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: AppPalette.of(context).textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        ),

        const SizedBox(height: 14),

        // 2. Translation (Pure Gemini API with gemini-3.1-flash-lite) + Multi-Key System
        _SettingsSectionCard(
          icon: Icons.key_rounded,
          title: 'ការបកប្រែ Gemini API & Multi-Key',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Active Gemini model banner
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: AppPalette.of(context).background,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppPalette.of(context).border),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.auto_awesome_rounded,
                      size: 18,
                      color: Color(0xFFA78BFA),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ម៉ូដែលបកប្រែ & ស្រង់អត្ថបទ',
                        style: TextStyle(
                          fontSize: 13,
                          color: AppPalette.of(context).textSecondary,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.primaryStart.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: AppColors.primaryStart.withValues(alpha: 0.5),
                        ),
                      ),
                      child: const Text(
                        AppSettings.geminiModel,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFC4B5FD),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),

              // Auto-Switch Key toggle
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Auto-Switch Key',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: AppPalette.of(context).textPrimary,
                          ),
                        ),
                        Text(
                          'ប្តូរ Key ស្វ័យប្រវត្តិពេលអស់ Credit ឬ Error (429, 403, 5xx)',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppPalette.of(context).textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: settings.autoSwitchKey,
                    onChanged: (val) => state.updateSettings(
                      settings.copyWith(autoSwitchKey: val),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              // Add Key + Reset Exhausted row
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _showAddKeyDialog(context),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFC4B5FD),
                        backgroundColor:
                            AppColors.primaryStart.withValues(alpha: 0.14),
                        side: BorderSide(
                          color: AppColors.primaryStart.withValues(alpha: 0.45),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(11),
                        ),
                      ),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text(
                        'បន្ថែម API Key',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  if (settings.geminiKeys
                      .any((k) => k.status == ApiKeyStatus.exhausted)) ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: state.resetExhaustedGeminiKeys,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.warning,
                        side: BorderSide(
                          color: AppColors.warning.withValues(alpha: 0.45),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(11),
                        ),
                      ),
                      icon: const Icon(Icons.refresh_rounded, size: 17),
                      label: const Text(
                        'Reset',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),

              if (settings.geminiKeys.isEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppPalette.of(context).background,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: AppPalette.of(context).border),
                  ),
                  child: Text(
                    'មិនទាន់មាន Gemini API Key ទេ។ ចុច «បន្ថែម API Key» ដើម្បីប្រើការបកប្រែខ្មែរ។',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: AppPalette.of(context).textSecondary,
                    ),
                  ),
                )
              else
                ...settings.geminiKeys.map(
                  (keyItem) => Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _GeminiKeyRow(
                      item: keyItem,
                      onDelete: () => state.deleteGeminiApiKey(keyItem.id),
                    ),
                  ),
                ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // 3. Khmer Edge TTS Voices
        _SettingsSectionCard(
          icon: Icons.record_voice_over_rounded,
          title: 'សំឡេង Edge TTS ខ្មែរ (Keep-Alive 2–3x + Cache)',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'សំឡេងប្រុស [ប្រុស]',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: AppPalette.of(context).textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              DropdownButtonFormField<String>(
                initialValue: AppSettings.maleVoices
                        .any((v) => v.id == settings.maleVoice)
                    ? settings.maleVoice
                    : AppSettings.maleVoices.first.id,
                dropdownColor: AppPalette.of(context).cardSurfaceElevated,
                isExpanded: true,
                items: AppSettings.maleVoices
                    .map(
                      (v) => DropdownMenuItem(
                        value: v.id,
                        child: Text(
                          v.displayName,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (val) {
                  if (val != null) {
                    state.updateSettings(settings.copyWith(maleVoice: val));
                  }
                },
              ),
              const SizedBox(height: 12),
              Text(
                'សំឡេងស្រី [ស្រី]',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: AppPalette.of(context).textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              DropdownButtonFormField<String>(
                initialValue: AppSettings.femaleVoices
                        .any((v) => v.id == settings.femaleVoice)
                    ? settings.femaleVoice
                    : AppSettings.femaleVoices.first.id,
                dropdownColor: AppPalette.of(context).cardSurfaceElevated,
                isExpanded: true,
                items: AppSettings.femaleVoices
                    .map(
                      (v) => DropdownMenuItem(
                        value: v.id,
                        child: Text(
                          v.displayName,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (val) {
                  if (val != null) {
                    state.updateSettings(settings.copyWith(femaleVoice: val));
                  }
                },
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'TTS Cache៖ ${(state.ttsCacheBytes / (1024 * 1024)).toStringAsFixed(2)} MB',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppPalette.of(context).textSecondary,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      final count = await state.clearTtsCache();
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('បានសម្អាត TTS Cache ($count ឯកសារ)'),
                        ),
                      );
                    },
                    icon: const Icon(Icons.cleaning_services_rounded, size: 15),
                    label: const Text('សម្អាត Cache'),
                  ),
                ],
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // 4. Auto Toggles & Default Export Format
        _SettingsSectionCard(
          icon: Icons.tune_rounded,
          title: 'ការកំណត់ស្វ័យប្រវត្តិ & ទម្រង់ Export ដើម',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'លុបសំឡេងដើមពេល Export',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          'បិទសំឡេងនិយាយដើមដោយស្វ័យប្រវត្តិពេល Export វីដេអូ',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppPalette.of(context).textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: settings.removeOriginalVoiceOnExport,
                    onChanged: (val) => state.updateSettings(
                      settings.copyWith(removeOriginalVoiceOnExport: val),
                    ),
                  ),
                ],
              ),
              const Divider(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'តម្រឹមល្បឿនសំឡេងត្រូវមាត់តួអង្គ (រក្សា Pitch)',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          'ប្រើ FFmpeg atempo / Edge TTS rate ដើម្បីរក្សា Pitch ធម្មជាតិ',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppPalette.of(context).textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: settings.alignSpeechSpeedPreservePitch,
                    onChanged: (val) => state.updateSettings(
                      settings.copyWith(alignSpeechSpeedPreservePitch: val),
                    ),
                  ),
                ],
              ),
              const Divider(height: 20),
              Text(
                'របៀបសំឡេងដើមគោល (Default Audio Mode)',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: AppPalette.of(context).textSecondary,
                ),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<OriginalAudioMode>(
                initialValue: settings.defaultOriginalAudioMode,
                dropdownColor: AppPalette.of(context).cardSurfaceElevated,
                isExpanded: true,
                decoration: const InputDecoration(
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                items: OriginalAudioMode.values
                    .map(
                      (mode) => DropdownMenuItem<OriginalAudioMode>(
                        value: mode,
                        child: Text(
                          mode.title,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (mode) {
                  if (mode == null) return;
                  state.updateSettings(
                    settings.copyWith(defaultOriginalAudioMode: mode),
                  );
                },
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'រង់ចាំមុនភ្លេងដើមឡើងវិញ 100% (Max 1.0s)',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: AppPalette.of(context).textPrimary,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.primaryStart.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${(settings.speechRestoreDelayMs / 1000.0).toStringAsFixed(2)}s',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: AppPalette.of(context).isDark
                            ? const Color(0xFFE9D5FF)
                            : AppColors.primaryStart,
                      ),
                    ),
                  ),
                ],
              ),
              Slider(
                value: settings.speechRestoreDelayMs.toDouble(),
                min: 0,
                max: 1000,
                divisions: 20,
                label:
                    '${(settings.speechRestoreDelayMs / 1000.0).toStringAsFixed(2)}s',
                onChanged: (val) => state.updateSettings(
                  settings.copyWith(speechRestoreDelayMs: val.round()),
                ),
              ),
              Text(
                'ពេលតួអង្គនិយាយ សំឡេងដើមបិទដល់ 0% • ហួសកន្លែងនិយាយ រង់ចាំ ${(settings.speechRestoreDelayMs / 1000.0).toStringAsFixed(2)} វិនាទី ទើបភ្លេងដើមឡើងវិញ 100%។',
                style: TextStyle(
                  fontSize: 11,
                  color: AppPalette.of(context).textSecondary,
                ),
              ),
              const Divider(height: 20),
              Text(
                'ទម្រង់ Export ដើម (រក្សាទំហំដើម លឿនបំផុត)',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: AppPalette.of(context).textSecondary,
                ),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<ExportFormat>(
                initialValue: settings.defaultExportFormat,
                dropdownColor: AppPalette.of(context).cardSurfaceElevated,
                isExpanded: true,
                items: const [
                  ExportFormat.hd1080,
                  ExportFormat.hd720,
                  ExportFormat.original,
                ]
                    .map(
                      (fmt) => DropdownMenuItem(
                        value: fmt,
                        child: Text(
                          fmt.title,
                          style: const TextStyle(fontSize: 13.5),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (val) {
                  if (val != null) {
                    state.updateSettings(
                      settings.copyWith(defaultExportFormat: val),
                    );
                  }
                },
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // 5. Local AI Models Manager (Sherpa-ONNX, Gender AI & Vocal Remover)
        _SettingsSectionCard(
          icon: Icons.memory_rounded,
          title: 'គ្រប់គ្រង Local AI Models (arm64-v8a)',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.primaryStart.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: AppColors.primaryStart.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.auto_fix_high_rounded,
                      color: AppColors.primaryStart,
                      size: 16,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Vocal Remover: UVR-MDX-NET-Inst_HQ_3.onnx (Background Isolate)',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: AppPalette.of(context).textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              ...state.localModels.map(
                (model) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _LocalModelCard(
                    model: model,
                    onDownload: model.id == 'sherpa_onnx'
                        ? () async {
                            try {
                              await state.downloadSherpaOnnxModel();
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('ទាញយក SenseVoice HD + Silero VAD រួចរាល់!'),
                                  backgroundColor: AppColors.success,
                                ),
                              );
                            } catch (e) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text('ទាញយកបរាជ័យ៖ $e'),
                                  backgroundColor: AppColors.danger,
                                ),
                              );
                            }
                          }
                        : (model.id == 'vocal_remover'
                            ? () async {
                                try {
                                  await state.downloadVocalRemoverModel();
                                  if (!context.mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('ទាញយក UVR-MDX-NET-Inst_HQ_3.onnx រួចរាល់!'),
                                      backgroundColor: AppColors.success,
                                    ),
                                  );
                                } catch (e) {
                                  if (!context.mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text('ទាញយក UVR-MDX-NET-Inst_HQ_3.onnx បរាជ័យ៖ $e'),
                                      backgroundColor: AppColors.danger,
                                    ),
                                  );
                                }
                              }
                            : null),
                    onImport: model.id == 'sherpa_onnx'
                        ? () => state.importSherpaOnnxModelFiles()
                        : (model.id == 'vocal_remover'
                            ? () => state.importVocalRemoverModelFile()
                            : null),
                    onDelete: model.id == 'sherpa_onnx' && model.isInstalled
                        ? () => state.deleteSherpaOnnxModel()
                        : (model.id == 'vocal_remover' && model.isInstalled
                            ? () => state.deleteVocalRemoverModel()
                            : null),
                  ),
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 16),

        // 6. STORAGE • Temporary files cleanup card (cleans invisible deleted/orphaned working files!)
        const Padding(
          padding: EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'STORAGE',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.1,
              color: Color(0xFFA78BFA),
            ),
          ),
        ),
        _StorageCleanupCard(
          report: state.storageUsage,
          isCleaning: state.isCleaningStorage,
          onClean: () async {
            final result = await state.cleanTemporaryFiles();
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  result.deletedFiles > 0
                      ? 'បានសម្អាត ${result.deletedFiles} ឯកសារ (${StorageUsageReport.formatBytes(result.freedBytes)}) រួចរាល់!'
                      : 'មិនមានឯកសារបណ្តោះអាសន្នត្រូវសម្អាតទេ',
                ),
                backgroundColor: AppColors.success,
              ),
            );
          },
        ),
      ],
    );
  }
}

class _SettingsSectionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget child;

  const _SettingsSectionCard({
    required this.icon,
    required this.title,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.cardSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: AppColors.primaryStart, size: 17),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          child,
        ],
      ),
    );
  }
}

class _GeminiKeyRow extends StatelessWidget {
  final GeminiApiKey item;
  final VoidCallback onDelete;

  const _GeminiKeyRow({
    required this.item,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final badgeColor = switch (item.status) {
      ApiKeyStatus.active => AppColors.success,
      ApiKeyStatus.inUse => const Color(0xFFA78BFA),
      ApiKeyStatus.exhausted => AppColors.danger,
    };

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      decoration: BoxDecoration(
        color: AppPalette.of(context).background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: item.status == ApiKeyStatus.inUse
              ? AppColors.primaryStart.withValues(alpha: 0.6)
              : AppPalette.of(context).border,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: badgeColor.withValues(alpha: 0.5),
                        ),
                      ),
                      child: Text(
                        item.status.label,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: badgeColor,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  item.lastError != null
                      ? '${item.maskedKey} • ${item.lastError}'
                      : item.maskedKey,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: AppPalette.of(context).textSecondary,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'លុប Key',
            onPressed: onDelete,
            icon: const Icon(
              Icons.delete_outline_rounded,
              color: Color(0xFFF87171),
              size: 20,
            ),
          ),
        ],
      ),
    );
  }
}

class _LocalModelCard extends StatelessWidget {
  final LocalModelStatus model;
  final VoidCallback? onDownload;
  final VoidCallback? onImport;
  final VoidCallback? onDelete;

  const _LocalModelCard({
    required this.model,
    this.onDownload,
    this.onImport,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final badgeColor = model.isInstalled ? AppColors.success : AppColors.warning;

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppPalette.of(context).background,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppPalette.of(context).border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  model.name,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: AppPalette.of(context).textPrimary,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: badgeColor.withValues(alpha: 0.45)),
                ),
                child: Text(
                  model.isInstalled
                      ? 'ត្រៀមរួច (${model.formattedSize})'
                      : 'មិនទាន់ដំឡើង',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            model.description,
            style: TextStyle(
              fontSize: 12,
              color: AppPalette.of(context).textSecondary,
            ),
          ),
          if (model.isDownloading) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: model.downloadProgress.clamp(0.02, 1.0),
                minHeight: 6,
                backgroundColor: AppPalette.of(context).border,
                valueColor: const AlwaysStoppedAnimation<Color>(
                  AppColors.primaryStart,
                ),
              ),
            ),
          ] else if (onDownload != null || onImport != null || onDelete != null) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (onDownload != null &&
                    (model.id == 'vocal_remover'
                        ? !model.isInstalled
                        : (!model.isInstalled || !model.builtInFallbackReady)))
                  OutlinedButton.icon(
                    onPressed: onDownload,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppPalette.of(context).isDark
                          ? const Color(0xFFC4B5FD)
                          : AppColors.primaryStart,
                      side: BorderSide(
                        color: AppColors.primaryStart.withValues(alpha: 0.5),
                      ),
                    ),
                    icon: const Icon(Icons.download_rounded, size: 17),
                    label: Text(
                      model.id == 'vocal_remover'
                          ? 'ទាញយក UVR-MDX-NET-Inst_HQ_3.onnx (~63.7 MB)'
                          : (model.isInstalled
                              ? 'Upgrade ទៅ SenseVoice HD (~228MB • ច្បាស់ជាង 5x)'
                              : 'ទាញយក SenseVoice HD (~228MB • ច្បាស់បំផុត)'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                if (onImport != null)
                  OutlinedButton.icon(
                    onPressed: onImport,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppPalette.of(context).textPrimary,
                      side: BorderSide(color: AppPalette.of(context).border),
                    ),
                    icon: const Icon(Icons.folder_open_rounded, size: 17),
                    label: const Text(
                      'នាំចូល .onnx',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                if (onDelete != null)
                  OutlinedButton.icon(
                    onPressed: onDelete,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFFFCA5A5),
                      side: BorderSide(
                        color: AppColors.danger.withValues(alpha: 0.45),
                      ),
                    ),
                    icon: const Icon(Icons.delete_outline_rounded, size: 17),
                    label: const Text(
                      'លុប Model',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _StorageCleanupCard extends StatelessWidget {
  final StorageUsageReport report;
  final bool isCleaning;
  final Future<void> Function() onClean;

  const _StorageCleanupCard({
    required this.report,
    required this.isCleaning,
    required this.onClean,
  });

  @override
  Widget build(BuildContext context) {
    final tempLabel = StorageUsageReport.formatBytes(report.temporaryBytes);
    final savedLabel = StorageUsageReport.formatBytes(report.savedAppDataBytes);

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppPalette.of(context).cardSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppPalette.of(context).border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: const Color(0xFF0D9488).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: const Color(0xFF14B8A6).withValues(alpha: 0.35),
                  ),
                ),
                child: const Icon(
                  Icons.cleaning_services_rounded,
                  color: Color(0xFF2DD4BF),
                  size: 24,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Temporary files (ឯកសារបណ្តោះអាសន្ន)',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: AppPalette.of(context).textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      tempLabel,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFFC4B5FD),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Saved app data: $savedLabel',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: AppPalette.of(context).textSecondary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'រួមមានគម្រោងសកម្ម, Batch, វីដេអូ Merge និងម៉ូដែល AI។',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppPalette.of(context).textMuted,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            'សម្អាតឯកសារបណ្តោះអាសន្ន និងឯកសារដែលបានលុបចេញតែលាក់ទុកក្នុងម៉ាស៊ីន (Cache, WAV, TTS, វីដេអូបណ្តោះអាសន្ន)។ គម្រោងសកម្ម និងវីដេអូដែលរក្សាទុកក្នុង Gallery នឹងមិនត្រូវបានលុបឡើយ។',
            style: TextStyle(
              fontSize: 12,
              color: AppPalette.of(context).textSecondary,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: OutlinedButton.icon(
              onPressed: isCleaning ? null : onClean,
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFFC4B5FD),
                backgroundColor:
                    AppColors.primaryStart.withValues(alpha: 0.08),
                side: BorderSide(
                  color: AppColors.primaryStart.withValues(alpha: 0.55),
                  width: 1.2,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              icon: isCleaning
                  ? const SizedBox(
                      width: 17,
                      height: 17,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Color(0xFFC4B5FD),
                      ),
                    )
                  : const Icon(Icons.delete_sweep_rounded, size: 20),
              label: Text(
                isCleaning
                    ? 'កំពុងសម្អាតឯកសារបណ្តោះអាសន្ន...'
                    : 'Clean temporary files',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
