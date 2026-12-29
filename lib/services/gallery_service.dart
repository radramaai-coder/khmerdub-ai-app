import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:path/path.dart' as p;

/// Saves exported videos directly to the public Android Gallery (`Movies/KhmerDubAI/`)
/// using Android's `MediaStore` MethodChannel (with automatic `gal` fallback)
/// and triggers a MediaStore scan immediately so videos appear in Gallery/Photos.
class GalleryService {
  static const MethodChannel _mediaStoreChannel =
      MethodChannel('com.khmerdub.ai/media_store');
  static const String albumName = 'KhmerDubAI';

  /// Copies [videoPath] into `Movies/KhmerDubAI/<fileName>` and registers it
  /// with Android MediaStore. Returns a clean user-facing saved path.
  Future<String> saveVideoToGallery(String videoPath) async {
    final file = File(videoPath);
    if (!await file.exists()) {
      throw Exception('រកមិនឃើញឯកសារវីដេអូសម្រាប់រក្សាទុកក្នុង Gallery');
    }

    final fileName = p.basename(videoPath);

    if (!kIsWeb && Platform.isAndroid) {
      // 1. Prefer native Android MediaStore -> saves directly into Movies/KhmerDubAI/
      //    and immediately triggers MediaStore indexing!
      try {
        final savedPath = await _mediaStoreChannel.invokeMethod<String>(
          'saveVideoToMovies',
          <String, dynamic>{
            'sourcePath': videoPath,
            'fileName': fileName,
            'albumName': albumName,
          },
        );
        if (savedPath != null && savedPath.isNotEmpty) {
          return savedPath;
        }
      } catch (_) {
        // Fall through to `gal` package below.
      }
    }

    // 2. Fallback via `gal` package (handles permissions & gallery album registration).
    try {
      await Gal.putVideo(videoPath, album: albumName);
      return 'Gallery/$albumName/$fileName';
    } catch (_) {
      // If running on unsupported desktop/test host, keep original local path.
      return videoPath;
    }
  }
}
