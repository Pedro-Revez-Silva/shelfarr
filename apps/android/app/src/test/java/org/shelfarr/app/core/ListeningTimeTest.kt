package org.shelfarr.app.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ListeningTimeTest {
    @Test
    fun `whole-book time left reads in compact hours and minutes`() {
        assertEquals("6h 42m left", ListeningTime.bookTimeLeft((6 * 3_600 + 42 * 60 + 59) * 1_000L))
        assertEquals("42m left", ListeningTime.bookTimeLeft(42 * 60_000L + 30_000))
        assertEquals("1m left", ListeningTime.bookTimeLeft(60_000))
        assertEquals("2h left", ListeningTime.bookTimeLeft(2 * 3_600_000L + 59_999))
        assertEquals("1h 1m left", ListeningTime.bookTimeLeft(3_660_000))
        assertEquals("120h 5m left", ListeningTime.bookTimeLeft(120 * 3_600_000L + 300_000))
    }

    @Test
    fun `whole-book time under a minute never reads as zero`() {
        assertEquals("< 1m left", ListeningTime.bookTimeLeft(59_999))
        assertEquals("< 1m left", ListeningTime.bookTimeLeft(0))
        assertEquals("< 1m left", ListeningTime.bookTimeLeft(-5_000))
    }

    @Test
    fun `sleep time remaining uses the deadline clock and guards overflow`() {
        assertNull(ListeningTime.sleepRemainingMs(null, 1_000))
        assertEquals(900_000L, ListeningTime.sleepRemainingMs(1_900_000, 1_000_000))
        assertEquals(1L, ListeningTime.sleepRemainingMs(1_000_001, 1_000_000))
        assertNull(ListeningTime.sleepRemainingMs(1_000_000, 1_000_000))
        assertNull(ListeningTime.sleepRemainingMs(1_000_000, 4_000_000))
        assertEquals(Long.MAX_VALUE, ListeningTime.sleepRemainingMs(Long.MAX_VALUE, -10))
        assertNull(ListeningTime.sleepRemainingMs(-10, Long.MAX_VALUE))
    }

    @Test
    fun `a sleep countdown starts on the whole duration and never shows zero`() {
        assertEquals("15:00", ListeningTime.sleepCountdown(900_000))
        assertEquals("15:00", ListeningTime.sleepCountdown(899_001))
        assertEquals("14:59", ListeningTime.sleepCountdown(899_000))
        assertEquals("0:42", ListeningTime.sleepCountdown(41_200))
        assertEquals("0:01", ListeningTime.sleepCountdown(1))
        assertEquals("1:00:00", ListeningTime.sleepCountdown(3_600_000))
        assertEquals("1:05:12", ListeningTime.sleepCountdown(3_911_500))
        assertEquals("59:59", ListeningTime.sleepCountdown(3_599_000))
        assertNull(ListeningTime.sleepCountdown(0))
        assertNull(ListeningTime.sleepCountdown(-1))
    }

    @Test
    fun `the next tick lands exactly when the shown second changes`() {
        assertEquals(1_000L, ListeningTime.nextTickMs(900_000))
        assertEquals(500L, ListeningTime.nextTickMs(899_500))
        assertEquals(1L, ListeningTime.nextTickMs(899_001))
        assertEquals(1L, ListeningTime.nextTickMs(1))
        for (remaining in listOf(1L, 999L, 1_000L, 1_001L, 61_234L, 3_600_000L, 3_911_500L)) {
            val next = ListeningTime.nextTickMs(remaining)
            assertTrue(next in 1..1_000)
            assertEquals(ListeningTime.sleepCountdown(remaining), ListeningTime.sleepCountdown(remaining - next + 1))
            assertTrue(ListeningTime.sleepCountdown(remaining) != ListeningTime.sleepCountdown(remaining - next))
        }
    }
}
