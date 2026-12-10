package org.shelfarr.app.core

import java.util.Locale

object ListeningTime {
    fun bookTimeLeft(remainingMs: Long): String {
        val minutes = remainingMs.coerceAtLeast(0) / 60_000
        val hours = minutes / 60
        val rest = minutes % 60
        return when {
            minutes < 1 -> "< 1m left"
            hours == 0L -> "${rest}m left"
            rest == 0L -> "${hours}h left"
            else -> "${hours}h ${rest}m left"
        }
    }

    fun sleepRemainingMs(endsAtMs: Long?, nowMs: Long): Long? {
        val endsAt = endsAtMs ?: return null
        if (endsAt <= nowMs) return null
        val diff = endsAt - nowMs
        return if (diff > 0) diff else Long.MAX_VALUE
    }

    fun sleepCountdown(remainingMs: Long): String? {
        if (remainingMs <= 0) return null
        val total = (remainingMs - 1) / 1_000 + 1
        val hours = total / 3_600
        val minutes = (total % 3_600) / 60
        val seconds = total % 60
        return if (hours > 0) {
            String.format(Locale.ROOT, "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            String.format(Locale.ROOT, "%d:%02d", minutes, seconds)
        }
    }

    fun nextTickMs(remainingMs: Long): Long = (remainingMs - 1).mod(1_000L) + 1
}
