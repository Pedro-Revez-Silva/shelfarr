package org.shelfarr.app.core

sealed class ApiException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class Offline(cause: Throwable? = null) : ApiException("Server could not be reached", cause) {
        val certificate: Boolean
            get() = generateSequence(cause) { it.cause }.any { it is javax.net.ssl.SSLException }
    }

    class Unauthorized : ApiException("Sign-in is no longer valid")

    class Forbidden(val requiredScope: String? = null) : ApiException("This account cannot do that")

    class NotFound : ApiException("Not found")

    class ProgressConflict(val current: Progress?) : ApiException("Progress changed on another device")

    class Rejected(val code: String?, val detail: String? = null) : ApiException("The server rejected this request")

    class Server(val status: Int) : ApiException("Server error $status")

    class Protocol(cause: Throwable? = null) : ApiException("Unexpected server response", cause)

    class RedirectBlocked(val location: String) : ApiException("Server redirected elsewhere")

    class Authorization(val code: String) : ApiException("Authorization: $code")

    class Unsupported(val code: String?) : ApiException("The server doesn't offer this")

    val isRetryable: Boolean get() = this is Offline || this is Server

    val isPlainOffline: Boolean get() = this is Offline && !certificate
}
