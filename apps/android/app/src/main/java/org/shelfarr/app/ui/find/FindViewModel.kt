package org.shelfarr.app.ui.find

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import java.time.Instant
import java.time.OffsetDateTime
import java.time.format.DateTimeParseException
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.shelfarr.app.AppContainer
import org.shelfarr.app.core.ApiException
import org.shelfarr.app.core.BookType
import org.shelfarr.app.core.DiscoverItem
import org.shelfarr.app.core.FormatOption
import org.shelfarr.app.core.FormatState
import org.shelfarr.app.core.NewRequest
import org.shelfarr.app.core.Publication
import org.shelfarr.app.core.RequestAccess
import org.shelfarr.app.core.RequestItem
import org.shelfarr.app.core.RequestOutcome
import org.shelfarr.app.core.Session

interface FindBackend {
    val access: StateFlow<RequestAccess>
    fun signedIn(): Session?
    fun continuing(earlier: Session): Session?
    suspend fun refreshAccess()
    suspend fun allowRequesting(): String?
    fun cancelApproval()
    fun serverLacksRequesting(session: Session)
    suspend fun refreshScopes()
    suspend fun discover(query: String): List<DiscoverItem>
    suspend fun requests(): List<RequestItem>
    suspend fun request(id: String): RequestItem
    fun requestSender(): suspend (NewRequest) -> RequestOutcome
    suspend fun cancel(id: String): RequestItem
    suspend fun publication(id: String): Publication
}

class ContainerFindBackend(private val container: AppContainer) : FindBackend {
    private fun account() = container.currentAccount() ?: throw ApiException.Unauthorized()

    override val access: StateFlow<RequestAccess> get() = container.requesting.state

    override fun signedIn(): Session? = container.sessions.signedIn

    override fun continuing(earlier: Session): Session? = container.sessions.continuing(earlier)

    override suspend fun refreshAccess() {
        container.sessions.signedIn?.let { container.requesting.refresh(it) }
    }

    override suspend fun allowRequesting(): String? = container.sessions.signedIn?.let { container.requesting.start(it) }

    override fun cancelApproval() = container.requesting.cancel()

    override fun serverLacksRequesting(session: Session) = container.requesting.serverLacksRequesting(session)

    override suspend fun refreshScopes() {
        val account = account()
        container.sessions.refreshUser(account.api.me(account.session.server), account.session)
        refreshAccess()
    }

    override suspend fun discover(query: String) = account().let { it.api.discover(it.session.server, query) }
    override suspend fun requests() = account().let { it.api.requests(it.session.server) }
    override suspend fun request(id: String) = account().let { it.api.request(it.session.server, id) }
    override fun requestSender(): suspend (NewRequest) -> RequestOutcome {
        val account = account()
        return { request -> account.api.createRequest(account.session.server, request) }
    }
    override suspend fun cancel(id: String) = account().let { it.api.cancelRequest(it.session.server, id) }
    override suspend fun publication(id: String) = account().publication(id)
}

data class FindState(
    val accountKey: String? = null,
    val query: String = "",
    val searchedFor: String? = null,
    val searching: Boolean = false,
    val results: List<DiscoverItem> = emptyList(),
    val searchError: Throwable? = null,
    val requests: List<RequestItem> = emptyList(),
    val requestsLoaded: Boolean = false,
    val requestsRefreshing: Boolean = false,
    val requestsError: Throwable? = null,
)

data class TitleState(
    val item: DiscoverItem? = null,
    val formats: List<BookType> = emptyList(),
    val submitting: Boolean = false,
    val message: String? = null,
)

data class TrackState(
    val request: RequestItem? = null,
    val loading: Boolean = false,
    val error: Throwable? = null,
    val cancelling: Boolean = false,
    val cancelMessage: String? = null,
    val opening: Boolean = false,
)

