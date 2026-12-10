package org.shelfarr.app.core

import java.io.File
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject

@Serializable
data class SavedPosition(
    val assetId: String,
    val locator: JsonObject? = null,
    val positionSeconds: Double? = null,
) {
    fun samePlaceAs(progress: Progress): Boolean =
        assetId == progress.assetId && locator == progress.locator && positionSeconds == progress.positionSeconds

    companion object {
        fun from(progress: Progress): SavedPosition =
            SavedPosition(progress.assetId, progress.locator, progress.positionSeconds)
    }
}

@Serializable
data class PendingMutation(
    val position: SavedPosition,
    val expectedVersion: Int,
    val mutationId: String,
    val observedAtEpochMs: Long? = null,
    val resolveConflict: Boolean = false,
) {
    fun toUpdate(): ProgressUpdate = ProgressUpdate(
        assetId = position.assetId,
        locator = position.locator,
        positionSeconds = position.positionSeconds,
        expectedVersion = expectedVersion,
        clientMutationId = mutationId,
        observedAt = observedAtEpochMs?.let(ActivityTime::format),
        resolveConflict = true.takeIf { resolveConflict },
    )
}

@Serializable
data class LocalProgress(
    val publicationId: String,
    val position: SavedPosition? = null,
    val baseVersion: Int = 0,
    val dirty: Boolean = false,
    val pending: PendingMutation? = null,
    val conflict: Progress? = null,
    val updatedAtEpochMs: Long = 0,
    val observedAtEpochMs: Long? = null,
    val assetIds: List<String>? = null,
    val rejected: Boolean = false,
) {
    val hasUnsyncedChanges: Boolean get() = dirty || pending != null
}

interface ProgressStore {
    suspend fun get(publicationId: String): LocalProgress?

    suspend fun put(record: LocalProgress)
    suspend fun unsynced(): List<LocalProgress>
}

internal fun Collection<LocalProgress>.sendable(): List<LocalProgress> =
    filter { it.hasUnsyncedChanges && it.conflict == null && !it.rejected }

class FileProgressStore(private val file: File) : ProgressStore {
    private val mutex = Mutex()
    private var records: MutableMap<String, LocalProgress>? = null
    private var closed = false

    suspend fun close() = mutex.withLock { closed = true }

    override suspend fun get(publicationId: String): LocalProgress? = mutex.withLock { loaded()[publicationId] }

    override suspend fun put(record: LocalProgress): Unit = mutex.withLock {
        if (closed) return@withLock
        val all = loaded()
        all[record.publicationId] = record
        withContext(Dispatchers.IO) {
            file.parentFile?.mkdirs()
            val temporary = File(file.path + ".tmp")
            temporary.writeText(ApiJson.encodeToString<Map<String, LocalProgress>>(all))
            if (!temporary.renameTo(file)) throw IOException("Could not save progress")
        }
    }

    override suspend fun unsynced(): List<LocalProgress> = mutex.withLock { loaded().values.sendable() }

    private suspend fun loaded(): MutableMap<String, LocalProgress> {
        records?.let { return it }
        val parsed = withContext(Dispatchers.IO) {
            if (!file.exists()) return@withContext null
            val text = file.readText()
            try {
                ApiJson.decodeFromString<Map<String, LocalProgress>>(text)
            } catch (_: SerializationException) {
                setAside()
                null
            } catch (_: IllegalArgumentException) {
                setAside()
                null
            }
        }
        return (parsed?.toMutableMap() ?: mutableMapOf()).also { records = it }
    }

    private fun setAside() {
        file.renameTo(File(file.path + ".damaged"))
    }
}
