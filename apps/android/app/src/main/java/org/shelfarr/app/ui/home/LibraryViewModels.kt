package org.shelfarr.app.ui.home

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import org.shelfarr.app.AccountServices
import org.shelfarr.app.AppContainer
import org.shelfarr.app.core.ApiException
import org.shelfarr.app.core.BookType
import org.shelfarr.app.core.DownloadRecord
import org.shelfarr.app.core.LibraryCoverage
import org.shelfarr.app.core.LibraryFilter
import org.shelfarr.app.core.OfflineLibraryResult
import org.shelfarr.app.core.LibraryQuery
import org.shelfarr.app.core.LibrarySort
import org.shelfarr.app.core.ReadingStatus
import org.shelfarr.app.core.LibraryPage
import org.shelfarr.app.core.ServerAddress
import org.shelfarr.app.core.Session
import org.shelfarr.app.core.Publication

sealed interface HomeState {
    data object Loading : HomeState
    data class Failed(val error: ApiException) : HomeState
    data class Loaded(
        val inProgress: List<Publication>,
        val books: List<Publication>,
        val audiobooks: List<Publication>,
        val downloads: List<Publication> = emptyList(),
        val hasDownloadRecords: Boolean = false,
        val offline: ApiException? = null,
    ) : HomeState {
        val isEmpty: Boolean get() = inProgress.isEmpty() && books.isEmpty() && audiobooks.isEmpty() && downloads.isEmpty()
    }
}

class HomeViewModel(
    private val loadContinue: suspend () -> List<Publication>,
    private val loadShelf: suspend () -> List<Publication>,
    downloads: StateFlow<Map<String, DownloadRecord>>,
    online: Flow<Boolean> = emptyFlow(),
) : ViewModel() {
    constructor(container: AppContainer) : this(container, container.currentAccount())

    private constructor(container: AppContainer, account: AccountServices?) : this(
        loadContinue = {
            val services = account ?: throw ApiException.Unauthorized()
            services.continueReading(limit = CONTINUE_LIMIT)
        },
        loadShelf = {
            val services = account ?: throw ApiException.Unauthorized()
            services.libraryPage(LibraryQuery(), cursor = null).items
        },
        downloads = account?.downloads?.records ?: MutableStateFlow(emptyMap()),
        online = container.network.online,
    )

    private val base = MutableStateFlow<HomeState>(HomeState.Loading)

    val state: StateFlow<HomeState> = combine(base, downloads) { state, records ->
        if (state !is HomeState.Loaded) return@combine state
        val ready = records.values.filter { it.isReady }.sortedByDescending { it.updatedAtEpochMs }.map { it.publication }
        state.copy(downloads = ready, hasDownloadRecords = records.isNotEmpty())
    }.stateIn(viewModelScope, SharingStarted.Eagerly, HomeState.Loading)

    private var request: Job? = null

    init {
        viewModelScope.launch {
            online.distinctUntilChanged().collect { available ->
                if (available && (base.value as? HomeState.Loaded)?.offline != null) refresh()
            }
        }
    }

    fun refresh() {
        request?.cancel()
        request = viewModelScope.launch {
            try {
                val loaded = coroutineScope {
                    val continuing = async {
                        try {
                            loadContinue()
                        } catch (_: ApiException.NotFound) {
                            null
                        }
                    }
                    val shelf = async { loadShelf() }
                    val items = shelf.await()
                    val recent = continuing.await() ?: items
                        .filter { it.progress?.isUsable == true }
                        .sortedByDescending { it.progress?.updatedAt.orEmpty() }
                    HomeState.Loaded(
                        inProgress = recent.filter { it.status == ReadingStatus.IN_PROGRESS },
                        books = items.filter { it.bookType == BookType.EBOOK },
                        audiobooks = items.filter { it.bookType == BookType.AUDIOBOOK },
                    )
                }
                base.value = loaded
            } catch (error: ApiException) {
                val current = base.value
                base.value = when {
                    current is HomeState.Loaded && current.offline == null -> current
                    error.isPlainOffline -> HomeState.Loaded(emptyList(), emptyList(), emptyList(), offline = error)
                    else -> HomeState.Failed(error)
                }
            }
        }
    }

    fun retry() {
        if (base.value !is HomeState.Loaded) base.value = HomeState.Loading
        refresh()
    }

    companion object {
        const val CONTINUE_LIMIT = 10
    }
}

data class OfflineLibrary(val reason: ApiException, val coverage: LibraryCoverage)

