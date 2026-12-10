package org.shelfarr.app.ui.player

import kotlin.random.Random
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.shelfarr.app.ui.formatDuration

class TrackTitleInvariantsTest {
    private val extensions = listOf("mp3", "MP3", "m4b", "M4a", "flac", "ogg", "opus", "aac", "wav", "wma", "mp4")

    @Test
    fun `known names lose only one trailing audio extension and surrounding space`() {
        assertEquals("Chapter 1", trackDisplayTitle("Chapter 1.mp3"))
        assertEquals("Chapter 1", trackDisplayTitle("Chapter 1.MP3"))
        assertEquals("Part 1.2", trackDisplayTitle("Part 1.2"))
        assertEquals("Part 1.2", trackDisplayTitle("Part 1.2.m4b"))
        assertEquals("notes.txt", trackDisplayTitle("notes.txt"))
        assertEquals("a.mp3", trackDisplayTitle("a.mp3.mp3"))
        assertEquals("Track 3", trackDisplayTitle("  Track 3.mp3 \t\n"))
        assertEquals("Track 3", trackDisplayTitle("Track 3 .mp3"))
        assertEquals("", trackDisplayTitle(".mp3"))
        assertEquals("", trackDisplayTitle("   "))
        assertEquals("mp3", trackDisplayTitle("mp3"))
    }

    @Test
    fun `display titles are trimmed, never longer than the trimmed name, and idempotent for one extension`() {
        val random = Random(702)
        val alphabet = "abcXYZ 019._-"
        repeat(2_000) {
            val base = String(CharArray(random.nextInt(0, 14)) { alphabet[random.nextInt(alphabet.length)] })
            val padded = " ".repeat(random.nextInt(0, 3)) + base + " ".repeat(random.nextInt(0, 3))
            val title = trackDisplayTitle(padded)
            assertTrue(padded, title.length <= padded.trim().length)
            assertEquals(padded, title.trim(), title)

            if (trackDisplayTitle(base) == base.trim()) {
                val named = base + "." + extensions[random.nextInt(extensions.size)]
                val once = trackDisplayTitle(named)
                assertEquals(named, base.trim(), once)
                assertEquals(named, once, trackDisplayTitle(once))
            }
        }
    }

    @Test
    fun `durations clamp below zero and keep counting hours past a day`() {
        assertEquals("0:00", formatDuration(0))
        assertEquals("0:00", formatDuration(999))
        assertEquals("0:00", formatDuration(-1))
        assertEquals("0:00", formatDuration(-90_000_000))
        assertEquals("0:00", formatDuration(Long.MIN_VALUE))
        assertEquals("0:59", formatDuration(59_999))
        assertEquals("59:59", formatDuration(3_599_000))
        assertEquals("1:00:00", formatDuration(3_600_000))
        assertEquals("24:00:00", formatDuration(86_400_000))
        assertEquals("25:01:01", formatDuration(90_061_000))
        assertEquals("100:00:00", formatDuration(360_000_000))

        val random = Random(24)
        repeat(1_000) {
            val ms = random.nextLong(0, 400L * 3_600_000)
            val parts = formatDuration(ms).split(':').map(String::toLong)
            val seconds = parts.fold(0L) { total, part -> total * 60 + part }
            assertEquals(ms / 1_000, seconds)
            assertTrue(parts.drop(1).all { it in 0..59 })
        }
    }
}
