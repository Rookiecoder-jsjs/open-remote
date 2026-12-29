// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.app

import android.Manifest
import android.app.Activity
import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InputStream

/**
 * Finished downloads leave the app's private transfer folder for a place the
 * user can see: Download/OpenRemote by default (MediaStore on Android 10+,
 * no storage permission), or a folder picked with the system picker.
 */
class Downloads(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object {
        const val PICK_FOLDER = 6165
        const val STORAGE_PERMISSION = 6164
        private const val PREFS = "openremote_downloads"
        private const val TREE = "tree"
        private const val FOLDER = "OpenRemote"
        private const val EXTERNAL_STORAGE_AUTHORITY = "com.android.externalstorage.documents"
    }

    private val prefs get() = activity.getSharedPreferences(PREFS, Activity.MODE_PRIVATE)
    private var pickResult: MethodChannel.Result? = null
    private var permissionResult: MethodChannel.Result? = null
    private val transfers get() = File(activity.filesDir, "Transfers").canonicalFile

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val location = call.argument<String>("location")
        val name = call.argument<String>("name") ?: location?.substringAfterLast('/') ?: "file"
        when (call.method) {
            "requestStorage" -> requestStorage(result)
            "publish" -> {
                val path = call.argument<String>("path")
                val folder = call.argument<String>("folder") ?: ""
                if (path == null) return result.error("invalid_request", null, null)
                background(result) { publish(File(path), folder, name) }
            }
            "folder" -> result.success(treeUri()?.let(::treeName))
            "pickFolder" -> {
                if (pickResult != null) return result.error("busy", null, null)
                pickResult = result
                try {
                    activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                    }, PICK_FOLDER)
                } catch (_: ActivityNotFoundException) {
                    pickResult = null
                    result.error("picker_unavailable", null, null)
                }
            }
            "resetFolder" -> {
                treeUri()?.let { runCatching { activity.contentResolver.releasePersistableUriPermission(it, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION) } }
                prefs.edit().remove(TREE).apply()
                result.success(null)
            }
            "exists" -> {
                val locations = call.argument<List<String>>("locations") ?: emptyList()
                background(result) { locations.map(::exists) }
            }
            "openInFileManager", "showInFiles" -> openInFileManager(location, name, result)
            "open" -> withUri(location, result) { uri ->
                if (openFileUri(uri, name)) {
                    result.success(null)
                } else {
                    result.error("no_app", null, null)
                }
            }
            "share" -> withUri(location, result) { uri ->
                activity.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                    type = mimeOf(name)
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newRawUri(name, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }, null))
                result.success(null)
            }
            "delete" -> {
                if (location == null) return result.error("invalid_request", null, null)
                background(result) { delete(location); null }
            }
            "saveToAlbum" -> {
                if (location == null) return result.error("invalid_request", null, null)
                background(result) { saveToAlbum(location, name); null }
            }
            else -> result.notImplemented()
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_FOLDER) return false
        val result = pickResult ?: return true
        pickResult = null
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null) {
            result.success(null)
            return true
        }
        runCatching {
            activity.contentResolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }.onFailure { result.error("folder_unavailable", null, null); return true }
        prefs.edit().putString(TREE, tree.toString()).apply()
        result.success(treeName(tree))
        return true
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != STORAGE_PERMISSION) return false
        permissionResult?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        permissionResult = null
        return true
    }

    private fun requestStorage(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= 29 || treeUri() != null ||
            activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED) {
            return result.success(true)
        }
        if (permissionResult != null) return result.success(false)
        permissionResult = result
        activity.requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), STORAGE_PERMISSION)
    }

    private fun <T> background(result: MethodChannel.Result, work: () -> T) {
        Thread {
            val outcome = runCatching(work)
            activity.runOnUiThread {
                outcome.onSuccess { result.success(it) }.onFailure {
                    val code = if (it is NoSuchFileException || it is java.io.FileNotFoundException) "file_unavailable" else "failed"
                    result.error(code, it.message, null)
                }
            }
        }.start()
    }

    private fun treeUri(): Uri? = prefs.getString(TREE, null)?.let(Uri::parse)?.takeIf { tree ->
        activity.contentResolver.persistedUriPermissions.any { it.uri == tree && it.isWritePermission }
    }

    private fun treeName(tree: Uri): String {
        val id = runCatching { DocumentsContract.getTreeDocumentId(tree) }.getOrNull() ?: return tree.toString()
        // "primary:Download/Phone" reads better as "Download/Phone".
        return id.substringAfter(':', id).ifEmpty { id }
    }

    private fun mimeOf(name: String): String {
        val extension = name.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
    }

    private fun publish(source: File, folder: String, name: String): String {
        val file = source.canonicalFile
        if (!file.isFile || !file.path.startsWith(transfers.path + File.separator)) throw NoSuchFileException(file)
        val parts = folder.split('/').map { it.trim() }.filter { it.isNotEmpty() && it != "." && it != ".." }
        val tree = treeUri()
        val location = when {
            tree != null -> publishToTree(tree, parts, file, name)
            Build.VERSION.SDK_INT >= 29 -> publishToMediaStore(parts, file, name)
            else -> publishLegacy(parts, file, name)
        }
        file.delete()
        return location
    }

    private fun copy(file: File, target: Uri) {
        val output = activity.contentResolver.openOutputStream(target) ?: throw java.io.IOException("open failed")
        output.use { out -> file.inputStream().use { it.copyTo(out) } }
    }

    private fun publishToMediaStore(parts: List<String>, file: File, name: String): String {
        val resolver = activity.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeOf(name))
            put(MediaStore.MediaColumns.RELATIVE_PATH, (listOf(Environment.DIRECTORY_DOWNLOADS, FOLDER) + parts).joinToString("/") + "/")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: throw java.io.IOException("insert failed")
        try {
            copy(file, uri)
            resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error
        }
        return uri.toString()
    }

    @Suppress("DEPRECATION")
    private fun publishLegacy(parts: List<String>, file: File, name: String): String {
        val root = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), FOLDER)
        val directory = parts.fold(root) { parent, part -> File(parent, part) }.apply { mkdirs() }
        val stem = name.substringBeforeLast('.', name)
        val extension = name.substringAfterLast('.', "").let { if (it.isEmpty() || it == name) "" else ".$it" }
        var target = File(directory, name)
        var index = 1
        while (target.exists()) target = File(directory, "$stem (${index++})$extension")
        file.copyTo(target)
        MediaScannerConnection.scanFile(activity, arrayOf(target.path), arrayOf(mimeOf(name)), null)
        return target.path
    }

    private fun publishToTree(tree: Uri, parts: List<String>, file: File, name: String): String {
        val resolver = activity.contentResolver
        var parent = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        for (part in parts) {
            parent = findChild(tree, parent, part)
                ?: DocumentsContract.createDocument(resolver, parent, DocumentsContract.Document.MIME_TYPE_DIR, part)
                ?: throw java.io.IOException("folder failed")
        }
        val target = DocumentsContract.createDocument(resolver, parent, mimeOf(name), name) ?: throw java.io.IOException("create failed")
        try {
            copy(file, target)
        } catch (error: Exception) {
            runCatching { DocumentsContract.deleteDocument(resolver, target) }
            throw error
        }
        return target.toString()
    }

    private fun findChild(tree: Uri, parent: Uri, name: String): Uri? {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, DocumentsContract.getDocumentId(parent))
        activity.contentResolver.query(children, arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        ), null, null, null)?.use { cursor ->
            while (cursor.moveToNext()) {
                if (cursor.getString(1) == name && cursor.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) {
                    return DocumentsContract.buildDocumentUriUsingTree(tree, cursor.getString(0))
                }
            }
        }
        return null
    }

    /** A shareable URI for a stored location; null if the file is gone. */
    private fun uriOf(location: String): Uri? {
        if (location.startsWith("content:")) return Uri.parse(location).takeIf(::exists)
        val file = File(location).canonicalFile
        if (!file.isFile) return null
        return FileProvider.getUriForFile(activity, "${activity.packageName}.session-share", file)
    }

    private fun openInFileManager(location: String?, name: String, result: MethodChannel.Result) {
        if (openDownloadsDirectory()) {
            result.success(null)
            return
        }
        if (location != null) {
            val uri = runCatching { uriOf(location) }.getOrNull()
            if (uri != null && openFileUri(uri, name)) {
                result.success(null)
                return
            }
        }
        result.error("files_unavailable", null, null)
    }

    private fun openDownloadsDirectory(): Boolean {
        val candidates = mutableListOf<Intent>()
        val tree = treeUri()
        if (tree != null) {
            val treeDocId = runCatching { DocumentsContract.getTreeDocumentId(tree) }.getOrNull()
            if (treeDocId != null) {
                val docUri = DocumentsContract.buildDocumentUriUsingTree(tree, treeDocId)
                candidates += directoryViewIntent(docUri, grantRead = true)
            }
            candidates += directoryViewIntent(tree, grantRead = true)
        } else {
            val downloadsDir = Environment.DIRECTORY_DOWNLOADS
            val folderDocUri = DocumentsContract.buildDocumentUri(
                EXTERNAL_STORAGE_AUTHORITY,
                "primary:$downloadsDir/$FOLDER",
            )
            val rootDocUri = DocumentsContract.buildDocumentUri(
                EXTERNAL_STORAGE_AUTHORITY,
                "primary:$downloadsDir",
            )
            if (defaultFolderHasFilesOrExists()) {
                candidates += directoryViewIntent(folderDocUri, grantRead = false)
            }
            candidates += directoryViewIntent(rootDocUri, grantRead = false)
            candidates += Intent(DownloadManager.ACTION_VIEW_DOWNLOADS)
        }
        return candidates.any(::tryStart)
    }

    private fun directoryViewIntent(uri: Uri, grantRead: Boolean): Intent =
        Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, DocumentsContract.Document.MIME_TYPE_DIR)
            if (Build.VERSION.SDK_INT >= 26) {
                putExtra(DocumentsContract.EXTRA_INITIAL_URI, uri)
            }
            if (grantRead) {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        }

    @Suppress("DEPRECATION")
    private fun defaultFolderHasFilesOrExists(): Boolean {
        val publicDir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
            FOLDER,
        )
        if (publicDir.isDirectory) return true
        if (Build.VERSION.SDK_INT >= 29) {
            val prefix = "${Environment.DIRECTORY_DOWNLOADS}/$FOLDER/"
            val hasMediaStore = runCatching {
                activity.contentResolver.query(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    arrayOf(MediaStore.MediaColumns._ID),
                    "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?",
                    arrayOf("$prefix%"),
                    null,
                )?.use { it.moveToFirst() } ?: false
            }.getOrDefault(false)
            if (hasMediaStore) return true
        }
        return false
    }

    private fun tryStart(intent: Intent): Boolean = try {
        activity.startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }

    private fun openFileUri(uri: Uri, name: String): Boolean {
        val view = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mimeOf(name))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return try {
            activity.startActivity(Intent.createChooser(view, null))
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    private fun withUri(location: String?, result: MethodChannel.Result, use: (Uri) -> Unit) {
        val uri = location?.let { runCatching { uriOf(it) }.getOrNull() }
        if (uri == null) result.error("file_unavailable", null, null) else use(uri)
    }

    private fun exists(location: String): Boolean =
        if (location.startsWith("content:")) exists(Uri.parse(location)) else File(location).isFile

    private fun exists(uri: Uri): Boolean = runCatching {
        activity.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use { it.moveToFirst() } ?: false
    }.getOrDefault(false)

    private fun delete(location: String) {
        if (!location.startsWith("content:")) {
            File(location).delete()
            return
        }
        val uri = Uri.parse(location)
        val resolver = activity.contentResolver
        if (DocumentsContract.isDocumentUri(activity, uri)) {
            DocumentsContract.deleteDocument(resolver, uri)
        } else {
            resolver.delete(uri, null, null)
        }
    }

    private fun open(location: String): InputStream =
        if (location.startsWith("content:")) {
            activity.contentResolver.openInputStream(Uri.parse(location)) ?: throw java.io.FileNotFoundException(location)
        } else File(location).inputStream()

    @Suppress("DEPRECATION")
    private fun saveToAlbum(location: String, name: String) {
        val mime = mimeOf(name)
        val video = mime.startsWith("video/")
        if (Build.VERSION.SDK_INT >= 29) {
            val resolver = activity.contentResolver
            val collection = if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "${if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES}/$FOLDER/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values) ?: throw java.io.IOException("insert failed")
            try {
                val output = resolver.openOutputStream(uri) ?: throw java.io.IOException("open failed")
                output.use { out -> open(location).use { it.copyTo(out) } }
                resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
            } catch (error: Exception) {
                resolver.delete(uri, null, null)
                throw error
            }
        } else {
            if (activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                throw SecurityException("storage permission")
            }
            val directory = File(Environment.getExternalStoragePublicDirectory(if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES), FOLDER).apply { mkdirs() }
            var target = File(directory, name)
            var index = 1
            while (target.exists()) target = File(directory, "${index++}-$name")
            target.outputStream().use { out -> open(location).use { it.copyTo(out) } }
            MediaScannerConnection.scanFile(activity, arrayOf(target.path), arrayOf(mime), null)
        }
    }
}