class FindViewModel(
    private val backend: FindBackend,
    private val pollIntervalMs: Long = 5_000,
) : ViewModel() {
    constructor(container: AppContainer) : this(ContainerFindBackend(container))

    val access: StateFlow<RequestAccess> get() = backend.access

    private val findState = MutableStateFlow(FindState())
    val find: StateFlow<FindState> = findState.asStateFlow()

    private val titleState = MutableStateFlow(TitleState())
    val title: StateFlow<TitleState> = titleState.asStateFlow()

    private val trackState = MutableStateFlow(TrackState())
    val track: StateFlow<TrackState> = trackState.asStateFlow()

    private val browser = Channel<String>(Channel.CONFLATED)
    val openBrowser: Flow<String> = browser.receiveAsFlow()

    private val navigation = Channel<FindDestination>(Channel.BUFFERED)
    val destinations: Flow<FindDestination> = navigation.receiveAsFlow()

    private var searchJob: Job? = null
    private var trackJob: Job? = null
    private var listJob: Job? = null
    private var refreshJob: Job? = null
    private var titleVersion = 0
    private var accountVersion = 0
    private var listVersion = 0
    private var stateVersion = 0
    private var trackingRun = 0
    private var trackingId: String? = null
    private var signIn: Session? = null

    init {
        viewModelScope.launch {
            var previous: RequestAccess? = null
            backend.access.collect { current ->
                if (current == RequestAccess.Allowed && previous != RequestAccess.Allowed) loadRequests()
                if (current is RequestAccess.NotAllowed || current == RequestAccess.ServerTooOld) dropRequests()
                previous = current
            }
        }
    }

    fun useAccount(session: Session) {
        val bound = signIn
        signIn = session
        if (bound == null) {
            findState.update { it.copy(accountKey = session.accountKey) }
            return
        }
        if (backend.continuing(bound) == session) return
        accountVersion += 1
        titleVersion += 1
        searchJob?.cancel()
        trackJob?.cancel()
        listJob?.cancel()
        refreshJob?.cancel()
        searchJob = null
        trackJob = null
        trackingRun += 1
        trackingId = null
        listJob = null
        refreshJob = null
        findState.value = FindState(accountKey = session.accountKey)
        titleState.value = TitleState()
        trackState.value = TrackState()
    }

    fun onShown() {
        refreshJob?.cancel()
        refreshJob = viewModelScope.launch {
            backend.refreshAccess()
            if (backend.access.value == RequestAccess.Allowed) loadRequests()
        }
    }

    fun clearQuery() {
        searchJob?.cancel()
        findState.update { it.copy(query = "", searchedFor = null, results = emptyList(), searchError = null, searching = false) }
    }

    fun allowRequesting() {
        viewModelScope.launch {
            backend.allowRequesting()?.let { browser.trySend(it) }
        }
    }

    fun reopenApproval() {
        (backend.access.value as? RequestAccess.Approving)?.let { browser.trySend(it.browserUri) }
    }

    fun cancelApproval() = backend.cancelApproval()

    fun setQuery(value: String) = findState.update { it.copy(query = value.take(200)) }

    fun search() {
        val query = findState.value.query.trim()
        if (query.isEmpty()) {
            searchJob?.cancel()
            findState.update { it.copy(searchedFor = null, results = emptyList(), searchError = null, searching = false) }
            return
        }
        if (findState.value.searching && findState.value.searchedFor == query) return
        searchJob?.cancel()
        findState.update { it.copy(searching = true, searchError = null) }
        searchJob = viewModelScope.launch {
            val owner = backend.signedIn()
            try {
                val items = backend.discover(query)
                findState.update { it.copy(searching = false, searchedFor = query, results = items) }
            } catch (error: ApiException) {
                react(error, owner)
                findState.update { it.copy(searching = false, searchedFor = query, results = emptyList(), searchError = error) }
            }
        }
    }

    fun loadRequests() {
        if (listJob?.isActive == true) return
        findState.update { it.copy(requestsRefreshing = true) }
        val account = accountVersion
        listJob = viewModelScope.launch {
            val owner = backend.signedIn()
            try {
                val fresh = unchangedRequests()
                if (account != accountVersion) return@launch
                if (fresh != null) {
                    findState.update { it.copy(requests = fresh) }
                    stateVersion += 1
                }
                findState.update { it.copy(requestsLoaded = true, requestsRefreshing = false, requestsError = null) }
            } catch (error: ApiException) {
                if (account != accountVersion) return@launch
                findState.update { it.copy(requestsLoaded = true, requestsRefreshing = false, requestsError = error) }
                react(error, owner)
            }
        }
    }

    private suspend fun unchangedRequests(): List<RequestItem>? {
        repeat(2) {
            val started = listVersion
            val fresh = backend.requests()
            if (listVersion == started) return fresh
        }
        return null
    }

    private fun dropRequests() {
        listJob?.cancel()
        listJob = null
        findState.update { it.copy(requests = emptyList(), requestsLoaded = false, requestsRefreshing = false, requestsError = null) }
    }

    suspend fun followRequests() {
        while (true) {
            delay(pollIntervalMs * 3)
            if (findState.value.requests.any { it.stage.isOpen }) loadRequests()
        }
    }

    fun choose(item: DiscoverItem) {
        titleVersion += 1
        titleState.value = TitleState(item = item)
        navigation.trySend(FindDestination.Title)
    }

    fun toggleFormat(format: BookType) {
        val current = titleState.value
        if (current.submitting || current.item?.format(format)?.state != FormatState.REQUESTABLE) return
        val formats = if (format in current.formats) current.formats - format else current.formats + format
        titleState.value = current.copy(formats = requestFormats.filter { it in formats }, message = null)
    }

    fun submit(formats: List<BookType>) {
        val current = titleState.value
        val item = current.item ?: return
        if (current.submitting || formats.isEmpty() || formats != current.formats) return
        val version = titleVersion
        val account = accountVersion
        titleState.value = current.copy(submitting = true, message = null)
        viewModelScope.launch {
            val owner = backend.signedIn()
            val accepted = mutableListOf<RequestItem>()
            val messages = mutableListOf<String>()
            try {
                val send = backend.requestSender()
                for (format in formats) {
                    val outcome = send(NewRequest.from(item, format))
                    if (account != accountVersion) return@launch
                    when (outcome) {
                        is RequestOutcome.Created, is RequestOutcome.Existing -> {
                            val request = requireNotNull(outcome.request)
                            markRequested(item, format, request)
                            accepted += request
                        }
                        is RequestOutcome.InLibrary -> {
                            updateFormat(item, format) { it.copy(state = FormatState.IN_LIBRARY, publicationId = outcome.publicationId) }
                            messages += "This ${format.word} is already in the library."
                        }
                        is RequestOutcome.RequestedBySomeone -> {
                            updateFormat(item, format) { it.copy(state = FormatState.REQUESTED_BY_SOMEONE) }
                            messages += outcome.message ?: "Someone on this server already asked for this ${format.word}. It will appear in the library when it arrives."
                        }
                        is RequestOutcome.Refused -> {
                            val message = outcome.message ?: "The server didn't accept this request."
                            messages += if (formats.size == 1) message else "${format.label}: $message"
                        }
                    }
                }
            } catch (error: ApiException) {
                if (account != accountVersion) return@launch
                react(error, owner)
                messages += requestFailure(error)
            }
            if (version != titleVersion) return@launch

            if (formats.size > 1 && accepted.isNotEmpty()) {
                val names = accepted.joinToString(" and ") { it.bookType.word }
                messages.add(0, "You can now follow the $names request${if (accepted.size == 1) "" else "s"}.")
            }
            titleState.update { it.copy(submitting = false, message = messages.joinToString("\n").ifEmpty { null }) }
            if (formats.size == 1) {
                accepted.singleOrNull()?.let(::openRequest)
            }
        }
    }

    fun openRequest(request: RequestItem) {
        follow(request)
        navigation.trySend(FindDestination.Request(request.id))
    }

    fun follow(request: RequestItem) {
        trackState.value = TrackState(request = request)
    }

    fun followId(id: String) {
        if (trackState.value.request?.id != id) trackState.value = TrackState(loading = true)
    }

    fun startTracking(id: String) {
        trackJob?.cancel()
        trackingRun += 1
        val run = trackingRun
        trackingId = id
        trackJob = viewModelScope.launch {
            try {
                var seen: RequestItem? = null
                while (isActive) {
                    val owner = backend.signedIn()
                    try {
                        val started = stateVersion
                        val fresh = backend.request(id)
                        val applied = observe(fresh, seen, concurrent = stateVersion != started)
                        seen = fresh
                        if (applied != null) {
                            trackState.update { it.copy(request = applied, loading = false, error = null) }
                            if (!applied.stage.isOpen) break
                        } else {
                            val current = knownRequest(id)
                            trackState.update { it.copy(request = current ?: it.request, loading = false, error = null) }
                            if (current?.stage?.isOpen == false) break
                        }
                    } catch (error: ApiException) {
                        react(error, owner)
                        trackState.update { it.copy(loading = false, error = error) }
                        if (!error.isRetryable) break
                    }
                    delay(pollIntervalMs)
                }
            } finally {
                if (trackingRun == run) trackingId = null
            }
        }
    }

    fun stopTracking() {
        trackingRun += 1
        trackingId = null
        trackJob?.cancel()
        trackJob = null
    }

    fun cancelRequest() {
        val request = trackState.value.request ?: return
        if (trackState.value.cancelling) return
        val wasTracking = trackJob != null
        trackJob?.cancel()
        trackJob = null
        trackState.update { it.copy(cancelling = true, cancelMessage = null) }
        val account = accountVersion
        viewModelScope.launch {
            try {
                val updated = backend.cancel(request.id)
                if (account != accountVersion) return@launch
                acknowledge(updated)
                if (trackState.value.request?.id == request.id || trackingId == request.id) {
                    trackState.update { it.copy(request = updated, loading = false, error = null, cancelling = false) }
                    if (!updated.stage.isOpen) {
                        stopTracking()
                    } else if (wasTracking) {
                        startTracking(request.id)
                    }
                }
            } catch (error: ApiException) {
                if (account != accountVersion) return@launch
                val message = when (error) {
                    is ApiException.Rejected -> error.detail ?: "This request can't be cancelled now."
                    else -> requestFailure(error)
                }
                if (trackState.value.request?.id == request.id || trackingId == request.id) {
                    trackState.update { it.copy(cancelling = false, cancelMessage = message) }
                    if (wasTracking) startTracking(request.id)
                }
            }
        }
    }

    fun openPublication(id: String, onReady: (Publication) -> Unit) {
        if (trackState.value.opening) return
        trackState.update { it.copy(opening = true, cancelMessage = null) }
        viewModelScope.launch {
            try {
                onReady(backend.publication(id))
                trackState.update { it.copy(opening = false) }
            } catch (error: ApiException) {
                trackState.update { it.copy(opening = false, cancelMessage = requestFailure(error)) }
            }
        }
    }

    private fun react(error: ApiException, owner: Session?) {
        when (error) {
            is ApiException.Forbidden -> lostPermission()
            is ApiException.Unsupported -> owner?.let(backend::continuing)?.let(backend::serverLacksRequesting)
            else -> Unit
        }
    }

    private fun lostPermission() {
        viewModelScope.launch {
            try {
                backend.refreshScopes()
            } catch (_: ApiException) {
            }
        }
    }

    private fun markRequested(item: DiscoverItem, format: BookType, request: RequestItem) {
        updateFormat(item, format) { it.copy(state = FormatState.REQUESTED, request = request) }
        findState.update { state -> state.copy(requests = listOf(request) + state.requests.filterNot { it.id == request.id }) }
        listVersion += 1
        stateVersion += 1
    }

    private fun updateFormat(item: DiscoverItem, format: BookType, change: (FormatOption) -> FormatOption) {
        fun DiscoverItem.withUpdatedFormat() = copy(formats = formats.map { if (it.bookType == format) change(it) else it })

        titleState.update { state ->
            val updated = state.item?.takeIf { it.id == item.id }?.withUpdatedFormat() ?: return@update state
            state.copy(item = updated, formats = state.formats.filter { updated.format(it)?.state == FormatState.REQUESTABLE })
        }
        findState.update { state -> state.copy(results = state.results.map { if (it.id == item.id) it.withUpdatedFormat() else it }) }
    }

    private fun knownRequest(id: String): RequestItem? =
        findState.value.requests.firstOrNull { it.id == id } ?: trackState.value.request?.takeIf { it.id == id }

    private fun observe(request: RequestItem, lastObserved: RequestItem?, concurrent: Boolean): RequestItem? {
        val tracked = trackState.value.request
        if (tracked != null && tracked.id == request.id && request.isStaleAgainst(tracked, concurrent)) return null
        val existing = findState.value.requests.firstOrNull { it.id == request.id }
        if (existing == null) {
            if (lastObserved != request) listVersion += 1
            return request
        }
        if (request.isStaleAgainst(existing, concurrent)) return null
        if (existing != request) {
            findState.update { state -> state.copy(requests = state.requests.map { if (it.id == request.id) request else it }) }
            listVersion += 1
        }
        return request
    }

    private fun acknowledge(request: RequestItem) {
        findState.update { state -> state.copy(requests = state.requests.map { if (it.id == request.id) request else it }) }
        listVersion += 1
        stateVersion += 1
    }
}

