package org.shelfarr.app.playback

import org.shelfarr.app.core.SavedPosition

class ListeningCheckpoints(private val intervalMs: Long = CHECKPOINT_INTERVAL_MS) {
    private var held: SavedPosition? = null
    private var lastCheckpointAt: Long? = null
    private var pausedAtMs: Long? = null

    fun open(saved: SavedPosition?, firstTrack: String, rewindMs: Long = REWIND_MS): Long {
        val savedMs = saved?.millis() ?: 0
        held = saved ?: SavedPosition(firstTrack, positionSeconds = 0.0)
        pausedAtMs = null
        lastCheckpointAt = null
        return rewound(savedMs, rewindMs)
    }

    fun paused(elapsedMs: Long) {
        if (pausedAtMs == null) pausedAtMs = elapsedMs
    }

    fun movedDeliberately() {
        pausedAtMs = null
        held = null
    }

    fun resumed(
        current: SavedPosition,
        elapsedMs: Long,
        rewindMs: Long,
        quickPauseMs: Long = AudiobookResumeSettings.QUICK_PAUSE_MS,
    ): Long? {
        val pausedAt = pausedAtMs ?: return null
        pausedAtMs = null
        if (rewindMs <= 0 || (quickPauseMs > 0 && elapsedMs - pausedAt <= quickPauseMs)) return null
        val currentMs = current.millis()
        val target = rewound(currentMs, rewindMs)
        if (target >= currentMs) return null
        val place = held
        if (place != null && place.assetId == current.assetId && place.millis() >= currentMs) return null
        held = current
        return target
    }

    fun isActivity(position: SavedPosition): Boolean {
        val place = held ?: return true
        if (position.assetId == place.assetId && position.millis() <= place.millis()) return false
        held = null
        return true
    }

    fun due(elapsedMs: Long): Boolean = lastCheckpointAt?.let { elapsedMs - it >= intervalMs } ?: true

    fun checkpointed(elapsedMs: Long) {
        lastCheckpointAt = elapsedMs
    }

    private fun SavedPosition.millis(): Long = ((positionSeconds ?: 0.0) * 1_000).toLong().coerceAtLeast(0)

    companion object {
        const val REWIND_MS = 5_000L

        const val CHECKPOINT_INTERVAL_MS = 4_000L

        fun rewound(positionMs: Long, rewindMs: Long): Long = (positionMs - rewindMs).coerceAtLeast(0)
    }
}
