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

sealed interface GoToTarget {
    data class Position(val positionMs: Long, val trackIndex: Int = 0) : GoToTarget
    data class Invalid(val message: String) : GoToTarget
}

object GoToTime {
    const val FORMAT_MESSAGE = "Enter a time as M:SS or H:MM:SS."

    private val minutesSeconds = Regex("""(\d{1,4}):([0-5]\d)""")
    private val hoursMinutesSeconds = Regex("""(\d{1,3}):([0-5]\d):([0-5]\d)""")

    fun parseMs(text: String): Long? {
        val trimmed = text.trim()
        hoursMinutesSeconds.matchEntire(trimmed)?.destructured?.let { (hours, minutes, seconds) ->
            return ((hours.toLong() * 60 + minutes.toLong()) * 60 + seconds.toLong()) * 1_000
        }
        minutesSeconds.matchEntire(trimmed)?.destructured?.let { (minutes, seconds) ->
            return (minutes.toLong() * 60 + seconds.toLong()) * 1_000
        }
        return null
    }

    fun resolve(text: String, chapter: ChapterSpan?, trackDurationMs: Long?, format: (Long) -> String): GoToTarget {
        val offsetMs = parseMs(text) ?: return GoToTarget.Invalid(FORMAT_MESSAGE)
        if (chapter != null) {
            val lengthMs = chapter.durationMs ?: trackDurationMs?.let { it - chapter.startMs }
            if (lengthMs != null && offsetMs > lengthMs) {
                return GoToTarget.Invalid("That's past the end of this chapter (${format(lengthMs)}).")
            }
            return GoToTarget.Position(chapter.startMs + offsetMs)
        }
        if (trackDurationMs != null && offsetMs > trackDurationMs) {
            return GoToTarget.Invalid("That's past the end of this audio file (${format(trackDurationMs)}).")
        }
        return GoToTarget.Position(offsetMs)
    }

    fun resolveBook(text: String, trackDurationsMs: List<Long?>, format: (Long) -> String): GoToTarget {
        val offsetMs = parseMs(text) ?: return GoToTarget.Invalid(FORMAT_MESSAGE)
        var remainingMs = offsetMs
        for ((index, length) in trackDurationsMs.withIndex()) {
            if (remainingMs == 0L) return GoToTarget.Position(0, index)
            val duration = length?.takeIf { it > 0 }
                ?: return GoToTarget.Invalid("A file length is unknown. Try From file start or choose a chapter.")
            if (remainingMs < duration || (remainingMs == duration && index == trackDurationsMs.lastIndex)) {
                return GoToTarget.Position(remainingMs, index)
            }
            remainingMs -= duration
        }
        return GoToTarget.Invalid("That's past the end of this book (${format(offsetMs - remainingMs)}).")
    }
}
