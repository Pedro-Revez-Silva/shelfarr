package org.shelfarr.app.core

import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.DateTimeParseException

object ActivityTime {
    const val FUTURE_TOLERANCE_MS = 5 * 60_000L

    const val EARLIEST = 946_684_800_000L

    private val FORMAT: DateTimeFormatter =
        DateTimeFormatter.ofPattern("uuuu-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)

    private val SHAPE = Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})""")

    fun format(epochMs: Long): String = FORMAT.format(Instant.ofEpochMilli(epochMs))

    fun parse(value: String?): Long? {
        if (value == null || !SHAPE.matches(value)) return null
        return try {
            OffsetDateTime.parse(value, DateTimeFormatter.ISO_OFFSET_DATE_TIME).toInstant().toEpochMilli()
        } catch (_: DateTimeParseException) {
            null
        }
    }

    fun isPlausible(epochMs: Long?, now: Long): Boolean =
        epochMs != null && epochMs >= EARLIEST && epochMs <= now + FUTURE_TOLERANCE_MS

    fun next(observed: Long, previous: Long?): Long =
        if (previous != null && previous >= observed && previous <= observed + FUTURE_TOLERANCE_MS) previous + 1 else observed
}
