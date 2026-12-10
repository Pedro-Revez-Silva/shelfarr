package org.shelfarr.app.ui

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.shelfarr.app.core.ApiException
import org.shelfarr.app.core.ApiJson
import org.shelfarr.app.core.BookType
import org.shelfarr.app.core.DiscoverItem
import org.shelfarr.app.core.FormatOption
import org.shelfarr.app.core.FormatState
import org.shelfarr.app.core.Me
import org.shelfarr.app.core.NewRequest
import org.shelfarr.app.core.Publication
import org.shelfarr.app.core.RequestAccess
import org.shelfarr.app.core.RequestItem
import org.shelfarr.app.core.RequestOutcome
import org.shelfarr.app.core.RequestStage
import org.shelfarr.app.core.SecureStore
import org.shelfarr.app.core.ServerAddress
import org.shelfarr.app.core.Session
import org.shelfarr.app.core.SessionManager
import org.shelfarr.app.ui.find.FindBackend
import org.shelfarr.app.ui.find.FindState
import org.shelfarr.app.ui.find.FindViewModel
import org.shelfarr.app.ui.find.showsRequestsBadge

private class PausableFindBackend(initial: RequestAccess = RequestAccess.Allowed) : FindBackend {
    override val access = MutableStateFlow(initial)
    val stored = mutableListOf<RequestItem>()
    var gate: CompletableDeferred<Unit>? = null
    var detailGate: CompletableDeferred<Unit>? = null
    var cancelGate: CompletableDeferred<Unit>? = null
    var cancelUpdatedAt: String? = null
    var refreshGate: CompletableDeferred<Unit>? = null
    var listFailure: ApiException? = null
    var lacked = 0
    var refreshes = 0
    private var counter = 0
    private var issued = 0
    private val address = (ServerAddress.parse("https://books.example") as ServerAddress.ParseResult.Valid).address
    private val sessions = SessionManager(object : SecureStore {
        val values = HashMap<String, String>()
        override fun read(name: String) = values[name]
        override fun write(name: String, value: String) {
            values[name] = value
        }
        override fun delete(name: String) {
            values.remove(name)
        }
    })

    fun signIn(user: String): Session {
        issued += 1
        val session = Session(address, Me(user, "Reader $user"), "token-$issued")
        sessions.clear()
        sessions.signIn(session)
        return session
    }

    override fun signedIn() = sessions.signedIn
    override fun continuing(earlier: Session) = sessions.continuing(earlier)
    override suspend fun refreshAccess() {
        refreshGate?.let {
            refreshGate = null
            it.await()
        }
        refreshes += 1
    }
    override suspend fun allowRequesting(): String? = null
    override fun cancelApproval() = Unit
    override fun serverLacksRequesting(session: Session) {
        if (session != sessions.signedIn) return
        lacked += 1
        access.value = RequestAccess.ServerTooOld
    }
    override suspend fun refreshScopes() = Unit
    override suspend fun discover(query: String): List<DiscoverItem> = emptyList()

    override suspend fun requests(): List<RequestItem> {
        val snapshot = stored.toList()
        gate?.let {
            gate = null
            it.await()
        }
        listFailure?.let { throw it }
        return snapshot
    }

    override suspend fun request(id: String): RequestItem {
        val found = stored.first { it.id == id }
        detailGate?.let {
            detailGate = null
            it.await()
        }
        return found
    }

    override fun requestSender(): suspend (NewRequest) -> RequestOutcome = { request ->
        counter += 1
        val created = RequestItem(id = "new-$counter", stage = RequestStage.QUEUED, title = request.title, bookType = request.bookType, canCancel = true)
        stored.add(0, created)
        RequestOutcome.Created(created)
    }

    override suspend fun cancel(id: String): RequestItem {
        cancelGate?.let {
            cancelGate = null
            it.await()
        }
        val index = stored.indexOfFirst { it.id == id }
        val current = stored[index]
        val cancelled = current.copy(stage = RequestStage.FAILED, canCancel = false, updatedAt = cancelUpdatedAt ?: current.updatedAt)
        stored[index] = cancelled
        return cancelled
    }

    override suspend fun publication(id: String): Publication = throw ApiException.NotFound()
}

private fun open(id: String, stage: RequestStage = RequestStage.DOWNLOADING) =
    RequestItem(id = id, stage = stage, title = "Book $id", bookType = BookType.AUDIOBOOK, canCancel = true)

private val title = DiscoverItem(
    id = "w1",
    workId = "w1",
    title = "The Lighthouse Keeper",
    formats = listOf(FormatOption(BookType.EBOOK, FormatState.REQUESTABLE), FormatOption(BookType.AUDIOBOOK, FormatState.REQUESTABLE)),
)

