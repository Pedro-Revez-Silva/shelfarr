package org.shelfarr.app.core

import kotlin.math.roundToLong
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

data class AudioChapter(val title: String?, val startMs: Long, val endMs: Long? = null)

data class AudioTimeline(val durationMs: Long?, val chapters: List<AudioChapter>) {
    companion object {
        fun from(wire: JsonElement?): AudioTimeline? {
            val fields = wire as? JsonObject ?: return null
            val durationMs = fields["duration_seconds"].secondsAsMs()?.takeIf { it > 0 }
            return AudioTimeline(durationMs, chapters(fields["chapters"], durationMs).orEmpty())
        }

        private fun chapters(wire: JsonElement?, durationMs: Long?): List<AudioChapter>? {
            val entries = wire as? JsonArray ?: return null
            val parsed = entries.map { entry -> chapter(entry, durationMs) ?: return null }
            return parsed.sortedBy { it.startMs }.distinctBy { it.startMs }
        }

        private fun chapter(wire: JsonElement, durationMs: Long?): AudioChapter? {
            val fields = wire as? JsonObject ?: return null
            val startMs = fields["start_seconds"].secondsAsMs()?.takeIf { it >= 0 } ?: return null
            val endMs = fields["end_seconds"].secondsAsMs()?.takeIf { it > startMs } ?: return null
            if (durationMs != null && startMs >= durationMs) return null
            val title = (fields["title"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.takeIf(String::isNotBlank)
            return AudioChapter(title, startMs, durationMs?.let { minOf(endMs, it) } ?: endMs)
        }

        private fun JsonElement?.secondsAsMs(): Long? {
            val primitive = this as? JsonPrimitive ?: return null
            if (primitive.isString) return null
            val seconds = primitive.doubleOrNull?.takeIf(Double::isFinite) ?: return null
            return (seconds * 1_000).roundToLong()
        }
    }
}

data class ChapterSpan(val index: Int, val chapter: AudioChapter, val startMs: Long, val endMs: Long?) {
    val title: String get() = chapter.title ?: "Chapter ${index + 1}"
    val durationMs: Long? get() = endMs?.let { it - startMs }

    fun elapsedMs(positionMs: Long): Long = (positionMs - startMs).coerceIn(0, durationMs ?: Long.MAX_VALUE)

    fun remainingMs(positionMs: Long): Long? = endMs?.let { end -> (end - positionMs).coerceIn(0, end - startMs) }
}

object ChapterTimeline {
    fun span(chapters: List<AudioChapter>, index: Int, trackDurationMs: Long?): ChapterSpan? {
        val chapter = chapters.getOrNull(index) ?: return null
        val boundary = chapters.getOrNull(index + 1)?.startMs ?: trackDurationMs
        val endMs = listOfNotNull(chapter.endMs, boundary).minOrNull()?.takeIf { it > chapter.startMs }
        return ChapterSpan(index, chapter, chapter.startMs, endMs)
    }

    fun active(chapters: List<AudioChapter>, positionMs: Long, trackDurationMs: Long?): ChapterSpan? {
        val index = chapters.indexOfLast { it.startMs <= positionMs }
        val span = span(chapters, index, trackDurationMs) ?: return null
        val endMs = span.endMs ?: return span
        val atTrackEnd = trackDurationMs != null && endMs >= trackDurationMs
        return span.takeIf { positionMs < endMs || atTrackEnd }
    }

    fun bookRemainingMs(trackDurationsMs: List<Long?>, trackIndex: Int, positionMs: Long): Long? {
        if (trackIndex !in trackDurationsMs.indices) return null
        val remaining = trackDurationsMs.drop(trackIndex).map { duration -> duration?.takeIf { it > 0 } ?: return null }
        return (remaining.first() - positionMs).coerceAtLeast(0) + remaining.drop(1).sum()
    }

    fun bookPositionMs(trackDurationsMs: List<Long?>, trackIndex: Int, positionMs: Long): Long? {
        if (trackIndex !in trackDurationsMs.indices) return null
        val earlier = trackDurationsMs.take(trackIndex).map { duration -> duration?.takeIf { it > 0 } ?: return null }
        return earlier.sum() + positionMs
    }
}
