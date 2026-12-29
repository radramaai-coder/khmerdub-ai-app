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
      addPath(proj.exportedVideoPath);
      addPath(proj.exportedSrtPath);
      for (final seg in proj.segments) {
        addPath(seg.ttsAudioPath);
      }
    }
    return protected;
  }

  /// Calculates live storage sizes for safe-to-delete temporary/orphaned files
  /// vs protected saved app data (active projects, exports, local AI models).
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

    // 1. Temporary/cache directory: WAV cache, TTS cache, dub chunks, concat files,
    //    orphaned file_picker video copies, and leftover .part downloads.
    if (await tempDir.exists()) {
      await for (final entity in tempDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final size = await _safeLength(entity);
        final normPath = p.normalize(entity.path);
        final rel = p.relative(normPath, from: tempDir.path);
        final inFilePicker = rel == 'file_picker' ||
            rel.startsWith('file_picker${p.separator}');

        if (inFilePicker && protected.contains(normPath)) {
          savedBytes += size;
        } else if (protected.contains(normPath)) {
          // Active project still referencing a cached TTS audio clip: still cleanable
          // if inside khmerdub_tts_cache or wav cache? Keep non-referenced cleanable,
          // and mark TTS/WAV caches as temporary (always regenerable!).
          final isRegenerableCache =
              rel.startsWith('khmerdub_tts_cache${p.separator}') ||
              rel.startsWith('khmerdub_wav_cache${p.separator}');
          if (isRegenerableCache) {
            tempBytes += size;
            tempFiles++;
          } else {
            savedBytes += size;
          }
        } else {
          tempBytes += size;
          tempFiles++;
        }
      }
    }

    // 2. Documents directory:
    //    - models/: ALWAYS protected saved app data (Sherpa-ONNX / Silero VAD / Gender AI)
    //    - exports/ & thumbnails/: protected if referenced by an active project,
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
            rel.startsWith('thumbnails${p.separator}');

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

  /// Safely deletes all temporary & orphaned files while preserving active
  /// projects, installed AI models, and videos already saved to the Gallery.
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

    // 1. Clean temporary/cache directory safely
    if (await tempDir.exists()) {
      await for (final entity in tempDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final normPath = p.normalize(entity.path);
        final rel = p.relative(normPath, from: tempDir.path);
        final inFilePicker = rel == 'file_picker' ||
            rel.startsWith('file_picker${p.separator}');
        final isRegenerableCache =
            rel.startsWith('khmerdub_tts_cache${p.separator}') ||
            rel.startsWith('khmerdub_wav_cache${p.separator}');

        if (inFilePicker && protected.contains(normPath)) {
          continue; // Never delete a video actively open in a project!
        }
        if (protected.contains(normPath) && !isRegenerableCache) {
          continue;
        }
        await tryDeleteFile(entity);
      }
    }

    // 2. Clean orphaned internal exports, orphaned thumbnails, and .part files
    if (await docsDir.exists()) {
      await for (final entity in docsDir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final normPath = p.normalize(entity.path);
        final rel = p.relative(normPath, from: docsDir.path);

        final isPartFile = normPath.endsWith('.part');
        final isOrphanableSubdir =
            rel.startsWith('exports${p.separator}') ||
            rel.startsWith('thumbnails${p.separator}');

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