@OptIn(ExperimentalCoroutinesApi::class)
class FindRequestsStateTest {
    @Before
    fun setUp() = Dispatchers.setMain(UnconfinedTestDispatcher())

    @After
    fun tearDown() = Dispatchers.resetMain()

    @Test
    fun `a request submitted while the list is loading survives the stale list`() {
        val backend = PausableFindBackend()
        backend.stored += open("old")
        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        val find = FindViewModel(backend)
        find.useAccount(backend.signIn("A"))
        assertTrue(find.find.value.requestsRefreshing)

        find.choose(title)
        find.toggleFormat(BookType.AUDIOBOOK)
        find.submit(listOf(BookType.AUDIOBOOK))
        assertEquals(listOf("new-1"), find.find.value.requests.map { it.id })

        gate.complete(Unit)
        assertEquals(listOf("new-1", "old"), find.find.value.requests.map { it.id })
        assertFalse(find.find.value.requestsRefreshing)

        find.loadRequests()
        assertEquals(listOf("new-1", "old"), find.find.value.requests.map { it.id })
    }

    @Test
    fun `a request cancelled while the list is loading stays cancelled`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        val find = FindViewModel(backend)
        val a = backend.signIn("A")
        find.useAccount(a)
        assertEquals(RequestStage.DOWNLOADING, find.find.value.requests.single().stage)

        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()
        find.follow(find.find.value.requests.single())
        find.cancelRequest()
        assertEquals(RequestStage.FAILED, find.find.value.requests.single().stage)

