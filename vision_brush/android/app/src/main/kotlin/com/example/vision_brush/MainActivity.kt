package com.example.vision_brush

import android.content.ContentValues
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "vision_brush/export"
        private const val EXPORT_FOLDER = "VisionBrushDatasets"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "writeJsonToDownloads" -> {
                        val fileName = call.argument<String>("fileName")
                        val content = call.argument<String>("content")

                        if (fileName.isNullOrBlank() || content == null) {
                            result.error(
                                "INVALID_ARGS",
                                "fileName and content are required",
                                null
                            )
                            return@setMethodCallHandler
                        }

                        try {
                            val savedPath = writeJsonToDownloads(fileName, content)
                            result.success(savedPath)
                        } catch (e: Exception) {
                            result.error("WRITE_FAILED", e.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun writeJsonToDownloads(fileName: String, content: String): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = applicationContext.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                put(MediaStore.Downloads.MIME_TYPE, "application/json")
                put(
                    MediaStore.Downloads.RELATIVE_PATH,
                    "${Environment.DIRECTORY_DOWNLOADS}/$EXPORT_FOLDER"
                )
                put(MediaStore.Downloads.IS_PENDING, 1)
            }

            val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
            val itemUri = resolver.insert(collection, values)
                ?: throw IOException("Failed to create MediaStore item for $fileName")

            resolver.openOutputStream(itemUri)?.use { stream ->
                stream.write(content.toByteArray(Charsets.UTF_8))
            } ?: throw IOException("Failed to open output stream for $fileName")

            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(itemUri, values, null, null)

            return "Downloads/$EXPORT_FOLDER/$fileName"
        }

        val downloadsDir = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS
        )
        val exportDir = File(downloadsDir, EXPORT_FOLDER)
        if (!exportDir.exists() && !exportDir.mkdirs()) {
            throw IOException("Failed to create export directory: ${exportDir.absolutePath}")
        }

        val file = File(exportDir, fileName)
        file.writeText(content)
        return file.absolutePath
    }
}