data class LibraryState(
    val filter: LibraryFilter = LibraryFilter.ALL,
    val query: String = "",
    val status: ReadingStatus? = null,
    val sort: LibrarySort = LibrarySort.RECENT,
    val items: List<Publication> = emptyList(),
    val loading: Boolean = true,
    val loadingMore: Boolean = false,
    val nextCursor: String? = null,
    val error: ApiException? = null,
    val pageFailed: Boolean = false,
    val offline: OfflineLibrary? = null,
) {
    val libraryQuery: LibraryQuery get() = LibraryQuery(filter, query, status, sort)
    val isFiltered: Boolean get() = query.isNotBlank() || status != null
}

class LibraryViewModel(
    private val signedIn: () -> Session?,
    private val loadOffline: suspend (LibraryQuery) -> OfflineLibraryResult? = { null },
    online: Flow<Boolean> = emptyFlow(),
    private val loadPage: suspend (ServerAddress, LibraryQuery, String?) -> LibraryPage,
) : ViewModel() {
    constructor(container: AppContainer) : this(
        signedIn = { container.sessions.signedIn },
        loadOffline = { query -> container.currentAccount()?.offlineLibrary(query) },
        online = container.network.online,
        loadPage = { _, query, cursor ->
            val account = container.currentAccount() ?: throw ApiException.Unauthorized()
            account.libraryPage(query, cursor)
        },
    )
    private val mutableState = MutableStateFlow(LibraryState())
    val state: StateFlow<LibraryState> = mutableState.asStateFlow()

    private var request: Job? = null
    private var generation = 0

    init {
        reload()
        viewModelScope.launch {
            online.distinctUntilChanged().collect { available ->
                if (available && mutableState.value.offline != null) reload()
            }
        }
    }

    fun setFilter(filter: LibraryFilter) {
        if (filter == mutableState.value.filter) return
        mutableState.update { it.copy(filter = filter) }
        reload()
    }

    fun setStatus(status: ReadingStatus?) {
        if (status == mutableState.value.status) return
        mutableState.update { it.copy(status = status) }
        reload()
    }

    fun setSort(sort: LibrarySort) {
        if (sort == mutableState.value.sort) return
        mutableState.update { it.copy(sort = sort) }
        reload()
    }

    fun setQuery(query: String) {
        mutableState.update { it.copy(query = query) }
        reload(debounceMs = SEARCH_DEBOUNCE_MS)
    }

    fun reload(debounceMs: Long = 0) {
        val server = signedIn()?.server ?: return
        request?.cancel()
        val generation = ++this.generation
        val query = mutableState.value.libraryQuery
        val wasOffline = mutableState.value.offline != null
        mutableState.update { it.copy(loading = true, loadingMore = false, nextCursor = null, error = null, pageFailed = false) }
        request = viewModelScope.launch {
            if (wasOffline) showOffline(generation, query, mutableState.value.offline!!.reason, stillTrying = true)
            if (debounceMs > 0) delay(debounceMs)
            mutableState.update { it.copy(loading = true, error = null, pageFailed = false) }
            try {
                val page = loadPage(server, query, null)
                if (generation != this@LibraryViewModel.generation) return@launch
                mutableState.update {
                    it.copy(items = page.items, nextCursor = page.nextCursor, loading = false, offline = null)
                }
            } catch (error: ApiException) {
                if (generation != this@LibraryViewModel.generation) return@launch
                if (error.isPlainOffline && showOffline(generation, query, error, stillTrying = false)) return@launch
                mutableState.update { it.copy(loading = false, error = error, items = emptyList(), nextCursor = null, offline = null) }
            }
        }
    }

    private suspend fun showOffline(generation: Int, query: LibraryQuery, reason: ApiException, stillTrying: Boolean): Boolean {
        val local = loadOffline(query) ?: return false
        if (generation != this.generation) return true
        if (local.coverage.titles == 0 && local.items.isEmpty()) return false
        mutableState.update {
            it.copy(
                items = local.items,
                nextCursor = null,
                loading = stillTrying,
                error = null,
                offline = OfflineLibrary(reason, local.coverage),
            )
        }
        return true
    }

    fun loadMore() {
        val server = signedIn()?.server ?: return
        val current = mutableState.value
        val cursor = current.nextCursor ?: return
        if (current.loading || current.loadingMore || current.offline != null) return
        val generation = this.generation
        val query = current.libraryQuery
        mutableState.update { it.copy(loadingMore = true, pageFailed = false) }
        request = viewModelScope.launch {
            try {
                val page = loadPage(server, query, cursor)
                if (generation != this@LibraryViewModel.generation) return@launch
                mutableState.update {
                    it.copy(items = it.items + page.items.filter { new -> it.items.none { old -> old.id == new.id } }, nextCursor = page.nextCursor, loadingMore = false)
                }
            } catch (_: ApiException) {
                if (generation != this@LibraryViewModel.generation) return@launch
                mutableState.update { it.copy(loadingMore = false, pageFailed = true) }
            }
        }
    }

    private companion object {
        const val SEARCH_DEBOUNCE_MS = 350L
    }
}
