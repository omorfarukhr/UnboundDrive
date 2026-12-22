package app.unbounddrive.unbounddrive

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.ConnectivityManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/** Saves to the Downloads folder, finds new camera pictures and draws PDF pages. */
class MediaChannel(private val context: Context) : MethodChannel.MethodCallHandler {
    companion object {
        const val NAME = "app.unbounddrive/media"
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val action: () -> Any? = when (call.method) {
            "saveToDownloads" -> ({ saveToDownloads(File(call.argument<String>("path")!!), call.argument<String>("name")!!) })
            "open" -> ({ open(Uri.parse(call.argument<String>("uri")!!), call.argument<String>("name")!!) })
            "newMedia" -> ({
                newMedia(
                    since = call.argument<Number>("since")!!.toLong(),
                    images = call.argument<Boolean>("images")!!,
                    videos = call.argument<Boolean>("videos")!!,
                    limit = call.argument<Int>("limit")!!,
                )
            })
            "copyMedia" -> ({ copyMedia(Uri.parse(call.argument<String>("uri")!!), File(call.argument<String>("path")!!)) })
            "conditions" -> ({ conditions() })
            "pdfPageCount" -> ({ withPdf(call.argument<String>("path")!!) { it.pageCount } })
            "pdfPage" -> ({
                withPdf(call.argument<String>("path")!!) { drawPage(it, call.argument<Int>("page")!!, call.argument<Int>("width")!!) }
            })
            else -> {
                result.notImplemented()
                return
            }
        }
        worker.execute {
            try {
                // Flutter cannot send Kotlin's Unit and would crash
                val value = action().takeUnless { it == Unit }
                main.post { result.success(value) }
            } catch (e: Exception) {
                main.post { result.error("FAILED", e.message ?: e.javaClass.simpleName, null) }
            }
        }
    }

    fun close() = worker.shutdown()

    private fun mimeTypeOf(name: String): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "application/octet-stream"

    /** Returns the content URI, or the file path before Android 10. */
    private fun saveToDownloads(source: File, name: String): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            @Suppress("DEPRECATION")
            val folder = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            folder.mkdirs()
            val base = name.substringBeforeLast('.')
            val extension = name.substringAfterLast('.', "").let { if (it.isEmpty() || it == name) "" else ".$it" }
            var target = File(folder, name)
            var number = 1
            while (target.exists()) target = File(folder, "$base ($number)$extension").also { number++ }
            source.copyTo(target)
            return target.path
        }
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, mimeTypeOf(name))
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("The Downloads folder is not available")
        try {
            val output = resolver.openOutputStream(uri) ?: throw IOException("The Downloads folder is not writable")
            output.use { out -> source.inputStream().use { it.copyTo(out) } }
            resolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        return uri.toString()
    }

    private fun open(uri: Uri, name: String): Boolean {
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, mimeTypeOf(name))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            context.startActivity(intent)
            true
        } catch (_: android.content.ActivityNotFoundException) {
            false
        }
    }

    /** Camera pictures and videos added after [since] (seconds), oldest first. */
    private fun newMedia(since: Long, images: Boolean, videos: Boolean, limit: Int): List<Map<String, Any>> {
        val types = listOfNotNull(
            MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.takeIf { images },
            MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.takeIf { videos },
        )
        if (types.isEmpty()) return emptyList()
        val modern = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
        @Suppress("DEPRECATION")
        val folderColumn = if (modern) MediaStore.MediaColumns.RELATIVE_PATH else MediaStore.MediaColumns.DATA
        val id = MediaStore.Files.FileColumns._ID
        val found = mutableListOf<Map<String, Any>>()
        context.contentResolver.query(
            MediaStore.Files.getContentUri("external"),
            arrayOf(
                id, MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_ADDED, MediaStore.Files.FileColumns.MEDIA_TYPE,
            ),
            "${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (${types.joinToString()}) " +
                "AND ${MediaStore.MediaColumns.DATE_ADDED} > ? AND $folderColumn LIKE ?",
            arrayOf(since.toString(), if (modern) "DCIM/%" else "%/DCIM/%"),
            "${MediaStore.MediaColumns.DATE_ADDED} ASC, $id ASC",
        )?.use { cursor ->
            while (cursor.moveToNext() && found.size < limit) {
                val isVideo = cursor.getInt(4) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                val collection =
                    if (isVideo) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                found += mapOf(
                    "uri" to ContentUris.withAppendedId(collection, cursor.getLong(0)).toString(),
                    "name" to (cursor.getString(1) ?: "camera_${cursor.getLong(0)}"),
                    "size" to cursor.getLong(2),
                    "added" to cursor.getLong(3),
                )
            }
        }
        return found
    }

    private fun copyMedia(uri: Uri, target: File) {
        val input = context.contentResolver.openInputStream(uri) ?: throw IOException("The file is gone")
        input.use { source -> target.outputStream().use { source.copyTo(it) } }
    }

    private fun conditions(): Map<String, Any> {
        val network = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val battery = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        return mapOf(
            "online" to (network.activeNetwork != null),
            "unmetered" to !network.isActiveNetworkMetered,
            "charging" to battery.isCharging,
            "sdk" to Build.VERSION.SDK_INT,
        )
    }

    private fun <T> withPdf(path: String, action: (PdfRenderer) -> T): T =
        ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY).use { file ->
            PdfRenderer(file).use(action)
        }

    private fun drawPage(pdf: PdfRenderer, number: Int, width: Int): ByteArray =
        pdf.openPage(number).use { page ->
            val height = (width.toLong() * page.height / page.width).toInt().coerceIn(1, width * 4)
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            bitmap.eraseColor(Color.WHITE)
            page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
            val output = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.JPEG, 88, output)
            bitmap.recycle()
            output.toByteArray()
        }
}
