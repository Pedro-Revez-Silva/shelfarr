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
import org.shelfarr.app.core.NewRequest
import org.shelfarr.app.core.Publication
import org.shelfarr.app.core.RequestAccess
import org.shelfarr.app.core.RequestItem
import org.shelfarr.app.core.RequestOutcome
import org.shelfarr.app.core.RequestStage
import org.shelfarr.app.ui.find.FindBackend
import org.shelfarr.app.ui.find.FindState
import org.shelfarr.app.ui.find.FindViewModel
import org.shelfarr.app.ui.find.showsRequestsBadge

private class PausableFindBackend(initial: RequestAccess = RequestAccess.Allowed) : FindBackend {
    override val access = MutableStateFlow(initial)
    val stored = mutableListOf<RequestItem>()
    var gate: CompletableDeferred<Unit>? = null
    var detailGate: CompletableDeferred<Unit>? = null
    var refreshGate: CompletableDeferred<Unit>? = null
    var listFailure: ApiException? = null
    var lacked = 0
    var refreshes = 0
    var signedInAs: String? = "A"
    val lackedFor = mutableListOf<String?>()
    private var counter = 0

    override fun accountKey() = signedInAs
    override suspend fun refreshAccess() {
        refreshGate?.let {
            refreshGate = null
            it.await()
        }
        refreshes += 1
    }
    override suspend fun allowRequesting(): String? = null
    override fun cancelApproval() = Unit
    override fun serverLacksRequesting(accountKey: String?) {
        lackedFor += accountKey
        if (accountKey != signedInAs) return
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
        val index = stored.indexOfFirst { it.id == id }
        val cancelled = stored[index].copy(stage = RequestStage.FAILED, canCancel = false)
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
        find.useAccount("A")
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
        find.useAccount("A")
        assertEquals(RequestStage.DOWNLOADING, find.find.value.requests.single().stage)

        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()
        find.follow(find.find.value.requests.single())
        find.cancelRequest()
        assertEquals(RequestStage.FAILED, find.find.value.requests.single().stage)

        gate.complete(Unit)
        assertEquals(RequestStage.FAILED, find.find.value.requests.single().stage)
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, "A"))
    }

    @Test
    fun `an older detail read delivered just before the list never revives a finished request`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1").copy(updatedAt = "2026-12-08T10:00:00Z")
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        find.useAccount("A")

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
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, "A"))
    }

    @Test
    fun `an older list row never replaces a newer detail read`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1").copy(updatedAt = "2026-12-08T10:00:00Z")
        val find = FindViewModel(backend, pollIntervalMs = 60_000)
        find.useAccount("A")

        val list = CompletableDeferred<Unit>().also { backend.gate = it }
        find.loadRequests()
        backend.stored[0] = open("r1", RequestStage.AVAILABLE).copy(updatedAt = "2026-12-08T10:00:09Z")
        find.startTracking("r1")
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })

        list.complete(Unit)
        assertEquals(listOf(RequestStage.AVAILABLE), find.find.value.requests.map { it.stage })
        assertFalse(showsRequestsBadge(find.find.value, RequestAccess.Allowed, "A"))
    }

    @Test
    fun `a late not implemented answer from the previous account never disables the next one`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        val find = FindViewModel(backend)
        find.useAccount("A")

        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        backend.listFailure = ApiException.Unsupported("not_implemented_in_go_runtime")
        find.loadRequests()
        backend.signedInAs = "B"
        gate.complete(Unit)
        assertEquals(listOf<String?>("A"), backend.lackedFor)
        assertEquals(0, backend.lacked)
        assertEquals(RequestAccess.Allowed, backend.access.value)
    }

    @Test
    fun `switching accounts cancels a capability refresh still in flight`() {
        val backend = PausableFindBackend()
        val find = FindViewModel(backend)
        find.useAccount("A")
        val held = CompletableDeferred<Unit>().also { backend.refreshGate = it }
        find.onShown()
        find.useAccount("B")
        held.complete(Unit)
        assertEquals(0, backend.refreshes)
    }

    @Test
    fun `switching accounts clears the requests and the badge at once`() {
        val backend = PausableFindBackend()
        backend.stored += open("a-1")
        val find = FindViewModel(backend)
        find.useAccount("A")
        find.follow(find.find.value.requests.single())
        assertTrue(showsRequestsBadge(find.find.value, backend.access.value, "A"))
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, "B"))

        backend.stored.clear()
        val gate = CompletableDeferred<Unit>().also { backend.gate = it }
        backend.stored += open("a-late")
        find.loadRequests()
        find.useAccount("B")
        assertEquals(FindState(accountKey = "B"), find.find.value)
        assertEquals(null, find.track.value.request)
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, "B"))

        gate.complete(Unit)
        assertTrue(find.find.value.requests.isEmpty())

        backend.access.value = RequestAccess.NotAllowed()
        find.useAccount("C")
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, "C"))
    }

    @Test
    fun `losing the requesting scope empties the list and marks it unloaded`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        val find = FindViewModel(backend)
        find.useAccount("A")
        assertTrue(find.find.value.requestsLoaded)

        backend.access.value = RequestAccess.NotAllowed()
        assertTrue(find.find.value.requests.isEmpty())
        assertFalse(find.find.value.requestsLoaded)
        assertFalse(showsRequestsBadge(find.find.value, backend.access.value, "A"))
    }

    @Test
    fun `a Go runtime that has not implemented requests moves access to server too old`() {
        val backend = PausableFindBackend()
        backend.stored += open("r1")
        backend.listFailure = ApiException.Unsupported("not_implemented_in_go_runtime")
        val find = FindViewModel(backend)
        find.useAccount("A")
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
