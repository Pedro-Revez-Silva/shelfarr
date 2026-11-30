package org.shelfarr.app.playback

import org.shelfarr.app.core.SavedPosition

/**
 * When listening becomes a saved checkpoint, and where a resume restarts.
 *
 * Pure state, driven by [PlaybackController] from Media3 callbacks so it can be tested
 * without a player:
 * - While playing, a checkpoint is due at most every [intervalMs] of elapsed time.
 * - The rewound pre-roll is not new activity: the place resumed from stays the saved
 *   checkpoint until playback passes it or the listener deliberately moves.
 */
class ListeningCheckpoints(private val intervalMs: Long = CHECKPOINT_INTERVAL_MS) {
    private var held: SavedPosition? = null
    private var lastCheckpointAt: Long? = null
    private var pausedAtMs: Long? = null

    /**
     * A saved place, or the start of [firstTrack] when there is none, is being opened.
     * Returns where to start in its track, in milliseconds. Opening is not activity, so
     * the place itself is held until playback moves beyond it.
     */
    fun open(saved: SavedPosition?, firstTrack: String, rewindMs: Long = REWIND_MS): Long {
        val savedMs = saved?.millis() ?: 0
        held = saved ?: SavedPosition(firstTrack, positionSeconds = 0.0)
        pausedAtMs = null
        lastCheckpointAt = null
        return rewound(savedMs, rewindMs)
    }

    /** Playback was paused, by anyone: the next requested play is a resume. */
    fun paused(elapsedMs: Long) {
        if (pausedAtMs == null) pausedAtMs = elapsedMs
    }

    /** The listener chose a place or track: no rewind for it, and it is real activity. */
    fun movedDeliberately() {
        pausedAtMs = null
        held = null
    }

    /**
     * Someone asked to play at [current]. Returns the earlier place to restart from when
     * this resumes paused playback, or null to carry on where it is.
     */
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
        // A pause inside the same replay continues it without another rewind.
        val place = held
        if (place != null && place.assetId == current.assetId && place.millis() >= currentMs) return null
        held = current
        return target
    }

    /** False while [position] is only the opened place or the replayed pre-roll before it. */
    fun isActivity(position: SavedPosition): Boolean {
        val place = held ?: return true
        if (position.assetId == place.assetId && position.millis() <= place.millis()) return false
        held = null
        return true
    }

    /** Whether a periodic checkpoint is due at [elapsedMs] (a monotonic clock). */
    fun due(elapsedMs: Long): Boolean = lastCheckpointAt?.let { elapsedMs - it >= intervalMs } ?: true

    fun checkpointed(elapsedMs: Long) {
        lastCheckpointAt = elapsedMs
    }

    private fun SavedPosition.millis(): Long = ((positionSeconds ?: 0.0) * 1_000).toLong().coerceAtLeast(0)

    companion object {
        const val REWIND_MS = 5_000L

        /**
         * Ticks come every half second, so checking at four seconds keeps the gap between
         * checkpoints under five seconds even when a tick runs late.
         */
        const val CHECKPOINT_INTERVAL_MS = 4_000L

        fun rewound(positionMs: Long, rewindMs: Long): Long = (positionMs - rewindMs).coerceAtLeast(0)
    }
}
