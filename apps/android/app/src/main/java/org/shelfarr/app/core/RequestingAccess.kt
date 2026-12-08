package org.shelfarr.app.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

sealed interface RequestAccess {
    data object Checking : RequestAccess

    data object Allowed : RequestAccess

    data object ServerTooOld : RequestAccess

    data class NotAllowed(val notice: String? = null) : RequestAccess

    data class Approving(
        val userCode: String,
        val verificationUri: String,
        val browserUri: String,
        val secondsLeft: Long,
    ) : RequestAccess
}

interface RequestingBackend {
    val sessions: SessionManager
    val api: ConsumerApi
    val authorizer: DeviceAuthorizer

    fun apiFor(credential: Credential): ConsumerApi
}

class RequestingAccess(
    private val backend: RequestingBackend,
    private val scope: CoroutineScope,
    private val clientName: String,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val mutableState = MutableStateFlow<RequestAccess>(RequestAccess.Checking)
    val state: StateFlow<RequestAccess> = mutableState.asStateFlow()

    private var polling: Job? = null
    private var starting = false
    private val facts = mutableMapOf<String, Boolean>()
    @Volatile private var epoch = 0

    suspend fun refresh(session: Session) {
        if (mutableState.value is RequestAccess.Approving) return
        val started = epoch
        val offered = offersRequesting(session.server)
        if (epoch != started || !isCurrent(session)) return
        if (mutableState.value is RequestAccess.Approving) return
        if (session.canRequest) {
            mutableState.value = if (offered == false) RequestAccess.ServerTooOld else RequestAccess.Allowed
            return
        }
        val current = mutableState.value
        mutableState.value = when {
            offered == false -> RequestAccess.ServerTooOld
            current is RequestAccess.NotAllowed -> current
            else -> RequestAccess.NotAllowed()
        }
    }

    fun serverLacksRequesting(session: Session) {
        if (!isCurrent(session)) return
        facts[session.server.identity] = false
        if (mutableState.value !is RequestAccess.Approving) mutableState.value = RequestAccess.ServerTooOld
    }

    private fun isCurrent(session: Session) = backend.sessions.signedIn?.accountKey == session.accountKey

    private suspend fun offersRequesting(server: ServerAddress): Boolean? {
        if (facts[server.identity] == true) return true
        val offered = try {
            backend.api.serverFacts(server).offersRequesting
        } catch (_: ApiException.NotFound) {
            false
        } catch (_: ApiException) {
            return facts[server.identity]
        }
        facts[server.identity] = offered
        return offered
    }

    fun resume(session: Session) {
        if (backend.sessions.hasPendingHandover(session)) return confirm(session)
        val pending = backend.sessions.pendingUpgrade(session.accountKey, now()) ?: return
        poll(session, pending)
    }

    suspend fun start(session: Session): String? {
        val current = mutableState.value
        if (current is RequestAccess.Approving) return current.browserUri
        if (starting) return null
        if (backend.sessions.hasPendingHandover(session)) {
            if (polling?.isActive != true) confirm(session)
            return null
        }
        starting = true
        try {
            val grant = backend.api.startDeviceAuthorization(session.server, clientName, RequestScopes.ALL)
            val browser = session.server.resolve(grant.verificationUriComplete)
            val verification = session.server.resolve(grant.verificationUri)
            if (browser == null || verification == null ||
                browser.username.isNotEmpty() || browser.password.isNotEmpty() ||
                verification.username.isNotEmpty() || verification.password.isNotEmpty() ||
                !session.server.contains(browser) || !session.server.contains(verification)
            ) {
                mutableState.value = RequestAccess.NotAllowed("${session.server.host} asked to approve this somewhere else, so nothing was opened.")
                return null
            }
            val pending = PendingUpgrade(session.accountKey, grant, now() + grant.expiresIn * 1_000)
            backend.sessions.savePendingUpgrade(pending)
            poll(session, pending)
            return browser.toString()
        } catch (error: ApiException) {
            mutableState.value = when {
                error is ApiException.NotFound -> RequestAccess.ServerTooOld
                error.isPlainOffline -> RequestAccess.NotAllowed("You're offline. Allowing requesting needs a connection to ${session.server.host}.")
                error is ApiException.Unauthorized -> RequestAccess.NotAllowed("Your sign-in has ended. Sign in again, then allow requesting.")
                else -> RequestAccess.NotAllowed("${session.server.host} couldn't start the approval. Try again in a moment.")
            }
            return null
        } finally {
            starting = false
        }
    }

    fun detach() {
        polling?.cancel()
        polling = null
        facts.clear()
        epoch += 1
        mutableState.value = RequestAccess.Checking
    }

    fun cancel() {
        polling?.cancel()
        polling = null
        backend.sessions.clearPendingUpgrade()
        mutableState.value = RequestAccess.NotAllowed()
    }

    private fun poll(session: Session, pending: PendingUpgrade) {
        polling?.cancel()
        fun approving() = RequestAccess.Approving(
            userCode = pending.grant.userCode,
            verificationUri = session.server.resolve(pending.grant.verificationUri)?.toString() ?: pending.grant.verificationUri,
            browserUri = session.server.resolve(pending.grant.verificationUriComplete)?.toString() ?: pending.grant.verificationUriComplete,
            secondsLeft = ((pending.expiresAtEpochMs - now()) / 1_000).coerceAtLeast(0),
        )
        mutableState.value = approving()
        polling = scope.launch {
            val countdown = launch {
                while (isActive) {
                    delay(1_000)
                    val shown = mutableState.value
                    if (shown is RequestAccess.Approving) mutableState.compareAndSet(shown, approving())
                }
            }
            val ended = try {
                when (val outcome = backend.authorizer.await(PendingAuthorization(session.server, pending.grant, pending.expiresAtEpochMs))) {
                    is AuthorizationOutcome.Approved -> adopt(session, pending, outcome.token)
                    AuthorizationOutcome.Denied -> RequestAccess.NotAllowed("Requesting wasn't allowed. The app still reads and plays everything as before.")
                    AuthorizationOutcome.Expired -> RequestAccess.NotAllowed("The approval code expired. Try again when you're ready.")
                }
            } catch (error: ApiException) {
                RequestAccess.NotAllowed(
                    if (error.isPlainOffline) "The connection dropped before approval finished. Try again." else "Approval couldn't finish. Try again.",
                )
            } finally {
                countdown.cancel()
            }
            backend.sessions.clearPendingUpgrade()
            mutableState.value = ended
        }
    }

    private fun confirm(session: Session) {
        polling?.cancel()
        mutableState.value = RequestAccess.Checking
        polling = scope.launch {
            val ended = settleHandover(session)
            backend.sessions.clearPendingUpgrade()
            mutableState.value = ended
        }
    }

    private suspend fun adopt(session: Session, pending: PendingUpgrade, token: TokenResponse): RequestAccess {
        val granted = token.scope.split(' ').filter(String::isNotBlank)
        val server = session.server
        val began = backend.sessions.beginHandover(session, pending, token.accessToken, granted) { candidate ->
            backend.apiFor(candidate).me(server)
        }
        if (!began) {
            quietly { backend.apiFor(Credential(server, token.accessToken)).revoke(server) }
            return RequestAccess.NotAllowed()
        }
        return settleHandover(session)
    }

    private suspend fun settleHandover(session: Session): RequestAccess =
        when (val outcome = backend.sessions.confirmHandover()) {
            is HandoverOutcome.Adopted -> {
                quietly { backend.apiFor(Credential(session.server, session.accessToken)).revoke(session.server) }
                if (outcome.session.canRequest) {
                    facts.remove(session.server.identity)
                    RequestAccess.Allowed
                } else {
                    facts[session.server.identity] = false
                    RequestAccess.ServerTooOld
                }
            }
            is HandoverOutcome.OtherAccount -> {
                quietly { backend.apiFor(outcome.credential).revoke(session.server) }
                RequestAccess.NotAllowed("That approval was for a different account, so nothing changed.")
            }
            HandoverOutcome.Refused, HandoverOutcome.Unconfirmed ->
                RequestAccess.NotAllowed("Approval finished, but ${session.server.host} couldn't confirm it. Try again.")
            HandoverOutcome.Ended -> RequestAccess.NotAllowed()
        }
}

private suspend fun quietly(block: suspend () -> Unit) {
    try {
        block()
    } catch (_: ApiException) {
    }
}
