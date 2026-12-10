package org.shelfarr.app.core

enum class ReadingFormat(
    val wire: String,
    val label: String,
    val maxBytes: Long,
) {
    EPUB("epub", "EPUB", Long.MAX_VALUE),
    PDF("pdf", "PDF", 500L shl 20),
    CBZ("cbz", "Comic (CBZ)", 2L shl 30),
    ;

    val isPaged: Boolean get() = this != EPUB

    companion object {
        fun fromWire(value: String?): ReadingFormat? = entries.firstOrNull { it.wire == value }
    }
}

const val READER_FORMATS_HEADER = "X-Shelfarr-Reader-Formats"

val READER_FORMATS: String = ReadingFormat.entries.joinToString(",") { it.wire }

const val PDF_MEDIA_TYPE = "application/pdf"
const val CBZ_MEDIA_TYPE = "application/vnd.comicbook+zip"

sealed interface FormatChoice {
    data class Use(val asset: Asset) : FormatChoice

    data class Ask(val options: List<Asset>) : FormatChoice
    data object None : FormatChoice

    companion object {
        fun decide(publication: Publication, saved: SavedPosition?, downloadedAssetId: String? = null): FormatChoice {
            val readable = publication.readingAssets
            if (readable.isEmpty()) return None
            readable.firstOrNull { it.id == saved?.assetId }?.let { return Use(it) }
            readable.firstOrNull { it.id == downloadedAssetId }?.let { return Use(it) }
            return if (readable.size == 1) Use(readable.single()) else Ask(readable)
        }
    }
}