        gate.complete(Unit)
        assertEquals(RequestStage.FAILED, find.find.value.requests.single().stage)
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `an older detail read delivered just before the list never revives a finished request`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1").copy(updatedAt = "2026-12-08T10:00:00Z")
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)

        backend.stored[0] = open("r1").copy(updatedAt = "2026-12-08T10:00:05Z")
        val detail = CompletableDeferred<Unit>().also { backend.detailGate = it }
        find.startTracking("r1")
        backend.stored[0] = open("r1", RequestStage.AVAILABLE).copy(updatedAt = "2026-12-08T10:00:09Z")
        val list = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()

        detail.complete(Unit)
        assertEquals(RequestStage.DOWNLOADING, find.track.value.request?.stage)
        list.complete(Unit)
        find.stopTracking()
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `an older list row never replaces a newer detail read`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1").copy(updatedAt = "2026-12-08T10:00:00Z")
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)

        val list = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()
        backend.stored[0] = open("r1", RequestStage.AVAILABLE).copy(updatedAt = "2026-12-08T10:00:09Z")
        find.startTracking("r1")
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })

        list.complete(Unit)
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `a submitted request a detail read finished stays finished when a list from before the submit lands`() {
        val backend = PausableFindBackend()
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)

        val list = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()
        find.choose(title)
        find.toggleFormat(BookType.AUDIOBOOK)
        find.submit(listOf(BookType.AUDIOBOOK))
        assertEquals(listOf(RequestStage.QUEUED), find.find.value.requests.map { it.stage })

        backend.stored[0] = backend.stored[0].copy(stage = RequestStage.AVAILABLE, updatedAt = "2026-12-08T10:00:09Z")
        find.startTracking("new-1")
        find.stopTracking()
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })

        list.complete(Unit)
        assertEquals(listOf("new-1"), find.find.value.requests.map { it.id })
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `a list held across a detail read with the same second never revives a finished request`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1").copy(updatedAt = "2026-12-08T10:00:00Z")
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)

        backend.stored[0] = open("r1").copy(updatedAt = "2026-12-08T10:00:05Z")
        val list = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()
        backend.stored[0] = open("r1", RequestStage.AVAILABLE).copy(updatedAt = "2026-12-08T10:00:05Z")
        find.startTracking("r1")
        find.stopTracking()
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })

        list.complete(Unit)
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `a first list held across a detail read refetches the finished row`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1").copy(updatedAt = "2026-12-08T10:00:05Z")
        val list = CompletableDeferred<Unit>().also { backend.gate = it }
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)
        assertTrue(find.find.value.requests.isEmpty())

        backend.stored[0] = open("r1", RequestStage.AVAILABLE).copy(updatedAt = "2026-12-08T10:00:05Z")
        find.follow(open("r1").copy(updatedAt = "2026-12-08T10:00:05Z"))
        find.startTracking("r1")
        assertEquals(RequestStage.AVAILABLE, find.track.value.request?.stage)

        list.complete(Unit)
        assertEquals(listOf("r1"), find.find.value.requests.map { it.id })
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `an older detail poll never revives an acknowledged cancellation`() {
        for (cancelAt in listOf("2026-12-08T10:00:06Z", "2026-12-08T10:00:05Z")) {
            val backend = PausableFindBackend()
            val queued = open("r1", RequestStage.QUEUED).copy(updatedAt = "2026-12-08T10:00:05Z")
            backend.stored += queued
            backend.cancelUpdatedAt = cancelAt
            val find = FindViewModel(backend, pollIntervalMs = 60_000)
            val a = backend.signIn("A")
            find.useAccount(a)

            find.follow(queued)
            val cancel = CompletableDeferred<Unit>().also { backend.cancelGate = it }
            find.cancelRequest()

            find.stopTracking()
            find.follow(queued)
            val detail = CompletableDeferred<Unit>().also { backend.detailGate = it }
            find.startTracking("r1")

            cancel.complete(Unit)
            assertEquals(listOf(RequestStage.FAILED), find.find.value.requests.map { it.stage })
            assertEquals(RequestStage.FAILED, find.track.value.request?.stage)

            detail.complete(Unit)
            assertEquals(cancelAt, listOf(RequestStage.FAILED), find.find.value.requests.map { it.stage })
            assertEquals(cancelAt, RequestStage.FAILED, find.track.value.request?.stage)
            assertFalse(cancelAt, showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))

            if (cancelAt == "2026-12-08T10:00:06Z") {
                backend.stored[0] = queued
                find.startTracking("r1")
                assertEquals(cancelAt, listOf(RequestStage.FAILED), find.find.value.requests.map { it.stage })
                assertEquals(cancelAt, RequestStage.FAILED, find.track.value.request?.stage)
                assertFalse(cancelAt, showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
            }
        }
    }

    @Test
    fun `a cancellation stops a resumed by id detail poll outside the list`() {
        val backend = PausableFindBackend()
        val queued = open("old-outside", RequestStage.QUEUED).copy(updatedAt = "2026-12-08T10:00:05Z")
        val other = open("other", RequestStage.DOWNLOADING).copy(updatedAt = "2026-12-08T10:00:05Z")
        backend.stored += other
        backend.cancelUpdatedAt = "2026-12-08T10:00:06Z"
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)

        backend.stored += queued
        find.follow(queued)
        val cancel = CompletableDeferred<Unit>().also { backend.cancelGate = it }
        find.cancelRequest()

        find.follow(other)
        find.followId(queued.id)
        assertEquals(null, find.track.value.request)
        val detail = CompletableDeferred<Unit>().also { backend.detailGate = it }
        find.startTracking(queued.id)

        cancel.complete(Unit)
        assertEquals(queued.id, find.track.value.request?.id)
        assertEquals(RequestStage.FAILED, find.track.value.request?.stage)
        assertEquals(listOf(other.id), find.find.value.requests.map { it.id })

        detail.complete(Unit)
        assertEquals(RequestStage.FAILED, find.track.value.request?.stage)
    }

    @Test
    fun `a fresh detail read accepts a same second retry from failed to queued`() {
        val backend = PausableFindBackend()
        val failed = open("r1", RequestStage.FAILED).copy(updatedAt = "2026-12-08T10:00:05Z")
        backend.stored += failed
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        val a = backend.signIn("A")
        find.useAccount(a)
        find.follow(failed)

        backend.stored[0] = open("r1", RequestStage.QUEUED).copy(updatedAt = "2026-12-08T10:00:05Z")
        find.startTracking("r1")
        find.stopTracking()
        assertEquals(RequestStage.QUEUED, find.track.value.request?.stage)
        assertEquals(listOf(RequestStage.QUEUED), find.find.value.requests.map { it.stage })
        assertTrue(showsRequestsBadge(find.find.value, RequestAccess.Allowed, a.accountKey))
    }

    @Test
    fun `a late not implemented answer from the previous account never disables the next one`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        val find = FindViewModel(backend)
        find.useAccount(backend.signIn("A"))

        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        backend.listFailure = ApiException.Unsupported("not_implemented_in_go_runtime")
        find.loadRequests()
        backend.signIn("B")
        gate.complete(Unit)
        assertEquals(0, backend.lacked)
        assertEquals(RequestAccess.Allowed, backend.access.value)
    }

    @Test
    fun `a late not implemented answer never disables a new sign-in to the same account`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        val find = FindViewModel(backend)
        val before = backend.signIn("A")
        find.useAccount(before)

        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        backend.listFailure = ApiException.Unsupported("not_implemented_in_go_runtime")
        find.loadRequests()
        val after = backend.signIn("A")
        assertEquals(before.accountKey, after.accountKey)
        gate.complete(Unit)
        assertEquals(0, backend.lacked)
        assertEquals(RequestAccess.Allowed, backend.access.value)

        backend.listFailure = null
        find.useAccount(after)
        find.onShown()
        assertEquals(listOf("r1"),find.find.value.requests.map { it.id })
        assertEquals(after.accountKey, find.find.value.accountKey)
    }

    @Test
    fun `switching accounts cancels a capability refresh still in flight`() {
        val backend = PausableFindBackend()
        val find = FindViewModel(backend)
        find.useAccount(backend.signIn("A"))
        val held = CompletableDeferred<Unit>().also { backend.refreshGate = it }
        find.onShown()
        find.useAccount(backend.signIn("B"))
        held.complete(Unit)
        assertEquals(0, backend.refreshes)
    }

    @Test
    fun `switching accounts clears the requests and the badge at once`() {
        val backend = PausableFindBackend()
        backend.stored += open("a-1")
        val find = FindViewModel(backend)
        val a = backend.signIn("A")
        find.useAccount(a)
        find.follow(find.find.value.requests.single())
        assertTrue(showsRequestsBadge(find.find.value, backend.access.value, a.accountKey))
        val b = backend.signIn("B")
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, b.accountKey))

        backend.stored.clear()
        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        backend.stored += open("a-late")
        find.loadRequests()
        find.useAccount(b)
        assertEquals(FindState(accountKey = b.accountKey), find.find.value)
        assertEquals(null, find.track.value.request)
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, b.accountKey))

        gate.complete(Unit)
        assertTrue(find.find.value.requests.isEmpty())

        backend.access.value = RequestAccess.NotAllowed()
        val c = backend.signIn("C")
        find.useAccount(c)
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, c.accountKey))
    }

    @Test
    fun `losing the requesting scope empties the list and marks it unloaded`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        val find = FindViewModel(backend)
        val a = backend.signIn("A")
        find.useAccount(a)
        assertTrue(find.find.value.requestsLoaded)

        backend.access.value = RequestAccess.NotAllowed()
        assertTrue(find.find.value.requests.isEmpty())
        assertFalse(find.find.value.requestsLoaded)
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, a.accountKey))
    }

    @Test
    fun `a Go runtime that has not implemented requests moves access to server too old`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        backend.listFailure = ApiException.Unsupported("not_implemented_in_go_runtime")
        backend.signIn("A")
        val find = FindViewModel(backend)
        find.useAccount(backend.signedIn()!!)
        assertEquals(1, backend.lacked)
        assertEquals(RequestAccess.ServerTooOld, backend.access.value)
        assertTrue(find.find.value.requests.isEmpty())
        assertFalse(find.find.value.requestsLoaded)
    }

    @Test
    fun `the requests badge counts only open requests for the current account while allowed`() {
        for (stage in RequestStage.entries) {
            val state = FindState(accountKey = "A", requests = listOf(open("r", stage)))
            assertEquals(stage.name, stage.isOpen, showsRequestsBadge(state, RequestAccess.Allowed, "A"))
        }
        val ready = open("r", RequestStage.AVAILABLE).copy(publicationId = "pub-1")
        assertTrue(ready.isReady)
        assertFalse(showsRequestsBadge(FindState(accountKey = "A", requests = listOf(ready)), RequestAccess.Allowed, "A"))

        val cancelled = ApiJson.decodeFromString<RequestItem>("""{"id":"c","stage":"cancelled","title":"T","book_type":"ebook"}""")
        assertEquals(RequestStage.UNKNOWN, cancelled.stage)
        val settled = listOf(ready, cancelled, open("f", RequestStage.FAILED), open("d", RequestStage.COMPLETED))
        assertFalse(showsRequestsBadge(FindState(accountKey = "A", requests = settled), RequestAccess.Allowed, "A"))

        val mixed = FindState(accountKey = "A", requests = settled + open("q", RequestStage.QUEUED))
        assertTrue(showsRequestsBadge(mixed, RequestAccess.Allowed, "A"))
        val others = listOf(
            RequestAccess.Checking,
            RequestAccess.ServerTooOld,
            RequestAccess.NotAllowed(),
            RequestAccess.NotAllowed("gone"),
            RequestAccess.Approving("ABCD", "https://example.org/v", "https://example.org/v?c", 60),
        )
        for (access in others) assertFalse(access.toString(), showsRequestsBadge(mixed, access, "A"))
        assertFalse(showsRequestsBadge(mixed, RequestAccess.Allowed, "B"))
        assertFalse(showsRequestsBadge(mixed.copy(accountKey = null), RequestAccess.Allowed, "A"))
    }
}
