package org.shelfarr.app.core

import java.io.IOException

const val TEST_EPOCH = 1_794_042_000_000L

class MemoryStore : ProgressStore {
    val records = HashMap<String, LocalProgress>()

    var failWrites = false

    override suspend fun get(publicationId: String) = records[publicationId]

    override suspend fun put(record: LocalProgress) {
        if (failWrites) throw IOException("No space left on device")
        records[record.publicationId] = record
    }

    override suspend fun unsynced() = records.values.sendable()
}

class ContractServer(
    private val now: () -> Long,
    private val assets: Set<String> = setOf("a", "b"),
) {
    var stored: Progress? = null

    var knowsActivityTime = true

    val received = mutableListOf<ProgressUpdate>()

    val failBefore = ArrayDeque<ApiException>()

    var loseResponses = 0

    fun remote(): ProgressRemote = ProgressRemote { _, update -> save(update) }

    fun save(update: ProgressUpdate): Progress {
        received += update
        failBefore.removeFirstOrNull()?.let { throw it }
        val saved = apply(update)
        if (loseResponses > 0) {
            loseResponses--
            throw ApiException.Offline()
        }
        return saved
    }

    private fun apply(update: ProgressUpdate): Progress {
        if (update.assetId !in assets) throw ApiException.Rejected("invalid")
        val observed = if (knowsActivityTime) {
            update.observedAt?.let { ActivityTime.parse(it) ?: throw ApiException.Rejected("invalid") }
        } else {
            null
        }
        if (observed != null && observed > now() + ActivityTime.FUTURE_TOLERANCE_MS) throw ApiException.Rejected("invalid")
        val resolve = knowsActivityTime && update.resolveConflict == true

        val current = stored
        if (current != null && current.clientMutationId == update.clientMutationId) {
            if (samePlace(current, update) && current.observedAtEpochMs == observed) return current
            throw ApiException.ProgressConflict(current)
        }
        if ((current?.version ?: 0) != update.expectedVersion) throw ApiException.ProgressConflict(current)
        if (current != null && !resolve) {
            val storedTime = current.observedAtEpochMs
            if (storedTime != null && observed != null) {
                if (observed < storedTime) throw ApiException.ProgressConflict(current)
                if (observed == storedTime && !samePlace(current, update)) throw ApiException.ProgressConflict(current)
            }
        }
        return Progress(
            assetId = update.assetId,
            locator = update.locator,
            positionSeconds = update.positionSeconds,
            version = (current?.version ?: 0) + 1,
            updatedAt = ActivityTime.format(now()),
            clientMutationId = update.clientMutationId,
            observedAt = observed?.let(ActivityTime::format),
        ).also { stored = it }
    }

    private fun samePlace(progress: Progress, update: ProgressUpdate) =
        progress.assetId == update.assetId && progress.locator == update.locator && progress.positionSeconds == update.positionSeconds
}
