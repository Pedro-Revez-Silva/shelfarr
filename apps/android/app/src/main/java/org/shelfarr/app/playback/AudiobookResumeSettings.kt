package org.shelfarr.app.playback

data class AudiobookResumeSettings(
    val afterPauseSeconds: Int = 3,
    val onReopenSeconds: Int = 5,
) {
    val afterPauseMs: Long get() = afterPauseSeconds.coerceIn(0, MAX_SECONDS) * 1_000L
    val onReopenMs: Long get() = onReopenSeconds.coerceIn(0, MAX_SECONDS) * 1_000L

    companion object {
        const val QUICK_PAUSE_MS = 30_000L
        const val MAX_SECONDS = 15
    }
}
