package com.onekey.vault

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Keeps user-started Drive uploads and cleanup alive while One Key is backgrounded. */
class DriveUploadService : Service() {
    private val executor = Executors.newSingleThreadExecutor()
    @Volatile private var isProcessing = false

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startInForeground("Preparing Drive backup…", 0, 0, 0, true)
        if (intent?.action == ACTION_START) {
            val token = intent.getStringExtra(EXTRA_ACCESS_TOKEN)
            val folderId = intent.getStringExtra(EXTRA_FOLDER_ID).orEmpty()
            val tasks = intent.getStringExtra(EXTRA_TASKS).orEmpty()
            if (token.isNullOrBlank() || tasks.isBlank()) {
                stopSelf(startId)
                return START_NOT_STICKY
            }
            val encryptedToken = encryptToken(token)
            preferences().edit()
                .putString(KEY_TOKEN, encryptedToken)
                .putString(KEY_FOLDER_ID, folderId)
                .putString(KEY_TASKS, tasks)
                .putBoolean(KEY_ACTIVE, true)
                .apply()
        }

        synchronized(this) {
            if (!isProcessing) {
                isProcessing = true
                executor.execute { processQueue(startId) }
            }
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        executor.shutdownNow()
        super.onDestroy()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        setState(
            false,
            0,
            0,
            "",
            0,
            "Drive work paused by Android. Reopen One Key to continue.",
        )
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(startId)
    }

    private fun processQueue(startId: Int) {
        var uploaded = 0
        var removed = 0
        var failed = 0
        try {
            val prefs = preferences()
            val token = decryptToken(prefs.getString(KEY_TOKEN, null))
            val folderId = prefs.getString(KEY_FOLDER_ID, null).orEmpty()
            val tasks = parseArray(prefs.getString(KEY_TASKS, null))
            if (token.isNullOrBlank()) {
                tasks.forEach { task ->
                    saveResult(task, null, "Google Drive authorization expired. Start Drive work again from One Key.")
                }
                clearQueue()
                failed = tasks.size
            } else {
                val total = tasks.size
                tasks.forEachIndexed { index, task ->
                    val name = task.optString("fileName", "Drive file")
                        .ifBlank { task.optString("driveFileId", "Drive cleanup") }
                    updateProgress(index, total, name, 0, "Starting", task.optString("ownerUid"))
                    try {
                        when (task.optString("action")) {
                            ACTION_UPLOAD -> {
                                val driveId = upload(token, folderId, task) { percent ->
                                    updateProgress(index, total, name, percent, "Uploading", task.optString("ownerUid"))
                                }
                                saveResult(task, driveId, null)
                                uploaded++
                            }
                            ACTION_DELETE -> {
                                delete(token, task.getString("driveFileId"))
                                saveResult(task, null, null)
                                removed++
                            }
                            else -> throw IllegalArgumentException("Unknown Drive task.")
                        }
                    } catch (error: Exception) {
                        saveResult(task, null, error.message ?: "Drive task failed.")
                        failed++
                    } finally {
                        removeTask(task)
                    }
                    updateProgress(index + 1, total, name, 100, "Complete", task.optString("ownerUid"))
                }
            }
        } catch (error: Exception) {
            failed++
            setState(false, 0, 0, "Drive backup paused", 0, error.message ?: "Drive work stopped.")
        } finally {
            val remaining = parseArray(preferences().getString(KEY_TASKS, null)).size
            if (remaining == 0) clearQueue()
            setState(false, 0, 0, "Drive work finished", 100, "")
            val summary = when {
                failed > 0 -> "Drive work finished · $failed need a retry"
                uploaded + removed == 0 -> "No Drive work was needed"
                else -> "Drive backup complete · $uploaded uploaded, $removed cleaned up"
            }
            startInForeground(summary, 0, 0, 100, false)
            synchronized(this) { isProcessing = false }
            stopForeground(false)
            stopSelf(startId)
        }
    }

