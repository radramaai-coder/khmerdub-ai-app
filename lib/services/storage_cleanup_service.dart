import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/video_project.dart';

class StorageUsageReport {
  final int temporaryBytes;
  final int savedAppDataBytes;
  final int temporaryFileCount;

  const StorageUsageReport({
    this.temporaryBytes = 0,
    this.savedAppDataBytes = 0,
    this.temporaryFileCount = 0,
  });

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    const kb = 1024.0;
    const mb = kb * 1024.0;
    const gb = mb * 1024.0;
    if (bytes >= gb) {
      return '${(bytes / gb).toStringAsFixed(2)} GB';
    }
    if (bytes >= mb) {
      return '${(bytes / mb).toStringAsFixed(1)} MB';
    }
    return '${(bytes / kb).toStringAsFixed(0)} KB';
  }
}

class StorageCleanupResult {
  final int deletedFiles;
  final int freedBytes;

  const StorageCleanupResult({
    required this.deletedFiles,
    required this.freedBytes,
  });
}

/// Inspects and safely cleans invisible temporary/orphaned working files
/// (TTS cache, 16kHz WAV cache, FFmpeg dub chunks, orphaned `file_picker`
/// video copies, orphaned internal exports & thumbnails) WITHOUT removing
/// active projects, local AI models, or videos saved to the phone Gallery.
class StorageCleanupService {
  /// Builds the set of canonicalized file paths actively referenced by
  /// [activeProjects] so cleanup NEVER deletes files needed by active projects.
  static Set<String> collectProtectedPaths(List<VideoProject> activeProjects) {
    final protected = <String>{};
    void addPath(String? path) {
      if (path != null && path.trim().isNotEmpty) {
        protected.add(p.normalize(path.trim()));
      }
    }

    for (final proj in activeProjects) {
      addPath(proj.videoPath);
      addPath(proj.thumbnailPath);
      addPath(proj.previewVideoPath);
      addPath(proj.exportedVideoPath);
      addPath(proj.exportedSrtPath);
      addPath(proj.checkpoint.extractedWavPath);
      addPath(proj.checkpoint.noVocalsWavPath);
      for (final seg in proj.segments) {
        addPath(seg.ttsAudioPath);
      }
    }
    return protected;
  }

  /// Calculates live storage sizes for safe-to-delete orphaned temporary files
  /// vs protected saved app data (active projects, batch items, TTS/WAV used by
  /// active projects, exports, and local AI models).
  Future<StorageUsageReport> inspectStorage(
    List<VideoProject> activeProjects, {
    Directory? tempDirOverride,
    Directory? docsDirOverride,
  }) async {
    final tempDir = tempDirOverride ?? await getTemporaryDirectory();
    final docsDir = docsDirOverride ?? await getApplicationDocumentsDirectory();
    final protected = collectProtectedPaths(activeProjects);

    int tempBytes = 0;
    int tempFiles = 0;
    int savedBytes = 0;

    // 1. Temporary/cache directory: ONLY unreferenced orphaned files from videos
    //    the user already manually deleted are counted as temporary/cleanable.
    //    Every file referenced by an active project or batch item is ALWAYS protected.
    if (await tempDir.exists()) {
      await for (final entity in tempDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final size = await _safeLength(entity);
        final normPath = p.normalize(entity.path);

        if (protected.contains(normPath)) {
          savedBytes += size;
        } else {
          tempBytes += size;
          tempFiles++;
        }
      }
    }

    // 2. Documents directory:
    //    - models/: ALWAYS protected saved app data (Sherpa-ONNX / Silero VAD / Gender AI / Vocal Remover)
    //    - exports/ & thumbnails/: protected if referenced by ANY active project/batch item,
    //      otherwise invisible orphaned junk from deleted projects -> temporary!
    if (await docsDir.exists()) {
      await for (final entity in docsDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final size = await _safeLength(entity);
        final normPath = p.normalize(entity.path);
        final rel = p.relative(normPath, from: docsDir.path);

        final isPartFile = normPath.endsWith('.part');
        final isOrphanableSubdir =
            rel.startsWith('exports${p.separator}') ||
            rel.startsWith('thumbnails${p.separator}') ||
            rel.startsWith('khmerdub_preview${p.separator}') ||
            rel.startsWith('khmerdub_wav_cache${p.separator}') ||
            rel.startsWith('khmerdub_tts_cache${p.separator}');

        if (isPartFile) {
          tempBytes += size;
          tempFiles++;
        } else if (isOrphanableSubdir && !protected.contains(normPath)) {
          tempBytes += size;
          tempFiles++;
        } else {
          savedBytes += size;
        }
      }
    }

    return StorageUsageReport(
      temporaryBytes: tempBytes,
      savedAppDataBytes: savedBytes,
      temporaryFileCount: tempFiles,
    );
  }

  /// Safely deletes ONLY orphaned unused temporary files from already-deleted
  /// videos. Active projects, batch queue videos, their cached WAV/TTS/preview
  /// clips, installed AI models, and Gallery videos are NEVER deleted.
  Future<StorageCleanupResult> cleanTemporaryFiles(
    List<VideoProject> activeProjects, {
    Directory? tempDirOverride,
    Directory? docsDirOverride,
  }) async {
    final tempDir = tempDirOverride ?? await getTemporaryDirectory();
    final docsDir = docsDirOverride ?? await getApplicationDocumentsDirectory();
    final protected = collectProtectedPaths(activeProjects);

    int deletedCount = 0;
    int freedBytes = 0;

    Future<void> tryDeleteFile(File f) async {
      final size = await _safeLength(f);
      try {
        await f.delete();
        deletedCount++;
        freedBytes += size;
      } catch (_) {}
    }

    // 1. Clean ONLY unreferenced orphaned files in temporary/cache directory
    if (await tempDir.exists()) {
      await for (final entity in tempDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final normPath = p.normalize(entity.path);
        if (protected.contains(normPath)) {
          continue; // Strictly preserve ALL files used by active projects/batch items!
        }
        await tryDeleteFile(entity);
      }
    }

    // 2. Clean ONLY orphaned exports, thumbnails, caches (from manually deleted videos) and .part files
    if (await docsDir.exists()) {
      await for (final entity in docsDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final normPath = p.normalize(entity.path);
        final rel = p.relative(normPath, from: docsDir.path);

        final isPartFile = normPath.endsWith('.part');
        final isOrphanableSubdir =
            rel.startsWith('exports${p.separator}') ||
            rel.startsWith('thumbnails${p.separator}') ||
            rel.startsWith('khmerdub_preview${p.separator}') ||
            rel.startsWith('khmerdub_wav_cache${p.separator}') ||
            rel.startsWith('khmerdub_tts_cache${p.separator}');

        if (isPartFile || (isOrphanableSubdir && !protected.contains(normPath))) {
          await tryDeleteFile(entity);
        }
      }
    }

    return StorageCleanupResult(
      deletedFiles: deletedCount,
      freedBytes: freedBytes,
    );
  }

  Future<int> _safeLength(File f) async {
    try {
      return await f.length();
    } catch (_) {
      return 0;
    }
  }
}
