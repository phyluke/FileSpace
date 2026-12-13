package com.phyluke.filespace

import android.app.Activity
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.concurrent.Executors

class MainActivity : AudioServiceActivity() {
    private val channelName = "filespace/cloud_documents"
    private val pickFolderRequestCode = 41832
    private var pendingFolderResult: MethodChannel.Result? = null
    private val cloudExecutor = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "filespace/platform_info")
            .setMethodCallHandler { call, result ->
                if (call.method == "getAndroidApiInfo") {
                    result.success(
                        mapOf(
                            "deviceSdk" to Build.VERSION.SDK_INT,
                            "targetSdk" to applicationInfo.targetSdkVersion,
                        ),
                    )
                } else {
                    result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                if (call.method == "pickCloudFolder") {
                    pickCloudFolder(result)
                } else {
                    cloudExecutor.execute {
                        try {
                            val value = executeCloudCall(call)
                            runOnUiThread { result.success(value) }
                        } catch (error: Exception) {
                            runOnUiThread {
                                result.error("CLOUD_DOCUMENT_ERROR", error.message ?: error.toString(), null)
                            }
                        }
                    }
                }
            }
    }

    private fun executeCloudCall(call: MethodCall): Any? = when (call.method) {
                "releaseCloudFolder" -> releaseCloudFolder(requiredString(call, "treeUri"))
                "listCloudDocuments" -> listCloudDocuments(
                    requiredString(call, "treeUri"),
                    requiredString(call, "documentId"),
                )
                "getCloudSpace" -> getCloudSpace(
                    requiredString(call, "treeUri"),
                    requiredString(call, "rootDocumentId"),
                )
                "createCloudDirectory" -> createCloudDirectory(
                    requiredString(call, "treeUri"),
                    requiredString(call, "parentDocumentId"),
                    requiredString(call, "name"),
                )
                "deleteCloudDocument" -> deleteCloudDocument(
                    requiredString(call, "treeUri"),
                    requiredString(call, "documentId"),
                    call.argument<Boolean>("recursive") != false,
                )
                "renameCloudDocument" -> renameCloudDocument(
                    requiredString(call, "treeUri"),
                    requiredString(call, "documentId"),
                    requiredString(call, "name"),
                )
                "copyCloudDocumentToCache" -> copyCloudDocumentToCache(
                    requiredString(call, "treeUri"),
                    requiredString(call, "documentId"),
                    call.argument<String>("name") ?: "file",
                )
                "writeCloudDocument" -> writeCloudDocument(
                    requiredString(call, "treeUri"),
                    requiredString(call, "parentDocumentId"),
                    requiredString(call, "name"),
                    requiredString(call, "sourcePath"),
                )
                else -> throw IllegalArgumentException("Unsupported cloud storage method: ${call.method}")
            }

    private fun releaseCloudFolder(treeUriString: String): Boolean {
        val uri = Uri.parse(treeUriString)
        val permission = contentResolver.persistedUriPermissions
            .firstOrNull { it.uri == uri }
            ?: return true
        var flags = 0
        if (permission.isReadPermission) flags = flags or Intent.FLAG_GRANT_READ_URI_PERMISSION
        if (permission.isWritePermission) flags = flags or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        if (flags != 0) contentResolver.releasePersistableUriPermission(uri, flags)
        return true
    }

    private fun pickCloudFolder(result: MethodChannel.Result) {
        if (pendingFolderResult != null) {
            result.error("PICKER_BUSY", "A folder picker is already open.", null)
            return
        }
        pendingFolderResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
            )
        }
        try {
            startActivityForResult(intent, pickFolderRequestCode)
        } catch (error: Exception) {
            pendingFolderResult = null
            result.error("PICKER_UNAVAILABLE", error.message ?: "Android folder picker unavailable.", null)
        }
    }

    @Deprecated("Deprecated by Android, retained for the Flutter activity result contract.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != pickFolderRequestCode) return
        val result = pendingFolderResult ?: return
        pendingFolderResult = null
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            result.success(null)
            return
        }

        val treeUri = data.data!!
        val accessFlags = data.flags and
            (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        try {
            contentResolver.takePersistableUriPermission(treeUri, accessFlags)
            val rootDocumentId = DocumentsContract.getTreeDocumentId(treeUri)
            val root = queryDocument(treeUri, rootDocumentId)
            result.success(mapOf(
                "treeUri" to treeUri.toString(),
                "rootDocumentId" to root[DocumentsContract.Document.COLUMN_DOCUMENT_ID],
                "name" to (root[DocumentsContract.Document.COLUMN_DISPLAY_NAME] ?: "Cloud Folder"),
                "authority" to (treeUri.authority ?: "document-provider"),
            ))
        } catch (error: Exception) {
            result.error(
                "PERSIST_PERMISSION_FAILED",
                "Android could not keep access to the selected folder: ${error.message}",
                null,
            )
        }
    }

    private fun listCloudDocuments(treeUriString: String, documentId: String): Map<String, Any> {
        val treeUri = Uri.parse(treeUriString)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            treeUri,
            documentId,
        )
        val entries = mutableListOf<Map<String, Any?>>()
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
        )
        contentResolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
            while (cursor.moveToNext()) {
                val id = cursor.getStringOrNull(DocumentsContract.Document.COLUMN_DOCUMENT_ID) ?: continue
                val mimeType = cursor.getStringOrNull(DocumentsContract.Document.COLUMN_MIME_TYPE)
                entries.add(mapOf(
                    "documentId" to id,
                    "name" to (cursor.getStringOrNull(DocumentsContract.Document.COLUMN_DISPLAY_NAME) ?: id),
                    "isDirectory" to (mimeType == DocumentsContract.Document.MIME_TYPE_DIR),
                    "sizeBytes" to (cursor.getLongOrNull(DocumentsContract.Document.COLUMN_SIZE) ?: 0L),
                    "modifiedMillis" to (cursor.getLongOrNull(DocumentsContract.Document.COLUMN_LAST_MODIFIED) ?: 0L),
                ))
            }
        } ?: error("The selected cloud folder could not be read.")
        return mapOf("entries" to entries)
    }

    private fun getCloudSpace(treeUriString: String, rootDocumentId: String): Map<String, Long> {
        return try {
            val treeUri = Uri.parse(treeUriString)
            val rootsUri = DocumentsContract.buildRootsUri(treeUri.authority!!)
            val projection = arrayOf(
                DocumentsContract.Root.COLUMN_DOCUMENT_ID,
                DocumentsContract.Root.COLUMN_AVAILABLE_BYTES,
                DocumentsContract.Root.COLUMN_CAPACITY_BYTES,
            )
            contentResolver.query(rootsUri, projection, null, null, null)?.use { cursor ->
                while (cursor.moveToNext()) {
                    val id = cursor.getStringOrNull(DocumentsContract.Root.COLUMN_DOCUMENT_ID)
                    if (id == rootDocumentId) {
                        return mapOf(
                            "freeBytes" to (cursor.getLongOrNull(DocumentsContract.Root.COLUMN_AVAILABLE_BYTES) ?: 0L),
                            "totalBytes" to (cursor.getLongOrNull(DocumentsContract.Root.COLUMN_CAPACITY_BYTES) ?: 0L),
                        )
                    }
                }
            }
            mapOf("freeBytes" to 0L, "totalBytes" to 0L)
        } catch (_: Exception) {
            // Many document providers expose files without reporting quota values.
            mapOf("freeBytes" to 0L, "totalBytes" to 0L)
        }
    }

    private fun createCloudDirectory(
        treeUriString: String,
        parentDocumentId: String,
        name: String,
    ): Boolean {
        requireValidName(name)
        val parent = documentUri(treeUriString, parentDocumentId)
        val created = DocumentsContract.createDocument(
            contentResolver,
            parent,
            DocumentsContract.Document.MIME_TYPE_DIR,
            name,
        )
        return created != null
    }

    private fun deleteCloudDocument(
        treeUriString: String,
        documentId: String,
        recursive: Boolean,
    ): Boolean {
        val uri = documentUri(treeUriString, documentId)
        if (recursive) {
            val document = queryDocument(Uri.parse(treeUriString), documentId)
            if (document[DocumentsContract.Document.COLUMN_MIME_TYPE] == DocumentsContract.Document.MIME_TYPE_DIR) {
                val entries = listCloudDocuments(treeUriString, documentId)["entries"] as List<*>
                entries.forEach { entry ->
                    val childId = (entry as Map<*, *>)["documentId"] as String
                    deleteCloudDocument(treeUriString, childId, true)
                }
            }
        }
        return DocumentsContract.deleteDocument(contentResolver, uri)
    }

    private fun renameCloudDocument(treeUriString: String, documentId: String, name: String): Boolean {
        requireValidName(name)
        val renamed = DocumentsContract.renameDocument(
            contentResolver,
            documentUri(treeUriString, documentId),
            name,
        )
        return renamed != null
    }

    private fun copyCloudDocumentToCache(
        treeUriString: String,
        documentId: String,
        name: String,
    ): Map<String, String> {
        val safeName = name.replace(Regex("[^A-Za-z0-9._-]"), "_").takeLast(80).ifBlank { "file" }
        val destination = File(cacheDir, "filespace-cloud-${System.currentTimeMillis()}-$safeName")
        val source = contentResolver.openInputStream(documentUri(treeUriString, documentId))
            ?: error("The cloud provider did not provide file data.")
        source.use { input -> FileOutputStream(destination).use { output -> input.copyTo(output) } }
        return mapOf("path" to destination.absolutePath)
    }

    private fun writeCloudDocument(
        treeUriString: String,
        parentDocumentId: String,
        name: String,
        sourcePath: String,
    ): Boolean {
        requireValidName(name)
        val parentUri = documentUri(treeUriString, parentDocumentId)
        val existing = listCloudDocuments(treeUriString, parentDocumentId)["entries"] as List<*>
        existing.forEach { entry ->
            val values = entry as Map<*, *>
            if (values["name"] == name) {
                deleteCloudDocument(treeUriString, values["documentId"] as String, true)
            }
        }
        val mimeType = MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "application/octet-stream"
        val destinationUri = DocumentsContract.createDocument(
            contentResolver,
            parentUri,
            mimeType,
            name,
        ) ?: error("The cloud provider could not create $name.")
        contentResolver.openOutputStream(destinationUri, "wt").use { output ->
            requireNotNull(output) { "The cloud provider did not open the destination for writing." }
            FileInputStream(File(sourcePath)).use { input -> input.copyTo(output) }
            output.flush()
        }
        return true
    }

    private fun queryDocument(treeUri: Uri, documentId: String): Map<String, String?> {
        val uri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )
        contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                return mapOf(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID to cursor.getStringOrNull(DocumentsContract.Document.COLUMN_DOCUMENT_ID),
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME to cursor.getStringOrNull(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                    DocumentsContract.Document.COLUMN_MIME_TYPE to cursor.getStringOrNull(DocumentsContract.Document.COLUMN_MIME_TYPE),
                )
            }
        }
        error("The selected cloud folder is no longer available. Reconnect it and try again.")
    }

    private fun documentUri(treeUriString: String, documentId: String): Uri =
        DocumentsContract.buildDocumentUriUsingTree(Uri.parse(treeUriString), documentId)

    private fun requireValidName(name: String) {
        require(name.isNotBlank() && name != "." && name != ".." && !name.contains('/') && !name.contains('\\')) {
            "Enter a valid file or folder name."
        }
    }

    private fun Cursor.getStringOrNull(column: String): String? {
        val index = getColumnIndex(column)
        return if (index >= 0 && !isNull(index)) getString(index) else null
    }

    private fun Cursor.getLongOrNull(column: String): Long? {
        val index = getColumnIndex(column)
        return if (index >= 0 && !isNull(index)) getLong(index) else null
    }

    private fun requiredString(call: MethodCall, key: String): String =
        call.argument<String>(key)?.takeIf { it.isNotBlank() }
            ?: error("Missing $key.")
}