    private fun upload(
        token: String,
        folderId: String,
        task: JSONObject,
        onProgress: (Int) -> Unit,
    ): String {
        val attachmentId = task.getString("attachmentId")
        val file = checkedAttachmentFile(task.getString("path"))
        require(file.isFile) { "${task.optString("fileName", "The selected file")} is missing on this phone." }
        findUploadedFile(token, folderId, attachmentId)?.let { return it }

        val mimeType = task.optString("mimeType", "application/octet-stream")
            .ifBlank { "application/octet-stream" }
        val fileName = task.optString("fileName", file.name)
        val start = (URL("https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id")
            .openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = 20_000
            readTimeout = 60_000
            doOutput = true
            setRequestProperty("Authorization", "Bearer $token")
            setRequestProperty("Accept", "application/json")
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
            setRequestProperty("X-Upload-Content-Type", mimeType)
            setRequestProperty("X-Upload-Content-Length", file.length().toString())
        }
        val metadata = JSONObject()
            .put("name", fileName)
            .put("mimeType", mimeType)
            .put("parents", JSONArray().put(folderId))
            .put("appProperties", JSONObject().put("oneKeyAttachmentId", attachmentId))
        start.outputStream.use { it.write(metadata.toString().toByteArray(Charsets.UTF_8)) }
        val startCode = start.responseCode
        if (startCode !in 200..201) throw httpError(start, startCode)
        val uploadUrl = start.getHeaderField("Location")
            ?: throw IllegalStateException("Google Drive did not start the file upload.")
        start.disconnect()

        val uploadConnection = (URL(uploadUrl).openConnection() as HttpURLConnection).apply {
            requestMethod = "PUT"
            connectTimeout = 20_000
            readTimeout = 90_000
            doOutput = true
            setFixedLengthStreamingMode(file.length())
            setRequestProperty("Authorization", "Bearer $token")
            setRequestProperty("Content-Type", mimeType)
            if (file.length() > 0) {
                setRequestProperty("Content-Range", "bytes 0-${file.length() - 1}/${file.length()}")
            }
        }
        var sent = 0L
        var lastPercent = -1
        file.inputStream().use { input ->
            uploadConnection.outputStream.use { output ->
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    output.write(buffer, 0, count)
                    sent += count
                    val percent = if (file.length() == 0L) 100 else ((sent * 100) / file.length()).toInt()
                    if (percent != lastPercent) {
                        lastPercent = percent
                        onProgress(percent.coerceIn(0, 100))
                    }
                }
            }
        }
        val uploadCode = uploadConnection.responseCode
        if (uploadCode !in 200..201) throw httpError(uploadConnection, uploadCode)
        val response = uploadConnection.inputStream.bufferedReader().use { it.readText() }
        uploadConnection.disconnect()
        val id = JSONObject(response).optString("id")
        if (id.isBlank()) throw IllegalStateException("Google Drive completed the upload without returning a file ID.")
        onProgress(100)
        return id
    }

    private fun findUploadedFile(token: String, folderId: String, attachmentId: String): String? {
        val query = "'$folderId' in parents and appProperties has { key='oneKeyAttachmentId' and value='$attachmentId' } and trashed=false"
        val uri = Uri.parse("https://www.googleapis.com/drive/v3/files").buildUpon()
            .appendQueryParameter("q", query)
            .appendQueryParameter("fields", "files(id)")
            .appendQueryParameter("pageSize", "1")
            .build()
        val connection = (URL(uri.toString()).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = 20_000
            readTimeout = 30_000
            setRequestProperty("Authorization", "Bearer $token")
            setRequestProperty("Accept", "application/json")
        }
        val code = connection.responseCode
        if (code !in 200..299) throw httpError(connection, code)
        val body = connection.inputStream.bufferedReader().use { it.readText() }
        connection.disconnect()
        val files = JSONObject(body).optJSONArray("files") ?: return null
        return if (files.length() == 0) null else files.getJSONObject(0).optString("id").ifBlank { null }
    }

    private fun delete(token: String, fileId: String) {
        val connection = (URL("https://www.googleapis.com/drive/v3/files/${Uri.encode(fileId)}")
            .openConnection() as HttpURLConnection).apply {
            requestMethod = "DELETE"
            connectTimeout = 20_000
            readTimeout = 30_000
            setRequestProperty("Authorization", "Bearer $token")
        }
        val code = connection.responseCode
        if (code != 204 && code != 404 && code !in 200..299) throw httpError(connection, code)
        connection.disconnect()
    }

    private fun httpError(connection: HttpURLConnection, code: Int): Exception {
        val body = runCatching {
            (connection.errorStream ?: connection.inputStream).bufferedReader().use { it.readText() }
        }.getOrDefault("")
        connection.disconnect()
        val message = runCatching { JSONObject(body).getJSONObject("error").optString("message") }
            .getOrDefault("")
        return IllegalStateException(message.ifBlank { "Google Drive request failed ($code)." })
    }

    private fun checkedAttachmentFile(path: String): File {
        val directory = File(filesDir, "attachments").canonicalFile
        val file = File(path).canonicalFile
        require(file.path.startsWith(directory.path + File.separator)) {
            "The attachment path is outside One Key storage."
        }
        return file
    }

    private fun updateProgress(index: Int, total: Int, name: String, percent: Int, action: String, ownerUid: String) {
        setState(true, index, total, name, percent, action, ownerUid)
        val content = if (action == "Uploading") "Uploading · $percent%" else action
        startInForeground("Drive backup · ${minOf(index + 1, total)} of $total", index, total, percent, true, content)
    }

    private fun setState(
        active: Boolean,
        completed: Int,
        total: Int,
        name: String,
        progress: Int,
        status: String,
        ownerUid: String = "",
    ) {
        val state = JSONObject()
            .put("active", active)
            .put("completed", completed)
            .put("total", total)
            .put("fileName", name)
            .put("progress", progress)
            .put("status", status)
            .put("ownerUid", ownerUid)
        preferences().edit().putString(KEY_STATE, state.toString()).apply()
    }

    private fun startInForeground(
        title: String,
        completed: Int,
        total: Int,
        progress: Int,
        ongoing: Boolean,
        body: String = if (ongoing) "One Key is backing up your Drive files." else "You can view Drive work in One Key settings.",
    ) {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                9001,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(title)
            .setContentText(body)
            .setContentIntent(contentIntent)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOnlyAlertOnce(true)
            .setOngoing(ongoing)
            .setCategory(Notification.CATEGORY_PROGRESS)
            .setProgress(if (total > 0) 100 else 0, progress, false)
            .build()
        if (ongoing) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } else {
            (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .notify(NOTIFICATION_ID, notification)
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Drive backup",
            NotificationManager.IMPORTANCE_LOW,
        ).apply { description = "Progress for One Key Drive uploads and cleanup." }
        (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .createNotificationChannel(channel)
    }

    private fun parseArray(value: String?): List<JSONObject> {
        val array = runCatching { JSONArray(value ?: "[]") }.getOrDefault(JSONArray())
        return (0 until array.length()).mapNotNull { index ->
            runCatching { array.getJSONObject(index) }.getOrNull()
        }
    }

    private fun removeTask(task: JSONObject) {
        val identity = task.optString("attachmentId", task.optString("driveFileId"))
        val remaining = parseArray(preferences().getString(KEY_TASKS, null))
            .filterNot { it.optString("attachmentId", it.optString("driveFileId")) == identity }
        preferences().edit().putString(KEY_TASKS, JSONArray(remaining).toString()).apply()
    }

    private fun saveResult(task: JSONObject, driveFileId: String?, error: String?) {
        val result = JSONObject()
            .put("action", task.optString("action"))
            .put("ownerUid", task.optString("ownerUid"))
            .put("attachmentId", task.optString("attachmentId"))
            .put("driveFileId", task.optString("driveFileId"))
            .put("uploadedDriveFileId", driveFileId ?: "")
            .put("error", error ?: "")
            .put("taskKey", taskKey(task))
        synchronized(RESULT_LOCK) {
            val results = runCatching { JSONArray(preferences().getString(KEY_RESULTS, "[]")) }
                .getOrDefault(JSONArray())
            results.put(result)
            preferences().edit().putString(KEY_RESULTS, results.toString()).apply()
        }
    }

    private fun clearQueue() {
        preferences().edit()
            .remove(KEY_TASKS)
            .remove(KEY_TOKEN)
            .remove(KEY_FOLDER_ID)
            .putBoolean(KEY_ACTIVE, false)
            .apply()
    }

    private fun preferences() = getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    private fun taskKey(task: JSONObject): String =
        if (task.optString("action") == ACTION_DELETE) {
            "$ACTION_DELETE:${task.optString("driveFileId")}"
        } else {
            "$ACTION_UPLOAD:${task.optString("attachmentId")}"
        }

    private fun encryptToken(token: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, encryptionKey())
        val encrypted = cipher.doFinal(token.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(cipher.iv + encrypted, Base64.NO_WRAP)
    }

    private fun decryptToken(value: String?): String? = runCatching {
        val packed = Base64.decode(value ?: return null, Base64.NO_WRAP)
        val iv = packed.copyOfRange(0, 12)
        val encrypted = packed.copyOfRange(12, packed.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, encryptionKey(), GCMParameterSpec(128, iv))
        String(cipher.doFinal(encrypted), Charsets.UTF_8)
    }.getOrNull()

    private fun encryptionKey(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
                .build(),
        )
        return generator.generateKey()
    }

    companion object {
        const val ACTION_START = "com.onekey.vault.DRIVE_START"
        const val ACTION_UPLOAD = "upload"
        const val ACTION_DELETE = "delete"
        const val EXTRA_ACCESS_TOKEN = "access_token"
        const val EXTRA_FOLDER_ID = "folder_id"
        const val EXTRA_TASKS = "tasks"
        private const val PREFERENCES = "onekey_drive_transfers"
        private const val KEY_ALIAS = "onekey_drive_transfer_token_v1"
        private const val KEY_TOKEN = "encrypted_access_token"
        private const val KEY_FOLDER_ID = "folder_id"
        private const val KEY_TASKS = "tasks"
        private const val KEY_RESULTS = "results"
        private const val KEY_STATE = "state"
        private const val KEY_ACTIVE = "active"
        private const val CHANNEL_ID = "onekey_drive_backup"
        private const val NOTIFICATION_ID = 8417
        private val RESULT_LOCK = Any()

        fun readState(context: Context): Map<String, Any?> {
            val json = runCatching {
                JSONObject(context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                    .getString(KEY_STATE, "{}"))
            }.getOrDefault(JSONObject())
            @Suppress("DEPRECATION")
            val running = (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager)
                .getRunningServices(Int.MAX_VALUE)
                .any { it.service.className == DriveUploadService::class.java.name }
            val state = json.toMap().toMutableMap()
            state["serviceRunning"] = running
            state["active"] = json.optBoolean("active", false) && running
            return state
        }

        fun readResults(context: Context): List<Map<String, Any?>> {
            synchronized(RESULT_LOCK) {
                val prefs = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                val values = runCatching { JSONArray(prefs.getString(KEY_RESULTS, "[]")) }
                    .getOrDefault(JSONArray())
                return (0 until values.length()).mapNotNull { index ->
                    runCatching { values.getJSONObject(index).toMap() }.getOrNull()
                }
            }
        }

        fun acknowledgeResults(context: Context, keys: List<String>) {
            if (keys.isEmpty()) return
            synchronized(RESULT_LOCK) {
                val prefs = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                val values = runCatching { JSONArray(prefs.getString(KEY_RESULTS, "[]")) }
                    .getOrDefault(JSONArray())
                val remaining = JSONArray()
                for (index in 0 until values.length()) {
                    val item = runCatching { values.getJSONObject(index) }.getOrNull() ?: continue
                    if (item.optString("taskKey") !in keys) remaining.put(item)
                }
                prefs.edit().putString(KEY_RESULTS, remaining.toString()).apply()
            }
        }

        private fun JSONObject.toMap(): Map<String, Any?> {
            val result = mutableMapOf<String, Any?>()
            val keys = keys()
            while (keys.hasNext()) {
                val key = keys.next()
                result[key] = opt(key).let { if (it == JSONObject.NULL) null else it }
            }
            return result
        }
    }
}
