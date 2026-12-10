package org.shelfarr.app.core

import java.io.IOException
import java.util.concurrent.TimeUnit
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Response

data class Credential(val server: ServerAddress, val accessToken: String) {
    override fun toString(): String = "Credential(server=$server)"
}

fun interface CredentialSource {
    fun current(): Credential?
}

fun interface RefusalResolver {
    fun resolve(rejected: Credential, canceled: () -> Boolean): RefusalResolution
}

class HandoverPendingIOException : IOException("The sign-in's new token is being confirmed")

class BlockedRedirectIOException(val location: String) : IOException("Redirect left the configured server")

class ScopedAuthInterceptor(
    private val credentials: CredentialSource,
    private val onRejected: (Credential) -> Unit = {},
    private val refusals: RefusalResolver? = null,
) : Interceptor {

    override fun intercept(chain: Interceptor.Chain): Response {
        var request = chain.request()
        var hops = 0
        var replay: Credential? = null
        while (true) {
            val credential = replay ?: credentials.current()
            val builder = request.newBuilder().removeHeader(AUTHORIZATION)
            val attached = credential?.takeIf { it.server.contains(request.url) }
            if (attached != null) builder.header(AUTHORIZATION, "Bearer ${attached.accessToken}")
            val response = chain.proceed(builder.build())

            if (response.code == 401 && attached != null) {
                when (val resolution = refusals?.takeIf { replay == null }?.resolve(attached) { chain.call().isCanceled() }) {
                    is RefusalResolution.Replay -> if (resolution.credential.accessToken != attached.accessToken &&
                        resolution.credential.server.contains(request.url)
                    ) {
                        response.close()
                        replay = resolution.credential
                        continue
                    }
                    RefusalResolution.Unconfirmed -> {
                        response.close()
                        throw HandoverPendingIOException()
                    }
                    RefusalResolution.Ended, null -> Unit
                }
                onRejected(attached)
            }

            if (!response.isRedirect) return response
            val location = response.header("Location") ?: return response
            val target = request.url.resolve(location)
            response.close()

            val scope = credential?.server
            val allowed = target != null && scope != null && scope.contains(target) && scope.contains(request.url)
            if (!allowed) throw BlockedRedirectIOException(target?.toString() ?: location)
            if (++hops > MAX_REDIRECTS) throw IOException("Too many redirects")

            val keepsMethod = response.code == 307 || response.code == 308 || request.method == "GET" || request.method == "HEAD"
            request = request.newBuilder()
                .url(target)
                .apply { if (!keepsMethod) method("GET", null) }
                .build()
        }
    }

    private companion object {
        const val AUTHORIZATION = "Authorization"
        const val MAX_REDIRECTS = 5
    }
}

fun buildHttpClient(
    credentials: CredentialSource,
    refusals: RefusalResolver? = null,
    onRejected: (Credential) -> Unit = {},
): OkHttpClient = OkHttpClient.Builder()
    .connectTimeout(15, TimeUnit.SECONDS)
    .readTimeout(30, TimeUnit.SECONDS)
    .followRedirects(false)
    .followSslRedirects(false)
    .addInterceptor(ScopedAuthInterceptor(credentials, onRejected, refusals))
    .build()
