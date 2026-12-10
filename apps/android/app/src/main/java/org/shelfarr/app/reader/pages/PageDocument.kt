package org.shelfarr.app.reader.pages

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import android.util.LruCache
import androidx.core.graphics.createBitmap
import java.io.Closeable
import java.io.File
import java.io.IOException
import kotlin.math.roundToInt
import kotlin.math.sqrt
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.shelfarr.app.core.ComicArchive
import org.shelfarr.app.core.ComicPage
import org.shelfarr.app.core.UnreadableFile

interface PageDocument : Closeable {
    val pageCount: Int

    suspend fun render(index: Int, maxWidth: Int, maxHeight: Int): Bitmap
}

const val MAX_PAGE_PIXELS = 8_000_000L

internal fun fit(width: Int, height: Int, maxWidth: Int, maxHeight: Int): Pair<Int, Int> {
    val boxWidth = maxWidth.coerceAtLeast(1)
    val boxHeight = maxHeight.coerceAtLeast(1)
    var scale = minOf(boxWidth.toDouble() / width, boxHeight.toDouble() / height)
    val pixels = width * scale * height * scale
    if (pixels > MAX_PAGE_PIXELS) scale *= sqrt(MAX_PAGE_PIXELS / pixels)
    return (width * scale).roundToInt().coerceAtLeast(1) to (height * scale).roundToInt().coerceAtLeast(1)
}

class PdfPages private constructor(
    private val descriptor: ParcelFileDescriptor,
    private val renderer: PdfRenderer,
    private val worker: CoroutineDispatcher,
) : PageDocument {
    private val lock = Any()
    private var closed = false

    override val pageCount: Int = renderer.pageCount

    override suspend fun render(index: Int, maxWidth: Int, maxHeight: Int): Bitmap = withContext(worker) {
        synchronized(lock) {
            if (closed) throw UnreadableFile("This book was closed")
            try {
                renderer.openPage(index).use { page ->
                    if (page.width <= 0 || page.height <= 0) throw UnreadableFile("Page ${index + 1} has no size")
                    val (width, height) = fit(page.width, page.height, maxWidth, maxHeight)
                    val bitmap = createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    bitmap
                }
            } catch (error: IllegalStateException) {
                throw UnreadableFile("Page ${index + 1} couldn't be drawn", error)
            } catch (error: IllegalArgumentException) {
                throw UnreadableFile("Page ${index + 1} couldn't be drawn", error)
            }
        }
    }

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
            runCatching { renderer.close() }
            runCatching { descriptor.close() }
        }
    }

    companion object {
        const val MAX_PAGES = 100_000

        fun open(file: File, worker: CoroutineDispatcher = Dispatchers.IO.limitedParallelism(1)): PdfPages {
            val descriptor = try {
                ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            } catch (error: IOException) {
                throw UnreadableFile("The PDF file is missing", error)
            }
            val renderer = try {
                PdfRenderer(descriptor)
            } catch (error: SecurityException) {
                descriptor.close()
                throw UnreadableFile("This PDF is password-protected, so Shelfarr can't open it", error)
            } catch (error: IOException) {
                descriptor.close()
                throw UnreadableFile("This PDF is damaged or isn't a PDF", error)
            } catch (error: RuntimeException) {
                descriptor.close()
                throw UnreadableFile("This PDF is damaged or isn't a PDF", error)
            }
            val count = renderer.pageCount
            if (count !in 1..MAX_PAGES) {
                renderer.close()
                descriptor.close()
                throw UnreadableFile(if (count < 1) "This PDF has no pages" else "This PDF has more pages than Shelfarr can track")
            }
            return PdfPages(descriptor, renderer, worker)
        }
    }
}

class ComicPages(
    private val archive: ComicArchive,
    private val worker: CoroutineDispatcher = Dispatchers.IO.limitedParallelism(2),
) : PageDocument {
    override val pageCount: Int get() = archive.pageCount

    val pages: List<ComicPage> get() = archive.pages

    override suspend fun render(index: Int, maxWidth: Int, maxHeight: Int): Bitmap = withContext(worker) {
        val page = archive.pages[index]
        val bytes = archive.pageBytes(index)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        val width = bounds.outWidth
        val height = bounds.outHeight
        if (width <= 0 || height <= 0) throw UnreadableFile("Page ${page.position} isn't an image this device can show")
        if (bounds.outMimeType != null && bounds.outMimeType != page.mediaType) {
            throw UnreadableFile("Page ${page.position} isn't the kind of image its page list says")
        }
        if (width > MAX_SIDE || height > MAX_SIDE) throw UnreadableFile("Page ${page.position} is too large to show")
        val (targetWidth, targetHeight) = fit(width, height, maxWidth, maxHeight)
        var sample = 1
        while (width / (sample * 2) >= targetWidth && height / (sample * 2) >= targetHeight) sample *= 2
        while ((width.toLong() / sample) * (height.toLong() / sample) > MAX_PAGE_PIXELS) sample *= 2
        val options = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
            ?: throw UnreadableFile("Page ${page.position} couldn't be decoded")
    }

    override fun close() = archive.close()

    private companion object {
        const val MAX_SIDE = 30_000
    }
}

class PageBitmapCache(maxBytes: Int) {
    private val cache = object : LruCache<String, Bitmap>(maxBytes) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }

    fun get(key: String): Bitmap? = cache.get(key)

    fun put(key: String, bitmap: Bitmap) {
        cache.put(key, bitmap)
    }

    fun clear() = cache.evictAll()

    companion object {
        fun forRuntime(): PageBitmapCache {
            val budget = (Runtime.getRuntime().maxMemory() / 6).coerceIn(16L shl 20, 96L shl 20)
            return PageBitmapCache(budget.toInt())
        }
    }
}
