package org.shelfarr.app.core

import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString

data class Session(
    val server: ServerAddress,
    val user: Me,
    val accessToken: String,
    val grantedScopes: List<String>? = null,
) {
    val accountKey: String = accountKey(server, user.id)

    val scopes: List<String> get() = user.scopes ?: grantedScopes ?: RequestScopes.BASE

    val canRequest: Boolean get() = RequestScopes.allows(scopes)

    fun hasSameAccountAndToken(other: Session?): Boolean =
        other != null && accountKey == other.accountKey && accessToken == other.accessToken

    override fun toString(): String = "Session(server=$server, user=${user.id})"
}

fun accountKey(server: ServerAddress, userId: String): String {
    val digest = MessageDigest.getInstance("SHA-256").digest("${server.identity}\n$userId".toByteArray())
    return digest.take(16).joinToString("") { "%02x".format(it) }
}

sealed interface SessionState {
    data object SignedOut : SessionState

    data class Expired(val server: ServerAddress, val userName: String?) : SessionState

    data class SignedIn(val session: Session) : SessionState
}

@Serializable
private data class StoredSession(
    val server: String,
    val accessToken: String,
    val user: Me,
    val scopes: List<String>? = null,
)

@Serializable
private data class StoredAuthorization(
    val server: String,
    val grant: DeviceGrant,
    val expiresAtEpochMs: Long,
)

@Serializable
private data class StoredUpgrade(
    val accountKey: String,
    val grant: DeviceGrant,
    val expiresAtEpochMs: Long,
    val issued: IssuedReplacement? = null,
)

@Serializable
data class IssuedReplacement(
    val accessToken: String,
    val scopes: List<String>,
    val replaces: String,
) {
    override fun toString(): String = "IssuedReplacement(scopes=$scopes)"
}

data class PendingUpgrade(
    val accountKey: String,
    val grant: DeviceGrant,
    val expiresAtEpochMs: Long,
    val issued: IssuedReplacement? = null,
)

data class PendingAuthorization(val server: ServerAddress, val grant: DeviceGrant, val expiresAtEpochMs: Long)

sealed interface HandoverOutcome {
    data class Adopted(val session: Session) : HandoverOutcome

    data class OtherAccount(val credential: Credential) : HandoverOutcome

    data object Refused : HandoverOutcome

    data object Unconfirmed : HandoverOutcome

    data object Ended : HandoverOutcome
}

sealed interface RefusalResolution {
    data class Replay(val credential: Credential) : RefusalResolution

    data object Ended : RefusalResolution

    data object Unconfirmed : RefusalResolution
}

fun interface CandidateCheck {
    suspend fun me(credential: Credential): Me
}