internal fun RequestItem.isNewerThan(other: RequestItem): Boolean {
    val mine = updatedAt?.takeIf { it.isNotEmpty() } ?: return false
    val theirs = other.updatedAt?.takeIf { it.isNotEmpty() } ?: return false
    val left = requestInstant(mine)
    val right = requestInstant(theirs)
    return if (left != null && right != null) left > right else mine > theirs
}

internal fun RequestItem.isStaleAgainst(current: RequestItem, concurrent: Boolean): Boolean =
    current.isNewerThan(this) || (concurrent && !current.stage.isOpen && stage.isOpen && !isNewerThan(current))

private fun requestInstant(value: String): Instant? = try {
    OffsetDateTime.parse(value).toInstant()
} catch (_: DateTimeParseException) {
    null
}

fun showsRequestsBadge(state: FindState, access: RequestAccess, accountKey: String): Boolean =
    access == RequestAccess.Allowed && state.accountKey == accountKey && state.requests.any { it.stage.isOpen }

sealed interface FindDestination {
    data object Title : FindDestination
    data class Request(val id: String) : FindDestination
}

internal val requestFormats = listOf(BookType.EBOOK, BookType.AUDIOBOOK)

internal val BookType.word: String get() = if (this == BookType.EBOOK) "ebook" else "audiobook"

internal fun requestFailure(error: ApiException): String = when {
    error.isPlainOffline -> "You're offline. Requesting needs a connection to your server."
    error is ApiException.Offline -> "The server's security certificate couldn't be trusted."
    error is ApiException.Forbidden -> "This connection isn't allowed to request books any more. Allow requesting again from Find."
    error is ApiException.Server -> "The server had a problem (error ${error.status}). Try again in a moment."
    error is ApiException.NotFound -> "That isn't on the server any more."
    error is ApiException.Rejected -> error.detail ?: "The server didn't accept that."
    error is ApiException.Unsupported -> "This server doesn't offer requesting yet."
    else -> "Something went wrong. Try again."
}
