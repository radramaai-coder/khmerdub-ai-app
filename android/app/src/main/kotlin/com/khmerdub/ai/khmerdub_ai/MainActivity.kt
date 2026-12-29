package com.khmerdub.ai.khmerdub_ai

import android.content.ContentValues
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

class MainActivity : FlutterActivity() {
    companion object {
        private const val MEDIA_CHANNEL = "com.khmerdub.ai/media_store"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MEDIA_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "saveVideoToMovies" -> {
                        val sourcePath = call.argument<String>("sourcePath")
                        val fileName = call.argument<String>("fileName")
                        val albumName = call.argument<String>("albumName") ?: "KhmerDubAI"
                        if (sourcePath.isNullOrEmpty() || fileName.isNullOrEmpty()) {
                            result.error("INVALID_ARGS", "sourcePath and fileName are required", null)
                            return@setMethodCallHandler
                        }
                        Thread {
                            try {
                                val savedPath = saveVideoToPublicMovies(sourcePath, fileName, albumName)
                                runOnUiThread { result.success(savedPath) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("SAVE_FAILED", e.message ?: "MediaStore save error", null)
                                }
                            }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun saveVideoToPublicMovies(
        sourcePath: String,
        fileName: String,
        albumName: String
    ): String {
        val srcFile = File(sourcePath)
        if (!srcFile.exists() || srcFile.length() == 0L) {
            throw IllegalArgumentException("Source video does not exist: $sourcePath")
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = applicationContext.contentResolver
            val relativePath = "${Environment.DIRECTORY_MOVIES}/$albumName"
            val values = ContentValues().apply {
                put(MediaStore.Video.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                put(MediaStore.Video.Media.RELATIVE_PATH, relativePath)
                put(MediaStore.Video.Media.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Failed to create MediaStore entry")

            try {
                resolver.openOutputStream(uri)?.use { outStream ->
                    FileInputStream(srcFile).use { inStream ->
                        inStream.copyTo(outStream, bufferSize = 65536)
                    }
                } ?: throw IllegalStateException("Unable to open MediaStore output stream")

                val doneValues = ContentValues().apply {
                    put(MediaStore.Video.Media.IS_PENDING, 0)
                }
                resolver.update(uri, doneValues, null, null)
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
            return "Movies/$albumName/$fileName"
        } else {
            @Suppress("DEPRECATION")
            val moviesDir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES),
                albumName
            )
            if (!moviesDir.exists()) {
                moviesDir.mkdirs()
            }
            val dstFile = File(moviesDir, fileName)
            FileInputStream(srcFile).use { inStream ->
                FileOutputStream(dstFile).use { outStream ->
                    inStream.copyTo(outStream, bufferSize = 65536)
                }
            }
            MediaScannerConnection.scanFile(
                applicationContext,
                arrayOf(dstFile.absolutePath),
                arrayOf("video/mp4"),
                null
            )
            return dstFile.absolutePath
        }
    }
}