class SessionManager(
    private val store: SecureStore,
    private val checks: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) : CredentialSource {
    private class Attempt {
        val done = CompletableDeferred<HandoverOutcome>()
        private val latch = CountDownLatch(1)

        fun finish(outcome: HandoverOutcome) {
            if (done.complete(outcome)) latch.countDown()
        }

        @OptIn(ExperimentalCoroutinesApi::class)
        fun await(canceled: () -> Boolean): HandoverOutcome {
            while (!latch.await(POLL_MS, TimeUnit.MILLISECONDS)) {
                if (canceled()) return HandoverOutcome.Unconfirmed
            }
            return done.getCompleted()
        }
    }

    private class Handover(
        val accountKey: String,
        val server: ServerAddress,
        val replaces: String,
        val candidate: String,
        val scopes: List<String>,
        val check: CandidateCheck?,
    ) {
        var refused = false
        var attempt: Attempt? = null
        var job: Job? = null
    }

    private class Effects {
        val finished = mutableListOf<Pair<Attempt, HandoverOutcome>>()
        val cancelled = mutableListOf<Job>()
        var start: Triple<Handover, Attempt, CandidateCheck>? = null

        fun perform(manager: SessionManager) {
            cancelled.forEach { it.cancel() }
            finished.forEach { (attempt, outcome) -> attempt.finish(outcome) }
            start?.let { (handover, attempt, check) -> manager.startCheck(handover, attempt, check) }
        }
    }

    private val state = MutableStateFlow(load())

    val session: StateFlow<SessionState> = state.asStateFlow()

    val signedIn: Session? get() = (state.value as? SessionState.SignedIn)?.session

    @Volatile
    private var provisional: Credential? = null

    private var lineage: MutableSet<String> = lineageOf(state.value)

    private var handover: Handover? = restoredHandover(state.value)

    @Volatile
    private var candidateCheck: CandidateCheck? = null

    override fun current(): Credential? =
        provisional ?: signedIn?.let { Credential(it.server, it.accessToken) }

    fun useProvisional(credential: Credential?) {
        provisional = credential
    }

    fun useCandidateCheck(check: CandidateCheck) {
        candidateCheck = check
    }

    @Synchronized
    fun continuing(earlier: Session): Session? = continuingLocked(earlier)

    private fun continuingLocked(earlier: Session): Session? {
        val live = signedIn ?: return null
        return live.takeIf { it.accountKey == earlier.accountKey && fingerprint(earlier.accessToken) in lineage }
    }

    private fun load(): SessionState {
        val json = store.read(SESSION) ?: return SessionState.SignedOut
        val stored = decode<StoredSession>(json)
        val server = stored?.let { ServerAddress.restore(it.server) }
        if (stored == null || server == null) {
            store.delete(SESSION)
            return SessionState.SignedOut
        }
        if (stored.accessToken.isEmpty()) return SessionState.Expired(server, stored.user.displayName)
        return SessionState.SignedIn(Session(server, stored.user, stored.accessToken, stored.scopes))
    }

    private fun restoredHandover(loaded: SessionState): Handover? {
        val stored = storedUpgrade() ?: return null
        val issued = stored.issued ?: return null
        val live = (loaded as? SessionState.SignedIn)?.session
        if (live == null || stored.accountKey != live.accountKey || issued.replaces != fingerprint(live.accessToken) ||
            issued.accessToken == live.accessToken
        ) {
            store.delete(UPGRADE)
            return null
        }
        return Handover(live.accountKey, live.server, live.accessToken, issued.accessToken, issued.scopes, null)
    }

    fun signIn(session: Session) = transition {
        persist(session)
        store.delete(AUTHORIZATION)
        if (storedUpgrade()?.issued != null) store.delete(UPGRADE)
        apply(SessionState.SignedIn(session), continuing = false)
    }

    private fun persist(session: Session) {
        store.write(SESSION, ApiJson.encodeToString(StoredSession(session.server.display, session.accessToken, session.user, session.grantedScopes)))
    }

    fun replaceToken(expected: Session, upgraded: Session): Boolean = transition {
        val current = signedIn ?: return@transition false
        if (!current.hasSameAccountAndToken(expected) || upgraded.accountKey != current.accountKey) return@transition false
        persist(upgraded)
        store.delete(UPGRADE)
        apply(SessionState.SignedIn(upgraded), continuing = true)
        true
    }

    fun beginHandover(
        expected: Session,
        pending: PendingUpgrade,
        accessToken: String,
        grantedScopes: List<String>,
        check: CandidateCheck,
    ): Boolean = transition {
        val live = signedIn
        if (live == null || !live.hasSameAccountAndToken(expected) || pending.accountKey != live.accountKey ||
            accessToken == live.accessToken || handover != null
        ) return@transition false
        val issued = IssuedReplacement(accessToken, grantedScopes, fingerprint(live.accessToken))
        store.write(UPGRADE, ApiJson.encodeToString(StoredUpgrade(pending.accountKey, pending.grant, pending.expiresAtEpochMs, issued)))
        handover = Handover(live.accountKey, live.server, live.accessToken, accessToken, grantedScopes, check)
        true
    }

    @Synchronized
    fun hasPendingHandover(session: Session): Boolean {
        val pending = handover ?: return false
        val live = continuingLocked(session) ?: return false
        return pending.accountKey == live.accountKey && pending.replaces == live.accessToken
    }

    suspend fun confirmHandover(refused: Boolean = false): HandoverOutcome {
        val attempt = join(refused) ?: return HandoverOutcome.Ended
        return attempt.done.await()
    }

    suspend fun resolveRefusal(rejected: Credential, earlier: Session? = null): RefusalResolution {
        settledRefusal(rejected, earlier)?.let { return it }
        val outcome = confirmHandover(refused = true)
        return settledRefusal(rejected, earlier) ?: unsettled(outcome)
    }

    fun resolveRefusalBlocking(rejected: Credential, earlier: Session? = null, canceled: () -> Boolean): RefusalResolution {
        settledRefusal(rejected, earlier)?.let { return it }
        val outcome = join(refused = true)?.await(canceled) ?: HandoverOutcome.Ended
        if (canceled()) return RefusalResolution.Unconfirmed
        return settledRefusal(rejected, earlier) ?: unsettled(outcome)
    }

    private fun unsettled(outcome: HandoverOutcome): RefusalResolution =
        if (outcome == HandoverOutcome.Unconfirmed) RefusalResolution.Unconfirmed else RefusalResolution.Ended

    @Synchronized
    private fun settledRefusal(rejected: Credential, earlier: Session?): RefusalResolution? {
        val live = (if (earlier != null) continuingLocked(earlier) else signedIn?.takeIf { fingerprint(rejected.accessToken) in lineage })
            ?: return RefusalResolution.Ended
        if (live.server != rejected.server) return RefusalResolution.Ended
        if (live.accessToken != rejected.accessToken) return RefusalResolution.Replay(Credential(live.server, live.accessToken))
        val pending = handover
        if (pending == null || pending.accountKey != live.accountKey || pending.replaces != live.accessToken) return RefusalResolution.Ended
        return null
    }

    private fun join(refused: Boolean): Attempt? {
        var joined: Attempt? = null
        transition {
            val pending = handover ?: return@transition
            if (refused) pending.refused = true
            pending.attempt?.let {
                joined = it
                return@transition
            }
            val check = pending.check ?: candidateCheck
            val attempt = Attempt()
            joined = attempt
            if (check == null) {
                pending.attempt = attempt
                abandon(HandoverOutcome.Unconfirmed)
                return@transition
            }
            pending.attempt = attempt
            start = Triple(pending, attempt, check)
        }
        return joined
    }

    private fun startCheck(pending: Handover, attempt: Attempt, check: CandidateCheck) {
        val candidate = Credential(pending.server, pending.candidate)
        val job = checks.launch {
            val result = try {
                Result.success(check.me(candidate))
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                Result.failure(error)
            }
            settle(pending, attempt, result)
        }
        job.invokeOnCompletion { cause -> if (cause != null) settleCancelled(pending, attempt) }
        synchronized(this) { if (pending.attempt === attempt) pending.job = job }
    }

    private fun settleCancelled(pending: Handover, attempt: Attempt) = transition {
        if (handover === pending && pending.attempt === attempt) {
            pending.attempt = null
            pending.job = null
        }
        finished += attempt to (if (handover === pending) HandoverOutcome.Unconfirmed else HandoverOutcome.Ended)
    }

    private fun settle(settling: Handover, attempt: Attempt, result: Result<Me>) = transition {
        val live = signedIn
        if (handover !== settling || live == null || live.accountKey != settling.accountKey || live.accessToken != settling.replaces) {
            finished += attempt to HandoverOutcome.Ended
            return@transition
        }
        val me = result.getOrNull()
        when {
            me != null && me.id == live.user.id -> {
                val upgraded = live.copy(user = me, accessToken = settling.candidate, grantedScopes = settling.scopes)
                persist(upgraded)
                store.delete(UPGRADE)
                handover = null
                finished += attempt to HandoverOutcome.Adopted(upgraded)
                apply(SessionState.SignedIn(upgraded), continuing = true)
            }
            me != null -> abandon(HandoverOutcome.OtherAccount(Credential(settling.server, settling.candidate)))
            result.exceptionOrNull() is ApiException.Unauthorized -> abandon(HandoverOutcome.Refused)
            else -> {
                settling.attempt = null
                settling.job = null
                finished += attempt to HandoverOutcome.Unconfirmed
            }
        }
    }

    private fun Effects.abandon(outcome: HandoverOutcome) {
        val dropped = handover ?: return
        if (outcome == HandoverOutcome.Unconfirmed && !dropped.refused) {
            dropped.attempt?.let { finished += it to HandoverOutcome.Unconfirmed }
            dropped.attempt = null
            return
        }
        store.delete(UPGRADE)
        dropped.attempt?.let { finished += it to (if (outcome == HandoverOutcome.Unconfirmed) HandoverOutcome.Ended else outcome) }
        dropped.job?.let { cancelled += it }
        handover = null
        val live = signedIn
        if (dropped.refused && live != null && live.accessToken == dropped.replaces) expire(live)
    }

    fun savePendingUpgrade(pending: PendingUpgrade) = transition {
        if (handover != null || storedUpgrade()?.issued != null) return@transition
        store.write(UPGRADE, ApiJson.encodeToString(StoredUpgrade(pending.accountKey, pending.grant, pending.expiresAtEpochMs)))
    }

    @Synchronized
    fun pendingUpgrade(accountKey: String, nowEpochMs: Long): PendingUpgrade? {
        val stored = storedUpgrade() ?: return null
        if (stored.accountKey != accountKey || (stored.issued == null && stored.expiresAtEpochMs <= nowEpochMs)) {
            store.delete(UPGRADE)
            return null
        }
        return PendingUpgrade(stored.accountKey, stored.grant, stored.expiresAtEpochMs, stored.issued)
    }

    @Synchronized
    fun clearPendingUpgrade() {
        if (handover != null || storedUpgrade()?.issued != null) return
        store.delete(UPGRADE)
    }

    private fun storedUpgrade(): StoredUpgrade? = store.read(UPGRADE)?.let { decode<StoredUpgrade>(it) }

    fun markExpired(rejected: Credential) = transition {
        val current = signedIn ?: return@transition
        if (current.server != rejected.server || current.accessToken != rejected.accessToken) return@transition
        val pending = handover
        if (pending != null && pending.accountKey == current.accountKey && pending.replaces == current.accessToken) {
            pending.refused = true
            if (pending.attempt != null) return@transition
            val check = pending.check ?: candidateCheck
            if (check != null) {
                val attempt = Attempt()
                pending.attempt = attempt
                start = Triple(pending, attempt, check)
                return@transition
            }
            abandon(HandoverOutcome.Refused)
            if (signedIn != null) expire(current)
            return@transition
        }
        if (pending != null) abandon(HandoverOutcome.Refused)
        if (signedIn?.accessToken == current.accessToken) expire(current)
    }

    private fun Effects.expire(current: Session) {
        store.write(SESSION, ApiJson.encodeToString(StoredSession(current.server.display, "", current.user, current.grantedScopes)))
        store.delete(UPGRADE)
        apply(SessionState.Expired(current.server, current.user.displayName), continuing = false)
    }

    fun refreshUser(user: Me, expectedSession: Session) = transition {
        val current = signedIn ?: return@transition
        if (!current.hasSameAccountAndToken(expectedSession) || current.user.id != user.id || current.user == user) return@transition
        val refreshed = current.copy(user = user)
        persist(refreshed)
        apply(SessionState.SignedIn(refreshed), continuing = true)
    }

    fun clear() = transition {
        store.delete(SESSION)
        store.delete(AUTHORIZATION)
        store.delete(UPGRADE)
        apply(SessionState.SignedOut, continuing = false)
    }

    private inline fun <T> transition(block: Effects.() -> T): T {
        val effects = Effects()
        val result = synchronized(this) { effects.block() }
        effects.perform(this)
        return result
    }

    private fun Effects.apply(next: SessionState, continuing: Boolean) {
        val nextSession = (next as? SessionState.SignedIn)?.session
        if (continuing && nextSession != null) lineage.add(fingerprint(nextSession.accessToken)) else lineage = lineageOf(next)
        provisional = null
        val pending = handover
        if (pending != null && !(continuing && nextSession != null && nextSession.accountKey == pending.accountKey && nextSession.accessToken == pending.replaces)) {
            pending.attempt?.let { finished += it to HandoverOutcome.Ended }
            pending.job?.let { cancelled += it }
            handover = null
        }
        state.value = next
    }

    fun savePendingAuthorization(pending: PendingAuthorization) {
        val stored = StoredAuthorization(pending.server.display, pending.grant, pending.expiresAtEpochMs)
        store.write(AUTHORIZATION, ApiJson.encodeToString(stored))
    }

    fun pendingAuthorization(nowEpochMs: Long): PendingAuthorization? {
        val stored = store.read(AUTHORIZATION)?.let { decode<StoredAuthorization>(it) } ?: return null
        val server = ServerAddress.restore(stored.server)
        if (server == null || stored.expiresAtEpochMs <= nowEpochMs) {
            store.delete(AUTHORIZATION)
            return null
        }
        return PendingAuthorization(server, stored.grant, stored.expiresAtEpochMs)
    }

    fun clearPendingAuthorization() = store.delete(AUTHORIZATION)

    private inline fun <reified T> decode(json: String): T? = try {
        ApiJson.decodeFromString<T>(json)
    } catch (_: SerializationException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    private companion object {
        const val SESSION = "session"
        const val AUTHORIZATION = "pending_authorization"
        const val UPGRADE = "pending_upgrade"
        const val POLL_MS = 50L

        fun fingerprint(token: String): String {
            val digest = MessageDigest.getInstance("SHA-256").digest("shelfarr-sign-in\n$token".toByteArray())
            return digest.joinToString("") { "%02x".format(it) }
        }

        fun lineageOf(state: SessionState): MutableSet<String> =
            (state as? SessionState.SignedIn)?.let { mutableSetOf(fingerprint(it.session.accessToken)) } ?: mutableSetOf()
    }
}
