package org.shelfarr.app.core

import java.io.IOException
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

enum class LibraryFilter(val query: String?) {
    ALL(null),
    EBOOK("ebook"),
    AUDIOBOOK("audiobook"),
}

enum class LibrarySort(val query: String?) {
    RECENT(null),
    TITLE("title"),
}

data class LibraryQuery(
    val filter: LibraryFilter = LibraryFilter.ALL,
    val text: String = "",
    val status: ReadingStatus? = null,
    val sort: LibrarySort = LibrarySort.RECENT,
)

private class Reply(val code: Int, val body: String) {
    val isSuccessful: Boolean get() = code in 200..299
}

class ConsumerApi(
    private val client: OkHttpClient,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {

    suspend fun startDeviceAuthorization(server: ServerAddress, clientName: String, scope: String? = null): DeviceGrant =
        post(server.api("auth/device"), ApiJson.encodeToString(DeviceRequest(clientName, scope))).parse()

    suspend fun serverFacts(server: ServerAddress): ServerFacts {
        val facts = get(server.api("server.json")).parse<ServerFacts>()
        if (facts.readerFeatures.orEmpty().contains(READER_FEATURES)) serversWithoutReaderFeatures.remove(server.identity)
        return facts
    }

    suspend fun discover(server: ServerAddress, query: String, limit: Int = 12): List<DiscoverItem> {
        val url = server.api("discover").newBuilder()
            .addQueryParameter("q", query)
            .addQueryParameter("limit", limit.toString())
            .build()
        return get(url).requireRequesting().parse<DiscoverPage>().items
    }

    suspend fun requests(server: ServerAddress, limit: Int = 30): List<RequestItem> {
        val url = server.api("requests").newBuilder().addQueryParameter("limit", limit.toString()).build()
        return get(url).requireRequesting().parse<RequestList>().items
    }

    suspend fun request(server: ServerAddress, id: String): RequestItem =
        get(server.api("requests/${encodePath(id)}")).requireRequesting().parse<RequestEnvelope>().request

    suspend fun createRequest(server: ServerAddress, request: NewRequest): RequestOutcome {
        val reply = post(server.api("requests"), ApiJson.encodeToString(request)).requireRequesting()
        val error = if (reply.isSuccessful) null else runCatching { ApiJson.decodeFromString<ErrorBody>(reply.body) }.getOrNull()
        return when {
            reply.code == 201 -> RequestOutcome.Created(reply.parse<RequestEnvelope>().request)
            reply.isSuccessful -> RequestOutcome.Existing(reply.parse<RequestEnvelope>().request)
            reply.code == 409 && error?.error == "already_in_library" -> RequestOutcome.InLibrary(error.publicationId, error.message)
            reply.code == 409 && error?.error == "already_requested" -> RequestOutcome.RequestedBySomeone(error.message)
            reply.code == 422 && error?.error == "request_rejected" -> RequestOutcome.Refused(error.message)
            else -> {
                reply.requireSuccess()
                throw ApiException.Protocol()
            }
        }
    }

    suspend fun cancelRequest(server: ServerAddress, id: String): RequestItem {
        val request = Request.Builder().url(server.api("requests/${encodePath(id)}")).delete().build()
        return execute(request).requireRequesting().parse<RequestEnvelope>().request
    }

    suspend fun exchangeDeviceCode(server: ServerAddress, deviceCode: String): TokenResponse {
        val reply = post(server.api("auth/token"), ApiJson.encodeToString(TokenRequest(deviceCode)))
        if (reply.code == 400) {
            val code = runCatching { ApiJson.decodeFromString<ErrorBody>(reply.body).error }.getOrNull()
            throw ApiException.Authorization(code ?: "invalid_request")
        }
        return reply.parse()
    }

    suspend fun me(server: ServerAddress): Me = get(server.api("me")).parse()

    suspend fun revoke(server: ServerAddress) {
        post(server.api("auth/revoke"), "{}").requireSuccess()
    }

    suspend fun library(
        server: ServerAddress,
        filter: LibraryFilter = LibraryFilter.ALL,
        query: String? = null,
        cursor: String? = null,
        limit: Int = 30,
    ): LibraryPage = library(server, LibraryQuery(filter, query.orEmpty()), cursor, limit)

    suspend fun library(server: ServerAddress, query: LibraryQuery, cursor: String? = null, limit: Int = 30): LibraryPage {
        val url = server.api("library").newBuilder().apply {
            query.filter.query?.let { addQueryParameter("type", it) }
            query.text.takeIf(String::isNotBlank)?.let { addQueryParameter("q", it) }
            query.status?.let { addQueryParameter("status", it.query) }
            query.sort.query?.let { addQueryParameter("sort", it) }
            cursor?.let { addQueryParameter("cursor", it) }
            addQueryParameter("limit", limit.toString())
        }.build()
        return library(url).parse()
    }

    suspend fun continueReading(server: ServerAddress, limit: Int = 10): List<Publication> {
        val url = server.api("continue").newBuilder().addQueryParameter("limit", limit.toString()).build()
        return library(url).parse<ContinueList>().items
    }

    suspend fun setReadingStatus(server: ServerAddress, publicationId: String, status: ReadingStatus): Publication {
        val request = Request.Builder()
            .url(server.api("library/${encodePath(publicationId)}/reading_status"))
            .put(ApiJson.encodeToString(ReadingStatusUpdate(status)).toRequestBody(JSON))
            .header(READER_FORMATS_HEADER, READER_FORMATS)
            .build()
        return execute(request).parse()
    }

    private val serversWithoutReaderFeatures = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    suspend fun publication(server: ServerAddress, id: String): Publication {
        val url = server.api("library/${encodePath(id)}")
        if (server.identity !in serversWithoutReaderFeatures) {
            val reply = execute(
                Request.Builder().url(url).get()
                    .header(READER_FORMATS_HEADER, READER_FORMATS)
                    .header(READER_FEATURES_HEADER, READER_FEATURES)
                    .build(),
            )
            if (reply.code == 501 && runCatching { ApiJson.decodeFromString<ErrorBody>(reply.body).error }.getOrNull() == "unsupported_reader_feature") {
                serversWithoutReaderFeatures.add(server.identity)
            } else {
                return reply.parse()
            }
        }
        return execute(
            Request.Builder().url(url).get()
                .header(READER_FORMATS_HEADER, READER_FORMATS)
                .build(),
        ).parse()
    }

    suspend fun readAlong(server: ServerAddress, manifestUrl: String, ebookAssetId: String, generation: String?): ReadAlongFetch {
        val url = server.resolve(manifestUrl)?.takeIf(server::contains) ?: throw ApiException.Protocol()
        return withContext(io) {
            val call = client.newCall(Request.Builder().url(url).get().header("Accept", "application/json").build())
            val response = try {
                call.await()
            } catch (error: BlockedRedirectIOException) {
                throw ApiException.RedirectBlocked(error.location)
            } catch (error: IOException) {
                throw ApiException.Offline(error)
            }
            response.use {
                when (it.code) {
                    200 -> try {
                        val bytes = it.body.byteStream().use { input -> readBounded(input, ReadAlongLimits.MAX_MANIFEST_BYTES) }
                        ReadAlongFetch.Available(ReadAlong.read(bytes.inputStream(), ebookAssetId, generation, server), bytes)
                    } catch (error: ReadAlongRefused) {
                        ReadAlongFetch.Refused(error.kind, error.message.orEmpty())
                    } catch (error: IOException) {
                        throw ApiException.Offline(error)
                    }
                    404, 409, 422 -> {
                        val error = runCatching { ApiJson.decodeFromString<ErrorBody>(it.body.string()) }.getOrNull()
                        ReadAlongFetch.Unavailable(
                            when (it.code) {
                                404 -> ReadAlongSummary.UNALIGNED
                                409 -> ReadAlongSummary.STALE
                                else -> ReadAlongSummary.INVALID
                            },
                            error?.message,
                        )
                    }
                    410 -> ReadAlongFetch.Refused(ReadAlongRefused.Kind.CHANGED, "This book changed on your server. Open it again to use the current edition.")
                    401 -> throw ApiException.Unauthorized()
                    403 -> throw ApiException.Forbidden()
                    in 500..599 -> throw ApiException.Server(it.code)
                    else -> throw ApiException.Protocol()
                }
            }
        }
    }

    suspend fun progress(server: ServerAddress, publicationId: String): Progress? =
        get(server.api("library/${encodePath(publicationId)}/progress"))
            .parse<ProgressEnvelope>()
            .progress

    suspend fun saveProgress(server: ServerAddress, publicationId: String, update: ProgressUpdate): Progress {
        val url = server.api("library/${encodePath(publicationId)}/progress")
        val request = Request.Builder()
            .url(url)
            .put(ApiJson.encodeToString(update).toRequestBody(JSON))
            .build()
        val envelope: ProgressEnvelope = execute(request).parse()
        return envelope.progress ?: throw ApiException.Protocol()
    }

    private suspend fun get(url: HttpUrl): Reply = execute(Request.Builder().url(url).get().build())

    private suspend fun library(url: HttpUrl): Reply =
        execute(Request.Builder().url(url).get().header(READER_FORMATS_HEADER, READER_FORMATS).build())

    private suspend fun post(url: HttpUrl, body: String): Reply =
        execute(Request.Builder().url(url).post(body.toRequestBody(JSON)).build())

    private suspend fun execute(request: Request): Reply = withContext(io) {
        val call = client.newCall(request.newBuilder().header("Accept", "application/json").build())
        try {
            call.await().use { Reply(it.code, it.body.string()) }
        } catch (error: BlockedRedirectIOException) {
            throw ApiException.RedirectBlocked(error.location)
        } catch (error: IOException) {
            throw ApiException.Offline(error)
        }
    }

    private inline fun <reified T> Reply.parse(): T {
        requireSuccess()
        try {
            return ApiJson.decodeFromString<T>(body)
        } catch (error: SerializationException) {
            throw ApiException.Protocol(error)
        } catch (error: IllegalArgumentException) {
            throw ApiException.Protocol(error)
        }
    }

    private fun Reply.requireRequesting(): Reply {
        if (code == 501 && runCatching { ApiJson.decodeFromString<ErrorBody>(body).error }.getOrNull() == NOT_IN_GO_RUNTIME) {
            throw ApiException.Unsupported(NOT_IN_GO_RUNTIME)
        }
        return this
    }

    private fun Reply.requireSuccess() {
        if (isSuccessful) return
        when (code) {
            401 -> throw ApiException.Unauthorized()
            403 -> {
                val scope = runCatching { ApiJson.decodeFromString<ErrorBody>(body).requiredScope }.getOrNull()
                throw ApiException.Forbidden(scope)
            }
            404 -> throw ApiException.NotFound()
            409 -> {
                val current = runCatching { ApiJson.decodeFromString<ErrorBody>(body).progress }.getOrNull()
                throw ApiException.ProgressConflict(current)
            }
            400, 422 -> {
                val error = runCatching { ApiJson.decodeFromString<ErrorBody>(body) }.getOrNull()
                throw ApiException.Rejected(error?.error, error?.message)
            }
            in 500..599 -> throw ApiException.Server(code)
            else -> throw ApiException.Protocol()
        }
    }

    private fun encodePath(id: String): String = HttpUrlPathEncoder.encode(id)

    private companion object {
        val JSON = "application/json".toMediaType()
        const val NOT_IN_GO_RUNTIME = "not_implemented_in_go_runtime"
    }
}

sealed interface ReadAlongFetch {
    data class Available(val readAlong: ReadAlong, val body: ByteArray) : ReadAlongFetch {
        override fun equals(other: Any?): Boolean = other is Available && other.readAlong === readAlong
        override fun hashCode(): Int = readAlong.hashCode()
    }

    data class Unavailable(val status: String, val message: String?) : ReadAlongFetch

    data class Refused(val kind: ReadAlongRefused.Kind, val message: String) : ReadAlongFetch
}

internal fun readBounded(input: java.io.InputStream, limit: Long): ByteArray {
    val output = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(64 * 1024)
    var total = 0L
    while (true) {
        val count = input.read(buffer)
        if (count < 0) break
        total += count
        if (total > limit) throw IOException("read-along data is too large")
        output.write(buffer, 0, count)
    }
    return output.toByteArray()
}

private object HttpUrlPathEncoder {
    private val base = HttpUrl.Builder().scheme("https").host("x").build()

    fun encode(segment: String): String =
        base.newBuilder().addPathSegment(segment).build().encodedPathSegments.last()
}

suspend fun Call.await(): Response = suspendCancellableCoroutine { continuation ->
    enqueue(ContinuationCallback(this, continuation))
    continuation.invokeOnCancellation { runCatching { cancel() } }
}

private class ContinuationCallback(
    private val call: Call,
    private val continuation: CancellableContinuation<Response>,
) : Callback {
    override fun onResponse(call: Call, response: Response) {
        continuation.resume(response) { _, value, _ -> value.close() }
    }

    override fun onFailure(call: Call, e: IOException) {
        if (!this.call.isCanceled()) continuation.resumeWithException(e)
    }
}
