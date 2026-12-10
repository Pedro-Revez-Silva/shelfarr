package org.shelfarr.app.reader

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

internal class ReadingRestoration(opening: JsonObject?) {
    private var anchor = opening
    private var established = false
    private var reading = false

    fun adopt(current: JsonObject) {
        anchor = current
        established = true
        reading = false
    }

    fun isOpening(current: JsonObject): Boolean {
        if (established) return false
        val start = anchor
        return start == null || isRestoredPlace(start, current)
    }

    fun isReading(current: JsonObject): Boolean {
        if (reading) return true
        val start = anchor
        if (!established && (start == null || isRestoredPlace(start, current))) {
            anchor = current
            established = true
            return false
        }
        if (established && start != null &&
            current.string("href")?.trimStart('/') == start.string("href")?.trimStart('/') &&
            current.progression() == start.progression()
        ) return false
        reading = true
        return true
    }
}

private const val RESTORE_BEFORE = 0.02
private const val RESTORE_AFTER = 0.0005

internal fun isRestoredPlace(start: JsonObject, current: JsonObject): Boolean {
    val href = current.string("href") ?: return false
    if (href.trimStart('/') != start.string("href")?.trimStart('/')) return false
    if (start.progression() == null && start.hasFragment()) return true
    val opened = start.progression() ?: 0.0
    val now = current.progression() ?: 0.0
    return now >= opened - RESTORE_BEFORE && now <= opened + RESTORE_AFTER
}

private fun JsonObject.string(key: String): String? = runCatching { this[key]?.jsonPrimitive?.contentOrNull }.getOrNull()

private fun JsonObject.hasFragment(): Boolean = runCatching {
    (this["locations"]?.jsonObject?.get("fragments") as? kotlinx.serialization.json.JsonArray)?.isNotEmpty() == true
}.getOrDefault(false)

private fun JsonObject.progression(): Double? =
    runCatching { this["locations"]?.jsonObject?.get("progression")?.jsonPrimitive?.doubleOrNull }.getOrNull()
