package com.onekey.vault

import android.app.Activity
import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import android.webkit.MimeTypeMap

class MainActivity : FlutterFragmentActivity() {
    private var pendingPicker: MethodChannel.Result? = null
    private var pendingPickerReturnsList = false
    private var pendingCameraFile: File? = null
    private var pendingCameraName: String? = null
    private var pendingNotificationResult: MethodChannel.Result? = null
    private val attachmentsChannelName = "onekey/attachments"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "onekey/security")
            .setMethodCallHandler { call, result ->
                if (call.method == "setSecureWindow") {
                    val secure = call.arguments as? Boolean ?: false
                    if (secure) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "onekey/drive_background")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "ensureNotificationPermission" -> ensureNotificationPermission(result)
                        "startTransfer" -> {
                            val token = call.argument<String>("accessToken")
                                ?: throw IllegalArgumentException("Google Drive authorization is missing.")
                            val folderId = call.argument<String>("folderId") ?: ""
                            val tasks = call.argument<List<Map<String, Any?>>>("tasks")
                                ?: emptyList()
                            val encodedTasks = JSONArray()
                            tasks.forEach { task ->
                                val jsonTask = JSONObject()
                                task.forEach { (key, value) -> jsonTask.put(key, value) }
                                encodedTasks.put(jsonTask)
                            }
                            val serviceIntent = Intent(this, DriveUploadService::class.java).apply {
                                action = DriveUploadService.ACTION_START
                                putExtra(DriveUploadService.EXTRA_ACCESS_TOKEN, token)
                                putExtra(DriveUploadService.EXTRA_FOLDER_ID, folderId)
                                putExtra(DriveUploadService.EXTRA_TASKS, encodedTasks.toString())
                            }
                            startForegroundService(serviceIntent)
                            result.success(null)
                        }
                        "getTransferState" -> result.success(DriveUploadService.readState(this))
                        "readTransferResults" -> result.success(DriveUploadService.readResults(this))
                        "ackTransferResults" -> {
                            val keys = call.argument<List<String>>("keys") ?: emptyList()
                            DriveUploadService.acknowledgeResults(this, keys)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("DRIVE_BACKGROUND_ERROR", error.message ?: "Could not start Drive work.", null)
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, attachmentsChannelName)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "pickImage" -> {
                            val camera = call.argument<Boolean>("camera") ?: false
                            if (camera) startCamera(result) else startPicker(result, imagePickerIntent(allowMultiple = false))
                        }
                        "pickImages" -> startPicker(result, imagePickerIntent(allowMultiple = true), returnList = true)
                        "pickDocument" -> startPicker(result, documentPickerIntent(allowMultiple = false))
                        "pickDocuments" -> startPicker(result, documentPickerIntent(allowMultiple = true), returnList = true)
                        "newAttachmentPath" -> {
                            val id = call.argument<String>("id") ?: UUID.randomUUID().toString()
                            val safeId = id.takeIf { it.matches(Regex("[A-Za-z0-9_-]{1,100}")) }
                                ?: UUID.randomUUID().toString()
                            val name = call.argument<String>("name") ?: "attachment"
                            val extension = name.substringAfterLast('.', "").lowercase()
                                .takeIf { it.matches(Regex("[a-z0-9]{1,10}")) }
                                ?: "bin"
                            result.success(File(attachmentDirectory(), "$safeId.$extension").absolutePath)
                        }
                        "openFile" -> openAttachment(call.argument<String>("path"), call.argument<String>("mimeType"), result)
                        "shareFile" -> shareAttachment(call.argument<String>("path"), call.argument<String>("mimeType"), result)
                        "deleteFile" -> {
                            val file = checkedAttachmentFile(call.argument<String>("path"))
                            result.success(file.delete() || !file.exists())
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("ATTACHMENT_ERROR", error.message ?: "Attachment action failed.", null)
                }
            }
    }

    private fun ensureNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        if (pendingNotificationResult != null) {
            result.error("NOTIFICATION_PERMISSION_PENDING", "Notification permission request is already open.", null)
            return
        }
        pendingNotificationResult = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS)
    }

    @Deprecated("Uses Android's permission callback for Android 13 notification consent.")
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_NOTIFICATIONS) return
        val callback = pendingNotificationResult ?: return
        pendingNotificationResult = null
        callback.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
    }

    private fun attachmentDirectory(): File = File(filesDir, "attachments").apply { mkdirs() }

    private fun imagePickerIntent(allowMultiple: Boolean): Intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
        addCategory(Intent.CATEGORY_OPENABLE)
        type = "image/*"
        putExtra(Intent.EXTRA_ALLOW_MULTIPLE, allowMultiple)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }

    private fun documentPickerIntent(allowMultiple: Boolean): Intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
        addCategory(Intent.CATEGORY_OPENABLE)
        type = "*/*"
        putExtra(Intent.EXTRA_ALLOW_MULTIPLE, allowMultiple)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }

    private fun startPicker(result: MethodChannel.Result, intent: Intent, returnList: Boolean = false) {
        if (pendingPicker != null) {
            result.error("PICKER_BUSY", "Another file picker is already open.", null)
            return
        }
        pendingPicker = result
        pendingPickerReturnsList = returnList
        startActivityForResult(Intent.createChooser(intent, "Choose a file"), REQUEST_PICKER)
    }

    private fun startCamera(result: MethodChannel.Result) {
        if (pendingPicker != null) {
            result.error("PICKER_BUSY", "Another file picker is already open.", null)
            return
        }
        val output = File(attachmentDirectory(), "${UUID.randomUUID()}.jpg")
        val outputUri = FileProvider.getUriForFile(this, "$packageName.fileprovider", output)
        val cameraIntent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
            putExtra(MediaStore.EXTRA_OUTPUT, outputUri)
            clipData = ClipData.newRawUri("One Key photo", outputUri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
        if (cameraIntent.resolveActivity(packageManager) == null) {
            result.error("NO_CAMERA", "No camera app is available on this phone.", null)
            return
        }
        pendingPicker = result
        pendingPickerReturnsList = false
        pendingCameraFile = output
        pendingCameraName = "${output.nameWithoutExtension}.jpg"
        startActivityForResult(Intent.createChooser(cameraIntent, "Take a photo"), REQUEST_CAMERA)
    }

    @Deprecated("Uses Android's activity result callback for compatibility with Android 8.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_PICKER && requestCode != REQUEST_CAMERA) return
        val callback = pendingPicker ?: return
        pendingPicker = null
        val returnList = pendingPickerReturnsList
        pendingPickerReturnsList = false
        try {
            if (resultCode != Activity.RESULT_OK) {
                pendingCameraFile?.delete()
                pendingCameraFile = null
                pendingCameraName = null
                callback.success(null)
                return
            }
            if (requestCode == REQUEST_CAMERA) {
                val photo = pendingCameraFile
                val name = pendingCameraName ?: "photo.jpg"
                pendingCameraFile = null
                pendingCameraName = null
                if (photo == null || !photo.exists() || photo.length() == 0L) {
                    callback.error("EMPTY_PHOTO", "The camera did not save the photo.", null)
                } else {
                    callback.success(fileMap(photo, name, "image/jpeg"))
                }
                return
            }
            val clip = data?.clipData
            val selectedUris = if (clip != null && clip.itemCount > 0) {
                (0 until clip.itemCount).map { index -> clip.getItemAt(index).uri }
            } else {
                listOfNotNull(data?.data)
            }
            if (selectedUris.isEmpty()) {
                callback.error("NO_FILE", "No file was selected.", null)
                return
            }
            val copiedFiles = mutableListOf<File>()
            try {
                val results = selectedUris.map { uri ->
                    val result = copySelectedUri(uri)
                    copiedFiles.add(File(result["path"] as String))
                    result
                }
                callback.success(if (returnList) results else results.first())
            } catch (error: Exception) {
                copiedFiles.forEach { it.delete() }
                throw error
            }
        } catch (error: Exception) {
            callback.error("FILE_COPY_FAILED", error.message ?: "Could not copy the selected file.", null)
        }
    }

    private fun copySelectedUri(uri: Uri): Map<String, Any> {
        val resolver = contentResolver
        val displayName = resolver.query(uri, null, null, null, null)?.use { cursor ->
            val column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (cursor.moveToFirst() && column >= 0) cursor.getString(column) else null
        } ?: "attachment"
        val safeName = displayName.substringAfterLast('/').substringAfterLast('\\')
            .replace(Regex("[^A-Za-z0-9._ -]"), "_").take(100).ifBlank { "attachment" }
        val extension = safeName.substringAfterLast('.', "")
        val storedName = if (extension.isBlank()) "${UUID.randomUUID()}_$safeName" else "${UUID.randomUUID()}.$extension"
        val output = File(attachmentDirectory(), storedName)
        try {
            resolver.openInputStream(uri)?.use { input ->
                FileOutputStream(output).use { destination -> input.copyTo(destination) }
            } ?: throw IllegalStateException("Android could not read the selected file.")
        } catch (error: Exception) {
            output.delete()
            throw error
        }
        val mime = resolver.getType(uri) ?: mimeFromName(safeName)
        return fileMap(output, safeName, mime)
    }

    private fun fileMap(file: File, visibleName: String, mime: String): Map<String, Any> = mapOf(
        "path" to file.absolutePath,
        "name" to visibleName,
        "mimeType" to mime,
        "sizeBytes" to file.length(),
    )

    private fun mimeFromName(name: String): String {
        val extension = name.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
    }

    private fun checkedAttachmentFile(path: String?): File {
        require(!path.isNullOrBlank()) { "Attachment path is missing." }
        val directory = attachmentDirectory().canonicalFile
        val file = File(path).canonicalFile
        require(file.path.startsWith(directory.path + File.separator)) { "Attachment path is outside One Key storage." }
        return file
    }

    private fun openAttachment(path: String?, mime: String?, result: MethodChannel.Result) {
        val file = checkedAttachmentFile(path)
        require(file.exists()) { "The file is not downloaded on this phone." }
        val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime?.takeIf { it.isNotBlank() } ?: "*/*")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            clipData = ClipData.newRawUri(file.name, uri)
        }
        startActivity(Intent.createChooser(intent, "Open with"))
        result.success(null)
    }

    private fun shareAttachment(path: String?, mime: String?, result: MethodChannel.Result) {
        val file = checkedAttachmentFile(path)
        require(file.exists()) { "The file is not downloaded on this phone." }
        val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mime?.takeIf { it.isNotBlank() } ?: "*/*"
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            clipData = ClipData.newRawUri(file.name, uri)
        }
        startActivity(Intent.createChooser(intent, "Share file"))
        result.success(null)
    }

    companion object {
        private const val REQUEST_PICKER = 7101
        private const val REQUEST_CAMERA = 7102
        private const val REQUEST_NOTIFICATIONS = 7103
    }
}
