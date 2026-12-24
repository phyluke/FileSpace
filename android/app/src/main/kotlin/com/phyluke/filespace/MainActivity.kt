package com.phyluke.filespace

import android.app.Activity
import android.app.Notification
import android.app.NotificationManager
import android.content.ClipData
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import com.ryanheise.audioservice.AudioServiceActivity
import androidx.core.content.FileProvider
import com.tom_roush.pdfbox.android.PDFBoxResourceLoader
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.text.PDFTextStripper
import com.tom_roush.pdfbox.text.TextPosition
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.text.Normalizer
import java.util.concurrent.Executors
import java.util.Locale

class MainActivity : AudioServiceActivity() {
    private data class PdfSearchGlyph(
        val unicode: String,
        val x: Double,
        val y: Double,
        val width: Double,
        val height: Double,
        val pageWidth: Double,
        val pageHeight: Double,
        val direction: Int,
        val pageRotation: Int,
    )

    private data class PdfSearchToken(val codePoint: Int, val glyph: PdfSearchGlyph? = null)
    private data class PdfSearchPage(
        val tokens: List<PdfSearchToken>,
    )
    private data class PdfSearchCache(
        val path: String,
        val fileLength: Long,
        val modifiedAt: Long,
        val pages: List<PdfSearchPage>,
    )
    private data class NormalizedSearchToken(
        val codePoint: Int,
        val glyphs: List<PdfSearchGlyph> = emptyList(),
    )

