package org.shelfarr.app.update

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.shelfarr.app.core.ServerAddress

class UpdateSource private constructor(
    val feed: HttpUrl,
    val kind: Kind,
    val server: String?,
) {
    enum class Kind { BUILT_IN, SERVER }

    val directory: String = feed.encodedPath.substringBeforeLast('/') + "/"

    fun allowsFeed(raw: String, url: HttpUrl): Boolean = allows(raw, url) && url.encodedPath.endsWith(".json")

    fun allowsArtifact(raw: String, url: HttpUrl): Boolean = allows(raw, url) && url.encodedPath.endsWith(".apk")

    private fun allows(raw: String, url: HttpUrl): Boolean {
        if (!isClean(raw)) return false
        return url.isHttps &&
            url.host == feed.host &&
            url.port == feed.port &&
            url.username.isEmpty() &&
            url.password.isEmpty() &&
            url.query == null &&
            url.fragment == null &&
            url.encodedPath.startsWith(directory) &&
            url.encodedPath.length > directory.length &&
            url.pathSegments.none { it.isEmpty() || it == "." || it == ".." }
    }

    override fun equals(other: Any?): Boolean =
        other is UpdateSource && other.feed == feed && other.kind == kind && other.server == server

    override fun hashCode(): Int = (feed.hashCode() * 31 + kind.hashCode()) * 31 + server.hashCode()

    override fun toString(): String = "UpdateSource($kind, $feed)"

    companion object {
        private const val MAX_URL_LENGTH = 2_048

        fun parse(value: String?): UpdateSource? {
            val url = feedUrl(value) ?: return null
            return UpdateSource(url, Kind.BUILT_IN, null)
        }

        fun forServer(server: ServerAddress, reference: String): UpdateSource? {
            if (server.isCleartext) return null
            val value = reference.trim()
            if (!isClean(value)) return null
            val url = server.resolve(value) ?: return null
            val resolved = feedUrl(url.toString()) ?: return null
            if (!server.contains(resolved)) return null
            return UpdateSource(resolved, Kind.SERVER, server.identity)
        }

        internal fun restore(kind: Kind, feed: String, server: ServerAddress?): UpdateSource? = when (kind) {
            Kind.BUILT_IN -> parse(feed)
            Kind.SERVER -> server?.let { forServer(it, feed) }
        }

        private fun feedUrl(value: String?): HttpUrl? {
            val raw = value?.trim().orEmpty()
            if (raw.isEmpty() || !isClean(raw)) return null
            val url = raw.toHttpUrlOrNull() ?: return null
            if (!url.isHttps || url.username.isNotEmpty() || url.password.isNotEmpty()) return null
            if (url.query != null || url.fragment != null) return null
            if (!url.encodedPath.endsWith(".json") || url.pathSize < 2) return null
            if (url.pathSegments.any { it.isEmpty() }) return null
            return url
        }

        internal fun isClean(raw: String): Boolean {
            if (raw.isEmpty() || raw.length > MAX_URL_LENGTH) return false
            if (raw.any { it.code <= 0x20 || it.code >= 0x7f }) return false
            if (raw.any { it in "\\@#?" }) return false
            val lower = raw.lowercase()
            if (listOf("%2e", "%2f", "%5c", "%00", "%40", "%23", "%3f").any(lower::contains)) return false
            return lower.substringAfter("://").split('/').none { it == "." || it == ".." }
        }
    }
}
