package org.shelfarr.app.update

import android.util.Log
import java.io.File
import java.io.IOException
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json

@Serializable
data class SavedUpdate(
    @SerialName("last_checked_at") val lastCheckedAtMs: Long? = null,
    @SerialName("last_attempt_at") val lastAttemptAtMs: Long? = null,
    @SerialName("release") val release: String? = null,
    @SerialName("artifact") val artifact: String? = null,
    @SerialName("session_id") val sessionId: Int? = null,
    @SerialName("feed_kind") val feedKind: String? = null,
    @SerialName("feed_url") val feedUrl: String? = null,
    @SerialName("feed_server") val feedServer: String? = null,
    @SerialName("server_api_versions") val serverApiVersions: List<Int>? = null,
)

class UpdateStore(private val file: File) {
    private val json = Json { ignoreUnknownKeys = true }

    @Synchronized
    fun read(): SavedUpdate {
        if (!file.exists() || file.length() > MAX_BYTES) return SavedUpdate()
        return try {
            json.decodeFromString(SavedUpdate.serializer(), file.readText())
        } catch (error: SerializationException) {
            Log.w(TAG, "Discarding unreadable updater state", error)
            SavedUpdate()
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "Discarding unreadable updater state", error)
            SavedUpdate()
        } catch (error: IOException) {
            Log.w(TAG, "Could not read updater state", error)
            SavedUpdate()
        }
    }

    @Synchronized
    fun write(state: SavedUpdate) {
        try {
            file.parentFile?.mkdirs()
            val temporary = File(file.path + ".tmp")
            temporary.writeText(json.encodeToString(SavedUpdate.serializer(), state))
            if (!temporary.renameTo(file)) throw IOException("Could not replace ${file.name}")
        } catch (error: IOException) {
            Log.w(TAG, "Could not save updater state", error)
        }
    }

    @Synchronized
    fun update(change: (SavedUpdate) -> SavedUpdate): SavedUpdate = change(read()).also(::write)

    private companion object {
        const val TAG = "ShelfarrUpdater"
        const val MAX_BYTES = 32L * 1024
    }
}