    private val channelName = "filespace/cloud_documents"
    private val pickFolderRequestCode = 41832
    private var pendingFolderResult: MethodChannel.Result? = null
    private val cloudExecutor = Executors.newSingleThreadExecutor()
    private val pdfTextExecutor = Executors.newSingleThreadExecutor()
    private var pdfSearchCache: PdfSearchCache? = null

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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "filespace/audio_notification")
            .setMethodCallHandler { call, result ->
                if (call.method == "setPinned") {
                    result.success(setAudioNotificationPinned(call.argument<Boolean>("pinned") == true))
                } else {
                    result.notImplemented()
                }
            }
        val transferChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            TransferForegroundService.CHANNEL_NAME,
        )
        TransferForegroundService.attachFlutterChannel(transferChannel)
        transferChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "start" -> {
                        TransferForegroundService.start(
                            this,
                            call.argument<String>("operation") ?: "Copying",
                            call.argument<String>("fileName") ?: "Preparing transfer",
                            call.argument<Int>("itemCount") ?: 1,
                        )
                        result.success(true)
                    }
                    "update" -> {
                        TransferForegroundService.update(
                            this,
                            call.argument<String>("fileName") ?: "Transferring",
                            call.argument<Double>("progress") ?: 0.0,
                            call.argument<Int>("itemIndex") ?: 1,
                            call.argument<Int>("itemCount") ?: 1,
                        )
                        result.success(true)
                    }
                    "stop" -> {
                        TransferForegroundService.stop(this)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error(
                    "TRANSFER_SERVICE_ERROR",
                    error.message ?: "Could not update the transfer service.",
                    null,
                )
            }
        }
        val shareChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "filespace/share_content",
        )
        FileSpaceShareProvider.attachFlutterChannel(shareChannel)
        shareChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "shareLocal" -> {
                        val paths = call.argument<List<String>>("paths") ?: emptyList()
                        val names = call.argument<List<String>>("names") ?: paths.map { File(it).name }
                        val mimeTypes = call.argument<List<String>>("mimeTypes") ?: emptyList()
                        val uris = paths.map { path ->
                            FileProvider.getUriForFile(
                                this,
                                "$packageName.files",
                                File(path),
                            )
                        }
                        launchShareChooser(
                            uris,
                            names,
                            mimeTypes,
                            call.argument<String>("title") ?: "Share files",
                        )
                        result.success(true)
                    }
                    "shareRemote" -> {
                        val files = call.argument<List<Map<String, Any>>>("files") ?: emptyList()
                        val sessions = files.map { item ->
                            RemoteShareSession(
                                token = item["token"]?.toString() ?: throw IllegalArgumentException("Missing share token."),
                                streamUrl = item["streamUrl"]?.toString() ?: throw IllegalArgumentException("Missing stream URL."),
                                displayName = item["displayName"]?.toString() ?: "shared-file",
                                mimeType = item["mimeType"]?.toString() ?: "application/octet-stream",
                                sizeBytes = (item["sizeBytes"] as? Number)?.toLong() ?: 0L,
                            )
                        }
                        sessions.forEach(FileSpaceShareProvider::register)
                        try {
                            val uris = sessions.map { FileSpaceShareProvider.uriFor(this, it.token) }
                            launchShareChooser(
                                uris,
                                sessions.map { it.displayName },
                                sessions.map { it.mimeType },
                                call.argument<String>("title") ?: "Share files",
                            )
                        } catch (error: Exception) {
                            sessions.forEach { FileSpaceShareProvider.unregister(it.token) }
                            throw error
                        }
                        result.success(true)
                    }
                    "releaseRemote" -> {
                        val tokens = call.argument<List<String>>("tokens") ?: emptyList()
                        tokens.forEach(FileSpaceShareProvider::unregister)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error(
                    "SHARE_CONTENT_ERROR",
                    error.message ?: "Could not prepare shared content.",
                    null,
                )
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "filespace/pdf_text")
            .setMethodCallHandler { call, result ->
                if (call.method != "extractPages" && call.method != "searchMatches") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("PDF_PATH_MISSING", "A PDF file path is required.", null)
                    return@setMethodCallHandler
                }
                val query = call.argument<String>("query")?.trim().orEmpty()
                if (call.method == "searchMatches" && query.isEmpty()) {
                    result.success(mapOf("searchableText" to false, "matches" to emptyList<Any>()))
                    return@setMethodCallHandler
                }
                pdfTextExecutor.execute {
                    try {
                        val value = if (call.method == "searchMatches") {
                            searchPdfText(path, query)
                        } else {
                            extractPdfPageText(path)
                        }
                        runOnUiThread { result.success(value) }
                    } catch (error: Exception) {
                        runOnUiThread {
                            result.error(
                                "PDF_TEXT_EXTRACTION_FAILED",
                                error.message ?: "Could not extract PDF text.",
                                null,
                            )
                        }
                    }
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

    private fun launchShareChooser(
        uris: List<Uri>,
        names: List<String>,
        mimeTypes: List<String>,
        title: String,
    ) {
        if (uris.isEmpty()) throw IllegalArgumentException("No files were selected to share.")
        val action = if (uris.size == 1) Intent.ACTION_SEND else Intent.ACTION_SEND_MULTIPLE
        val commonMime = mimeTypes.distinct().singleOrNull() ?: "*/*"
        val sendIntent = Intent(action).apply {
            type = commonMime
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (uris.size == 1) {
                putExtra(Intent.EXTRA_STREAM, uris.single())
                putExtra(Intent.EXTRA_SUBJECT, names.singleOrNull().orEmpty())
            } else {
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
            }
            clipData = ClipData.newUri(contentResolver, names.firstOrNull() ?: "FileSpace share", uris.first()).apply {
                uris.drop(1).forEach { addItem(ClipData.Item(it)) }
            }
        }
        startActivity(Intent.createChooser(sendIntent, title))
    }

    private fun setAudioNotificationPinned(pinned: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return false
        val notificationManager = getSystemService(NotificationManager::class.java) ?: return false
        val activeNotification = notificationManager.activeNotifications.firstOrNull {
            it.packageName == packageName &&
                it.notification.channelId == "com.phyluke.filespace.audio"
        } ?: return false
        val notification = activeNotification.notification
        val pinnedFlags = Notification.FLAG_ONGOING_EVENT or Notification.FLAG_NO_CLEAR
        val updatedFlags = if (pinned) {
            notification.flags or pinnedFlags
        } else {
            notification.flags and pinnedFlags.inv()
        }
        if (updatedFlags != notification.flags) {
            notification.flags = updatedFlags
            notificationManager.notify(
                activeNotification.tag,
                activeNotification.id,
                notification,
            )
        }
        return true
    }

    private fun extractPdfPageText(path: String): List<String> {
        PDFBoxResourceLoader.init(applicationContext)
        PDDocument.load(File(path)).use { document ->
            return (1..document.numberOfPages).map { pageNumber ->
                val stripper = PDFTextStripper().apply {
                    sortByPosition = true
                    startPage = pageNumber
                    endPage = pageNumber
                }
                stripper.getText(document)
            }
        }
    }

    private fun searchPdfText(
        path: String,
        query: String,
    ): Map<String, Any> {
        PDFBoxResourceLoader.init(applicationContext)
        val sourceFile = File(path)
        val fileLength = sourceFile.length()
        val modifiedAt = sourceFile.lastModified()
        val cached = pdfSearchCache?.takeIf {
            it.path == path && it.fileLength == fileLength && it.modifiedAt == modifiedAt
        }
        val pages = cached?.pages ?: buildPdfSearchIndex(path).also {
            pdfSearchCache = PdfSearchCache(path, fileLength, modifiedAt, it)
        }
        val normalizedQuery = normalizeSearchText(query)
        if (normalizedQuery.isEmpty()) {
            return mapOf("searchableText" to pages.any { page -> page.tokens.any { it.glyph != null } }, "matches" to emptyList<Any>())
        }

        val matches = mutableListOf<Map<String, Any>>()
        val searchableTextFound = pages.any { page -> page.tokens.any { it.glyph != null } }
        for ((pageIndex, page) in pages.withIndex()) {
            val normalizedPage = normalizePageTokens(page.tokens)
            var start = 0
            while (start <= normalizedPage.size - normalizedQuery.size) {
                var matched = true
                for (queryIndex in normalizedQuery.indices) {
                    val token = normalizedPage[start + queryIndex]
                    if (token.codePoint == HARD_SEARCH_BOUNDARY ||
                        token.codePoint != normalizedQuery[queryIndex]
                    ) {
                        matched = false
                        break
                    }
                }
                if (matched) {
                    val glyphs = normalizedPage.subList(start, start + normalizedQuery.size)
                        .flatMap { it.glyphs }
                        .distinct()
                    val rectangles = createSearchRectangles(glyphs)
                    if (rectangles.isNotEmpty()) {
                        matches.add(
                            mapOf(
                                "page" to pageIndex + 1,
                                "rectangles" to rectangles,
                            ),
                        )
                    }
                    start += normalizedQuery.size
                } else {
                    start++
                }
            }
        }
        return mapOf("searchableText" to searchableTextFound, "matches" to matches)
    }

    /** Extract each page once and keep only text plus primitive glyph geometry in memory. */
    private fun buildPdfSearchIndex(path: String): List<PdfSearchPage> {
        val pages = mutableListOf<PdfSearchPage>()
        PDDocument.load(File(path)).use { document ->
            for (pageNumber in 1..document.numberOfPages) {
                val tokens = mutableListOf<PdfSearchToken>()
                val page = document.getPage(pageNumber - 1)
                val pageRotation = page.rotation
                var articleStarted = false
                val stripper = object : PDFTextStripper() {
                    init {
                        sortByPosition = true
                        startPage = pageNumber
                        endPage = pageNumber
                    }

                    override fun startArticle(isLTR: Boolean) {
                        if (articleStarted) tokens.add(PdfSearchToken(HARD_SEARCH_BOUNDARY))
                        articleStarted = true
                    }

                    override fun writeString(text: String, textPositions: MutableList<TextPosition>) {
                        appendMappedLine(text, textPositions, tokens, pageRotation)
                    }

                    override fun writeLineSeparator() {
                        appendSearchSpace(tokens)
                    }

                    override fun writeParagraphSeparator() {
                        tokens.add(PdfSearchToken(HARD_SEARCH_BOUNDARY))
                    }
                }
                stripper.getText(document)
                pages.add(PdfSearchPage(tokens.toList()))
            }
        }
        return pages
    }

    private fun appendMappedLine(
        text: String,
        textPositions: List<TextPosition>,
        output: MutableList<PdfSearchToken>,
        pageRotation: Int,
    ) {
        val glyphUnits = textPositions.flatMap { position ->
            val glyph = PdfSearchGlyph(
                unicode = position.unicode.orEmpty(),
                x = position.xDirAdj.toDouble(),
                y = position.yDirAdj.toDouble(),
                width = position.widthDirAdj.toDouble(),
                height = position.heightDir.toDouble(),
                pageWidth = position.pageWidth.toDouble(),
                pageHeight = position.pageHeight.toDouble(),
                direction = position.dir.toInt(),
                pageRotation = pageRotation,
            )
            codePoints(glyph.unicode).map { codePoint -> PdfSearchToken(codePoint, glyph) }
        }
        var glyphIndex = 0
        for (codePoint in codePoints(text)) {
            if (isSearchWhitespace(codePoint)) {
                appendSearchSpace(output)
                continue
            }
            var foundIndex = -1
            var lookAhead = glyphIndex
            while (lookAhead < glyphUnits.size && lookAhead <= glyphIndex + 4) {
                if (glyphUnits[lookAhead].codePoint == codePoint) {
                    foundIndex = lookAhead
                    break
                }
                lookAhead++
            }
            if (foundIndex >= 0) {
                glyphIndex = foundIndex
                output.add(glyphUnits[glyphIndex++])
            } else {
                output.add(PdfSearchToken(codePoint))
            }
        }
    }

    private fun appendSearchSpace(output: MutableList<PdfSearchToken>) {
        if (output.isNotEmpty() && output.last().codePoint != ' '.code &&
            output.last().codePoint != HARD_SEARCH_BOUNDARY
        ) {
            output.add(PdfSearchToken(' '.code))
        }
    }

    private fun normalizeSearchText(text: String): List<Int> {
        val normalized = Normalizer.normalize(text, Normalizer.Form.NFKC).lowercase(Locale.ROOT)
        val output = mutableListOf<Int>()
        for (codePoint in codePoints(normalized)) {
            if (isSearchWhitespace(codePoint)) {
                if (output.isNotEmpty() && output.last() != ' '.code) output.add(' '.code)
            } else {
                output.add(codePoint)
            }
        }
        while (output.lastOrNull() == ' '.code) output.removeAt(output.lastIndex)
        return output
    }

    private fun normalizePageTokens(tokens: List<PdfSearchToken>): List<NormalizedSearchToken> {
        val output = mutableListOf<NormalizedSearchToken>()
        var index = 0
        while (index < tokens.size) {
            val token = tokens[index]
            if (token.codePoint == HARD_SEARCH_BOUNDARY) {
                output.add(NormalizedSearchToken(HARD_SEARCH_BOUNDARY))
                index++
            } else if (isSearchWhitespace(token.codePoint)) {
                if (output.isNotEmpty() && output.last().codePoint != ' '.code &&
                    output.last().codePoint != HARD_SEARCH_BOUNDARY
                ) {
                    output.add(NormalizedSearchToken(' '.code))
                }
                index++
            } else {
                val cluster = StringBuilder()
                val glyphs = linkedSetOf<PdfSearchGlyph>()
                cluster.appendCodePoint(token.codePoint)
                token.glyph?.let(glyphs::add)
                index++
                while (index < tokens.size && tokens[index].codePoint >= 0 &&
                    isCombiningMark(tokens[index].codePoint)
                ) {
                    cluster.appendCodePoint(tokens[index].codePoint)
                    tokens[index].glyph?.let(glyphs::add)
                    index++
                }
                val normalized = Normalizer.normalize(cluster.toString(), Normalizer.Form.NFKC)
                    .lowercase(Locale.ROOT)
                for (codePoint in codePoints(normalized)) {
                    output.add(NormalizedSearchToken(codePoint, glyphs.toList()))
                }
            }
        }
        while (output.lastOrNull()?.codePoint == ' '.code) output.removeAt(output.lastIndex)
        return output
    }

    private fun createSearchRectangles(glyphs: List<PdfSearchGlyph>): List<Map<String, Any>> {
        data class LineGlyph(val glyph: PdfSearchGlyph, val rect: PdfAxisRect)
        val lines = mutableListOf<MutableList<LineGlyph>>()
        for (glyph in glyphs) {
            val rect = glyphPageRect(glyph)
            if (!rect.left.isFinite() || !rect.top.isFinite() ||
                !rect.width.isFinite() || !rect.height.isFinite() ||
                rect.width <= 0.0 || rect.height <= 0.0
            ) {
                continue
            }
            val lineGlyph = LineGlyph(glyph, rect)
            val sameLine = lines.firstOrNull { line ->
                val reference = line.first()
                if (glyph.direction != reference.glyph.direction ||
                    glyph.pageRotation != reference.glyph.pageRotation
                ) {
                    false
                } else {
                    val visualDirection =
                        ((glyph.direction + glyph.pageRotation) % 360 + 360) % 360
                    if (visualDirection == 90 || visualDirection == 270) {
                        val overlap = minOf(reference.rect.right, rect.right) -
                            maxOf(reference.rect.left, rect.left)
                        overlap > minOf(reference.rect.width, rect.width) * 0.35
                    } else {
                        val overlap = minOf(reference.rect.bottom, rect.bottom) -
                            maxOf(reference.rect.top, rect.top)
                        overlap > minOf(reference.rect.height, rect.height) * 0.35
                    }
                }
            }
            if (sameLine == null) lines.add(mutableListOf(lineGlyph)) else sameLine.add(lineGlyph)
        }
        return lines.mapNotNull { line ->
            val first = line.first().glyph
            val pageWidth = if (first.pageRotation % 180 == 0) first.pageWidth else first.pageHeight
            val pageHeight = if (first.pageRotation % 180 == 0) first.pageHeight else first.pageWidth
            if (pageWidth <= 0 || pageHeight <= 0) return@mapNotNull null
            val left = line.minOf { it.rect.left }
            val top = line.minOf { it.rect.top }
            val right = line.maxOf { it.rect.right }
            val bottom = line.maxOf { it.rect.bottom }
            if (!left.isFinite() || !top.isFinite() || !right.isFinite() ||
                !bottom.isFinite()
            ) return@mapNotNull null
            val clippedLeft = left.coerceIn(0.0, pageWidth)
            val clippedTop = top.coerceIn(0.0, pageHeight)
            val clippedRight = right.coerceIn(0.0, pageWidth)
            val clippedBottom = bottom.coerceIn(0.0, pageHeight)
            if (clippedRight <= clippedLeft || clippedBottom <= clippedTop) {
                return@mapNotNull null
            }
            mapOf(
                "left" to (clippedLeft / pageWidth),
                "top" to (clippedTop / pageHeight),
                "width" to ((clippedRight - clippedLeft) / pageWidth),
                "height" to ((clippedBottom - clippedTop) / pageHeight),
                "visualRotation" to
                    (((first.direction + first.pageRotation) % 360 + 360) % 360),
            )
        }
    }

    private data class PdfAxisRect(
        val left: Double,
        val top: Double,
        val width: Double,
        val height: Double,
    ) {
        val right: Double get() = left + width
        val bottom: Double get() = top + height
    }

    /**
     * Convert direction-adjusted TextPosition bounds back to page-content coordinates,
     * then apply the page rotation exactly once. xDirAdj/yDirAdj ignore page rotation;
     * they already account for text direction, so CropBox offsets must not be added here.
     */
    private fun glyphPageRect(glyph: PdfSearchGlyph): PdfAxisRect {
        val unrotated = when (glyph.direction) {
            90 -> PdfAxisRect(
                left = glyph.y,
                top = glyph.pageHeight - glyph.x - glyph.width,
                width = glyph.height,
                height = glyph.width,
            )
            180 -> PdfAxisRect(
                // Direction 180 coordinates measure from the opposite page edges.
                left = glyph.pageWidth - glyph.x - glyph.width,
                top = glyph.pageHeight - glyph.y - glyph.height,
                width = glyph.width,
                height = glyph.height,
            )
            270 -> PdfAxisRect(
                left = glyph.pageWidth - glyph.y - glyph.height,
                top = glyph.x,
                width = glyph.height,
                height = glyph.width,
            )
            else -> PdfAxisRect(
                left = glyph.x,
                // yDirAdj is the baseline edge; the visible glyph box extends upward from it.
                top = glyph.y - glyph.height,
                width = glyph.width,
                height = glyph.height,
            )
        }
        return when (((glyph.pageRotation % 360) + 360) % 360) {
            90 -> PdfAxisRect(
                left = glyph.pageHeight - unrotated.bottom,
                top = unrotated.left,
                width = unrotated.height,
                height = unrotated.width,
            )
            180 -> PdfAxisRect(
                left = glyph.pageWidth - unrotated.right,
                top = glyph.pageHeight - unrotated.bottom,
                width = unrotated.width,
                height = unrotated.height,
            )
            270 -> PdfAxisRect(
                left = unrotated.top,
                top = glyph.pageWidth - unrotated.right,
                width = unrotated.height,
                height = unrotated.width,
            )
            else -> unrotated
        }
    }

    private fun codePoints(text: String): List<Int> {
        val output = mutableListOf<Int>()
        var offset = 0
        while (offset < text.length) {
            val codePoint = Character.codePointAt(text, offset)
            output.add(codePoint)
            offset += Character.charCount(codePoint)
        }
        return output
    }

    private fun isSearchWhitespace(codePoint: Int): Boolean =
        Character.isWhitespace(codePoint) || Character.isSpaceChar(codePoint)

    private fun isCombiningMark(codePoint: Int): Boolean {
        val type = Character.getType(codePoint)
        return type == Character.NON_SPACING_MARK.toInt() ||
            type == Character.COMBINING_SPACING_MARK.toInt() ||
            type == Character.ENCLOSING_MARK.toInt()
    }

    private companion object {
        const val HARD_SEARCH_BOUNDARY = -1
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
