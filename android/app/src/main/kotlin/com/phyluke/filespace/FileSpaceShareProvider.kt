package com.phyluke.filespace

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelFileDescriptor
import android.os.storage.StorageManager
import android.provider.OpenableColumns
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.MethodChannel
import java.io.FileNotFoundException
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

data class RemoteShareSession(
    val token: String,
    val streamUrl: String,
    val displayName: String,
    val mimeType: String,
    val sizeBytes: Long,
)

class FileSpaceShareProvider : ContentProvider() {
    companion object {
        private const val AUTHORITY_SUFFIX = ".remote-share"
        private const val PATH_PREFIX = "share"
        private const val DEFAULT_TIMEOUT_MS = 30_000
        private val sessions = ConcurrentHashMap<String, RemoteShareSession>()
        private val pipeExecutor = Executors.newCachedThreadPool()
        private val callbackThread = HandlerThread("FileSpaceShareReads").apply { start() }
        private val callbackHandler = Handler(callbackThread.looper)
        @Volatile private var flutterChannel: MethodChannel? = null

        fun attachFlutterChannel(channel: MethodChannel) {
            flutterChannel = channel
        }

        fun uriFor(context: Context, token: String): Uri = Uri.Builder()
            .scheme("content")
            .authority(context.packageName + AUTHORITY_SUFFIX)
            .appendPath(PATH_PREFIX)
            .appendPath(token)
            .build()

        fun register(session: RemoteShareSession) {
            sessions[session.token] = session
        }

        fun unregister(token: String) {
            sessions.remove(token)
        }

        private fun notifyFlutter(method: String, token: String) {
            Handler(android.os.Looper.getMainLooper()).post {
                flutterChannel?.invokeMethod(method, mapOf("token" to token))
            }
        }
    }

    override fun onCreate(): Boolean = true

    override fun getType(uri: Uri): String? = session(uri)?.mimeType

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val session = session(uri) ?: throw FileNotFoundException("Share link expired.")
        val columns = projection?.toList()
            ?: listOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = MatrixCursor(columns.toTypedArray())
        cursor.addRow(columns.map { column ->
            when (column) {
                OpenableColumns.DISPLAY_NAME -> session.displayName
                OpenableColumns.SIZE -> session.sizeBytes
                else -> null
            }
        })
        return cursor
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException("Shared files are read-only.")
        val session = session(uri) ?: throw FileNotFoundException("Share link expired.")
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            openRangeDescriptor(session)
        } else {
            openPipeDescriptor(session)
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun openRangeDescriptor(session: RemoteShareSession): ParcelFileDescriptor {
        val storageManager = context?.getSystemService(Context.STORAGE_SERVICE) as?
            StorageManager ?: throw FileNotFoundException("Storage service unavailable.")
        val connections = ConcurrentHashMap.newKeySet<HttpURLConnection>()
        notifyFlutter("remoteShareOpened", session.token)
        return storageManager.openProxyFileDescriptor(
            ParcelFileDescriptor.MODE_READ_ONLY,
            object : android.os.ProxyFileDescriptorCallback() {
                override fun onGetSize(): Long = session.sizeBytes

                override fun onRead(
                    offset: Long,
                    size: Int,
                    data: ByteArray,
                ): Int {
                    if (offset >= session.sizeBytes || size <= 0) return 0
                    val requested = minOf(size.toLong(), session.sizeBytes - offset).toInt()
                    val connection = (URL(session.streamUrl).openConnection() as HttpURLConnection).apply {
                        connectTimeout = DEFAULT_TIMEOUT_MS
                        readTimeout = DEFAULT_TIMEOUT_MS
                        setRequestProperty("Range", "bytes=$offset-${offset + requested - 1}")
                    }
                    connections.add(connection)
                    try {
                        val status = connection.responseCode
                        if (status !in 200..299) {
                            throw IOException("Remote share stream returned HTTP $status.")
                        }
                        connection.inputStream.use { input ->
                            if (status == HttpURLConnection.HTTP_OK && offset > 0) {
                                skipFully(input, offset)
                            }
                            var copied = 0
                            while (copied < requested) {
                                val count = input.read(data, copied, requested - copied)
                                if (count < 0) break
                                copied += count
                            }
                            return copied
                        }
                    } finally {
                        connections.remove(connection)
                        connection.disconnect()
                    }
                }

                override fun onRelease() {
                    connections.forEach { it.disconnect() }
                    connections.clear()
                    notifyFlutter("remoteShareClosed", session.token)
                }
            },
            callbackHandler,
        )
    }

    private fun openPipeDescriptor(session: RemoteShareSession): ParcelFileDescriptor {
        val pipe = ParcelFileDescriptor.createPipe()
        notifyFlutter("remoteShareOpened", session.token)
        pipeExecutor.execute {
            var connection: HttpURLConnection? = null
            try {
                connection = (URL(session.streamUrl).openConnection() as HttpURLConnection).apply {
                    connectTimeout = DEFAULT_TIMEOUT_MS
                    readTimeout = DEFAULT_TIMEOUT_MS
                }
                if (connection.responseCode !in 200..299) {
                    throw IOException("Remote share stream returned HTTP ${connection.responseCode}.")
                }
                connection.inputStream.use { input ->
                    ParcelFileDescriptor.AutoCloseOutputStream(pipe[1]).use { output ->
                        input.copyTo(output)
                    }
                }
            } catch (_: IOException) {
                try { pipe[1].close() } catch (_: IOException) {}
            } finally {
                connection?.disconnect()
                notifyFlutter("remoteShareClosed", session.token)
            }
        }
        return pipe[0]
    }

    private fun skipFully(input: java.io.InputStream, bytes: Long) {
        var remaining = bytes
        while (remaining > 0) {
            val skipped = input.skip(remaining)
            if (skipped > 0) {
                remaining -= skipped
            } else if (input.read() < 0) {
                throw IOException("Remote stream ended before the requested offset.")
            } else {
                remaining--
            }
        }
    }

    private fun session(uri: Uri): RemoteShareSession? {
        val token = uri.pathSegments.lastOrNull() ?: return null
        return sessions[token]
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? =
        throw UnsupportedOperationException("Read-only share provider.")

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException("Read-only share provider.")

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = throw UnsupportedOperationException("Read-only share provider.")
}
