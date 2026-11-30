package org.shelfarr.app.core

import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class AudioTimelineTest {
    private fun asset(timeline: String?): Asset {
        val field = timeline?.let { ""","audio_timeline":$it""" }.orEmpty()
        return ApiJson.decodeFromString(
            """{"id":"t","filename":"t.m4b","media_type":"audio/mp4","format":"m4b","content_url":"/c/t"$field}""",
        )
    }

    private fun format(ms: Long) = "${ms / 1_000}s"

    @Test
    fun `an older server's asset has no timeline and decodes as before`() {
        val older = asset(null)
        assertNull(older.audioTimeline)
        assertEquals(Asset("t", "t.m4b", "audio/mp4", "m4b", 0, "/c/t"), older)
    }

    @Test
    fun `a qualified timeline decodes in milliseconds, ordered, with blank titles unnamed`() {
        val timeline = asset(
            """{"duration_seconds":600.5,"chapters":[
                {"title":"Two","start_seconds":300,"end_seconds":600.5},
                {"title":" ","start_seconds":0,"end_seconds":300.25}]}""",
        ).audioTimeline
        assertEquals(
            AudioTimeline(600_500, listOf(AudioChapter(null, 0, 300_250), AudioChapter("Two", 300_000, 600_500))),
            timeline,
        )
    }

    @Test
    fun `an unknown duration or a missing chapter list keeps whatever is known`() {
        assertEquals(AudioTimeline(null, listOf(AudioChapter("A", 0, 90_000))), asset(
            """{"duration_seconds":null,"chapters":[{"title":"A","start_seconds":0,"end_seconds":90}]}""",
        ).audioTimeline)
        assertEquals(AudioTimeline(120_000, emptyList()), asset("""{"duration_seconds":120}""").audioTimeline)
    }

    @Test
    fun `one unusable chapter discards the server's chapters but keeps its duration`() {
        val unusable = listOf(
            """{"title":"A","start_seconds":-1,"end_seconds":10}""",
            """{"title":"A","start_seconds":10,"end_seconds":10}""",
            """{"title":"A","start_seconds":"0","end_seconds":10}""",
            """{"title":"A","start_seconds":0}""",
            """{"title":"A","start_seconds":700,"end_seconds":800}""",
            """"Chapter"""",
        )
        unusable.forEach { bad ->
            val timeline = asset(
                """{"duration_seconds":600,"chapters":[{"title":"Fine","start_seconds":0,"end_seconds":60},$bad]}""",
            ).audioTimeline
            assertEquals(bad, AudioTimeline(600_000, emptyList()), timeline)
        }
    }

    @Test
    fun `an end past the duration stops at the duration`() {
        val timeline = asset("""{"duration_seconds":100,"chapters":[{"title":"A","start_seconds":0,"end_seconds":100.4}]}""").audioTimeline
        assertEquals(listOf(AudioChapter("A", 0, 100_000)), timeline?.chapters)
    }

    @Test
    fun `a malformed timeline is ignored and never fails the asset`() {
        listOf("\"soon\"", "[]", "42", """{"duration_seconds":"600","chapters":{}}""").forEach { wire ->
            val decoded = asset(wire)
            assertEquals("t", decoded.id)
            val timeline = decoded.audioTimeline
            assertEquals(wire, null to emptyList<AudioChapter>(), timeline?.durationMs to timeline?.chapters.orEmpty())
        }
    }

    @Test
    fun `a stored asset keeps its timeline through a round trip and adds no fields`() {
        val original = asset("""{"duration_seconds":60,"chapters":[{"title":"A","start_seconds":0,"end_seconds":60}]}""")
        val encoded = ApiJson.encodeToString(original)
        val keys = Json.parseToJsonElement(encoded).jsonObject.keys
        assertFalse(keys.toString(), "audioTimeline" in keys)
        assertEquals(original.audioTimeline, ApiJson.decodeFromString<Asset>(encoded).audioTimeline)
        assertEquals(original.audioTimelineWire as JsonObject, ApiJson.decodeFromString<Asset>(encoded).audioTimelineWire)
    }

    private val embedded = listOf(AudioChapter("One", 0), AudioChapter("Two", 120_000), AudioChapter("Three", 300_000))

    @Test
    fun `an embedded chapter ends where the next begins and the last at the track's end`() {
        assertEquals(ChapterSpan(1, embedded[1], 120_000, 300_000), ChapterTimeline.active(embedded, 150_000, 500_000))
        assertEquals(ChapterSpan(2, embedded[2], 300_000, 500_000), ChapterTimeline.active(embedded, 499_000, 500_000))
        assertEquals(ChapterSpan(2, embedded[2], 300_000, 500_000), ChapterTimeline.active(embedded, 500_000, 500_000))
        assertEquals(ChapterSpan(2, embedded[2], 300_000, null), ChapterTimeline.active(embedded, 310_000, null))
    }

    @Test
    fun `a chapter is entered exactly at its start`() {
        assertEquals(0, ChapterTimeline.active(embedded, 119_999, 500_000)?.index)
        assertEquals(1, ChapterTimeline.active(embedded, 120_000, 500_000)?.index)
    }

    @Test
    fun `audio before the first chapter or in a gap between chapters belongs to no chapter`() {
        val spaced = listOf(AudioChapter("A", 10_000, 60_000), AudioChapter("B", 90_000, 120_000))
        assertNull(ChapterTimeline.active(spaced, 5_000, 200_000))
        assertNull(ChapterTimeline.active(spaced, 70_000, 200_000))
        assertNull(ChapterTimeline.active(spaced, 150_000, 200_000))
        assertEquals(ChapterSpan(1, spaced[1], 90_000, 120_000), ChapterTimeline.active(spaced, 100_000, 200_000))
    }

    @Test
    fun `an end overlapping the next chapter stops at the next chapter`() {
        val overlapping = listOf(AudioChapter("A", 0, 150_000), AudioChapter("B", 120_000))
        assertEquals(ChapterSpan(0, overlapping[0], 0, 120_000), ChapterTimeline.active(overlapping, 60_000, 200_000))
    }

    @Test
    fun `chapter elapsed and remaining stay inside the chapter`() {
        val span = ChapterSpan(1, embedded[1], 120_000, 300_000)
        assertEquals(30_000L, span.elapsedMs(150_000))
        assertEquals(150_000L, span.remainingMs(150_000))
        assertEquals(180_000L, span.durationMs)
        assertEquals(0L, span.elapsedMs(100_000))
        assertEquals(0L, span.remainingMs(400_000))
        assertEquals("Two", span.title)
        assertEquals("Chapter 4", ChapterSpan(3, AudioChapter(null, 0), 0, null).title)
        assertNull(ChapterSpan(3, AudioChapter(null, 0), 0, null).remainingMs(10))
    }

    @Test
    fun `whole-book remaining needs every track's length`() {
        assertEquals(40_000L + 200_000 + 300_000, ChapterTimeline.bookRemainingMs(listOf(100_000, 100_000, 200_000, 300_000), 1, 60_000))
        assertNull(ChapterTimeline.bookRemainingMs(listOf(100_000, 100_000, null), 1, 60_000))
        assertEquals(240_000L, ChapterTimeline.bookRemainingMs(listOf(null, 100_000, 200_000), 1, 60_000))
        assertNull(ChapterTimeline.bookRemainingMs(listOf(100_000, 0), 0, 0))
        assertEquals(0L, ChapterTimeline.bookRemainingMs(listOf(100_000), 0, 120_000))
        assertNull(ChapterTimeline.bookRemainingMs(emptyList(), 0, 0))
    }

    @Test
    fun `whole-book position needs only the lengths of earlier tracks`() {
        assertEquals(160_000L, ChapterTimeline.bookPositionMs(listOf(100_000, 100_000, null), 1, 60_000))
        assertNull(ChapterTimeline.bookPositionMs(listOf(null, 100_000), 1, 60_000))
        assertEquals(60_000L, ChapterTimeline.bookPositionMs(listOf(null), 0, 60_000))
    }

    @Test
    fun `go to time reads M SS and H MM SS exactly`() {
        assertEquals(0L, GoToTime.parseMs("0:00"))
        assertEquals(754_000L, GoToTime.parseMs(" 12:34 "))
        assertEquals(5_400_000L, GoToTime.parseMs("90:00"))
        assertEquals(3_723_000L, GoToTime.parseMs("1:02:03"))
        listOf("", "12", "1:2", "1:60", "1:00:60", "1:60:00", "-1:00", "1:00.5", "a:bc", "1::00", "1:00:00:00").forEach {
            assertNull(it, GoToTime.parseMs(it))
        }
    }

    @Test
    fun `go to time in a chapter is measured from the chapter's start and kept inside it`() {
        val chapter = ChapterSpan(1, embedded[1], 120_000, 300_000)
        assertEquals(GoToTarget.Position(150_000), GoToTime.resolve("0:30", chapter, 500_000, ::format))
        assertEquals(GoToTarget.Position(300_000), GoToTime.resolve("3:00", chapter, 500_000, ::format))
        assertEquals(
            GoToTarget.Invalid("That's past the end of this chapter (180s)."),
            GoToTime.resolve("3:01", chapter, 500_000, ::format),
        )
        assertEquals(GoToTarget.Invalid(GoToTime.FORMAT_MESSAGE), GoToTime.resolve("3", chapter, 500_000, ::format))
    }

    @Test
    fun `go to time in a chapter of unknown end is bounded by the track`() {
        val open = ChapterSpan(2, embedded[2], 300_000, null)
        assertEquals(GoToTarget.Position(500_000), GoToTime.resolve("3:20", open, 500_000, ::format))
        assertEquals(GoToTarget.Invalid("That's past the end of this chapter (200s)."), GoToTime.resolve("3:21", open, 500_000, ::format))
        assertEquals(GoToTarget.Position(1_500_000), GoToTime.resolve("20:00", open, null, ::format))
    }

    @Test
    fun `go to time without a chapter is measured from the track's start`() {
        assertEquals(GoToTarget.Position(3_723_000), GoToTime.resolve("1:02:03", null, 4_000_000, ::format))
        assertEquals(
            GoToTarget.Invalid("That's past the end of this audio file (4000s)."),
            GoToTime.resolve("1:10:00", null, 4_000_000, ::format),
        )
    }

    @Test
    fun `go to a book time uses the known file boundaries`() {
        val lengths = listOf(100_000L, 200_000L)
        assertEquals(GoToTarget.Position(0, 1), GoToTime.resolveBook("1:40", lengths, ::format))
        assertEquals(GoToTarget.Position(200_000, 1), GoToTime.resolveBook("5:00", lengths, ::format))
        assertEquals(GoToTarget.Invalid("That's past the end of this book (300s)."),
            GoToTime.resolveBook("5:01", lengths, ::format))
        assertEquals(GoToTarget.Position(60_000, 0), GoToTime.resolveBook("1:00", listOf(100_000, null), ::format))
        assertEquals(GoToTarget.Invalid("A file length is unknown. Try From file start or choose a chapter."),
            GoToTime.resolveBook("1:41", listOf(100_000, null), ::format))
    }
}
