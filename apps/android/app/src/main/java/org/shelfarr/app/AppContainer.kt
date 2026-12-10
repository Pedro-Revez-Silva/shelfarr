package org.shelfarr.app

import android.content.Context
import android.content.SharedPreferences
import coil3.ImageLoader
import coil3.disk.DiskCache
import coil3.disk.directory
import coil3.network.okhttp.OkHttpNetworkFetcherFactory
import coil3.request.crossfade
import java.io.File
import java.util.concurrent.atomic.AtomicReference
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.OkHttpClient
import org.shelfarr.app.core.AccountPublications
import org.shelfarr.app.core.ApiException
import org.shelfarr.app.core.LibraryCache
import org.shelfarr.app.core.LibraryPage
import org.shelfarr.app.core.LibraryQuery
import org.shelfarr.app.core.NetworkMonitor
import org.shelfarr.app.core.OfflineLibraryResult
import org.shelfarr.app.core.SessionState
import org.shelfarr.app.core.ConsumerApi
import org.shelfarr.app.core.Credential
import org.shelfarr.app.core.DeviceAuthorizer
import org.shelfarr.app.core.RequestingAccess
import org.shelfarr.app.core.RequestingBackend
import org.shelfarr.app.core.DownloadManager
import org.shelfarr.app.core.Publication
import org.shelfarr.app.core.ReadingStatus
import org.shelfarr.app.core.EpubCache
import org.shelfarr.app.core.FileProgressStore
import org.shelfarr.app.core.KeystoreSecureStore
import org.shelfarr.app.core.ProgressRegistry
import org.shelfarr.app.core.Session
import org.shelfarr.app.core.SessionManager
import org.shelfarr.app.core.ServerAddress
import org.shelfarr.app.core.StorageLayout
import org.shelfarr.app.core.buildHttpClient
import org.shelfarr.app.playback.AudiobookResumeSettings
import org.shelfarr.app.playback.PlaybackController
import org.shelfarr.app.reader.ReaderSettingsStore
import org.shelfarr.app.transfer.DownloadActionReceiver
import org.shelfarr.app.transfer.TransferAccount
import org.shelfarr.app.transfer.TransferNotifications
import org.shelfarr.app.transfer.TransferScheduler
import org.shelfarr.app.ui.theme.AppearanceMode
import org.shelfarr.app.update.AndroidPackageInspector
import org.shelfarr.app.update.AndroidSessionInstaller
import org.shelfarr.app.update.AppUpdater
import org.shelfarr.app.update.PlaybackGuard
import org.shelfarr.app.update.ServerDiscovery
import org.shelfarr.app.update.UpdateFetcher
import org.shelfarr.app.update.UpdateSource
import org.shelfarr.app.update.buildUpdateHttpClient

class AccountServices(
    private val live: AtomicReference<Session>,
    val api: ConsumerApi,
    val progress: ProgressRegistry,
    override val downloads: DownloadManager,
    val directory: File,
    val titles: LibraryCache,
    private val store: FileProgressStore,
    private val scope: CoroutineScope,
    val ready: Job,
    private val clock: () -> Long = System::currentTimeMillis,
) : TransferAccount {
    val session: Session get() = live.get()

    override val accountKey: String get() = session.accountKey

    fun adopt(next: Session) {
        require(next.accountKey == session.accountKey && next.server == session.server)
        live.set(next)
        scope.launch { downloads.resumeAfterSignIn() }
    }

    suspend fun close(signedOut: Boolean = false) {
        downloads.close(signedOut)
        titles.close()
        scope.cancel()
        store.close()
    }

    suspend fun libraryPage(query: LibraryQuery, cursor: String?): LibraryPage {
        val observedAt = clock()
        return api.library(session.server, query, cursor).also { titles.recordPage(query, cursor, it, observedAt) }
    }

    suspend fun publication(id: String): Publication {
        val observedAt = clock()
        return api.publication(session.server, id).also { titles.remember(it, observedAt) }
    }

    suspend fun continueReading(limit: Int): List<Publication> {
        val observedAt = clock()
        return api.continueReading(session.server, limit).also { titles.rememberAll(it, observedAt) }
    }

    suspend fun setReadingStatus(id: String, status: ReadingStatus): Publication {
        val observedAt = clock()
        return api.setReadingStatus(session.server, id, status).also { titles.remember(it, observedAt) }
    }

    suspend fun offlineLibrary(query: LibraryQuery): OfflineLibraryResult =
        titles.query(query, downloads.records.value.values.map { it.publication })

    suspend fun recall(id: String): Publication? = titles.recall(id) ?: downloads.find(id)?.publication

    fun markStarted(publication: Publication) {
        if (publication.status != ReadingStatus.UNREAD) return
        scope.launch {
            try {
                setReadingStatus(publication.id, ReadingStatus.IN_PROGRESS)
            } catch (error: ApiException) {
                Log.i("ShelfarrAccount", "Could not mark a title in progress: ${error.message}")
            }
        }
    }
}

class AppContainer(context: Context) {
    private val appContext = context.applicationContext
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    val sessions = SessionManager(KeystoreSecureStore(appContext)).apply {
        useCandidateCheck { candidate -> ConsumerApi(buildHttpClient({ candidate })).me(candidate.server) }
    }

    val httpClient: OkHttpClient = buildHttpClient(
        sessions,
        { rejected, canceled -> sessions.resolveRefusalBlocking(rejected, canceled = canceled) },
    ) { rejected -> sessions.markExpired(rejected) }
    val api = ConsumerApi(httpClient)
    val authorizer = DeviceAuthorizer(api)

    val requesting = RequestingAccess(
        object : RequestingBackend {
            override val sessions get() = this@AppContainer.sessions
            override val api get() = this@AppContainer.api
            override val authorizer get() = this@AppContainer.authorizer
            override fun apiFor(credential: Credential) = ConsumerApi(buildHttpClient({ credential }))
        },
        scope,
        CLIENT_NAME,
    )
    val epubCache = EpubCache(File(appContext.cacheDir, StorageLayout.EPUB_CACHE_DIRECTORY), httpClient)

    private val preferences: SharedPreferences = appContext.getSharedPreferences(StorageLayout.PREFERENCES, Context.MODE_PRIVATE)
    private val resumeDefaults = AudiobookResumeSettings()
    private val audiobookResumeState = MutableStateFlow(
        AudiobookResumeSettings(
            preferences.getInt(StorageLayout.KEY_AUDIOBOOK_PAUSE_REWIND, resumeDefaults.afterPauseSeconds),
            preferences.getInt(StorageLayout.KEY_AUDIOBOOK_REOPEN_REWIND, resumeDefaults.onReopenSeconds),
        ),
    )
    val audiobookResume = audiobookResumeState.asStateFlow()
    val playback = PlaybackController(
        appContext, CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate), resumeSettings = { audiobookResumeState.value },
    )
    val readerSettings = ReaderSettingsStore(preferences)

    @Volatile
    var isVisible: Boolean = false
        private set

    val network = NetworkMonitor(appContext)
    val transferNotifications = TransferNotifications(appContext).apply { ensureChannel() }
    val transfers = TransferScheduler(appContext, { isVisible }, preferences)

    private val accountState = MutableStateFlow<AccountServices?>(null)

    val transferAccounts: StateFlow<TransferAccount?> = accountState

    var askedForNotifications: Boolean
        get() = preferences.getBoolean(KEY_ASKED_NOTIFICATIONS, false)
        set(value) = preferences.edit().putBoolean(KEY_ASKED_NOTIFICATIONS, value).apply()

    private val appearanceState = MutableStateFlow(
        AppearanceMode.entries.getOrElse(preferences.getInt(KEY_APPEARANCE, 0)) { AppearanceMode.SYSTEM },
    )
    val appearance: StateFlow<AppearanceMode> = appearanceState.asStateFlow()

    val imageLoader: ImageLoader by lazy {
        ImageLoader.Builder(appContext)
            .components { add(OkHttpNetworkFetcherFactory(callFactory = { httpClient })) }
            .diskCache {
                DiskCache.Builder()
                    .directory(File(appContext.cacheDir, StorageLayout.COVER_CACHE_DIRECTORY))
                    .maxSizeBytes(128L * 1024 * 1024)
                    .build()
            }
            .crossfade(true)
            .build()
    }

    private var account: AccountServices? = null

    private var resumedUpgradeFor: String? = null

    private val autoDownloadUpdatesState = MutableStateFlow(preferences.getBoolean(StorageLayout.KEY_AUTO_DOWNLOAD_UPDATES, false))

    val autoDownloadUpdates: StateFlow<Boolean> = autoDownloadUpdatesState.asStateFlow()

    val updater: AppUpdater = buildUpdateHttpClient().let { client ->
        AppUpdater(
            builtIn = UpdateSource.parse(BuildConfig.UPDATE_FEED_URL),
            channel = BuildConfig.UPDATE_CHANNEL,
            fetcherFor = { source -> UpdateFetcher(client, source) },
            inspector = AndroidPackageInspector(appContext),
            installer = AndroidSessionInstaller(appContext),
            directory = StorageLayout.updatesDirectory(appContext),
            playback = object : PlaybackGuard {
                override val isPlaying: Boolean get() = playback.isListening
                override fun pause() = playback.pause()
            },
            scope = scope,
            beforeInstall = ::saveBeforeInstall,
            discovery = if (BuildConfig.UPDATE_FROM_SERVER) ServerDiscovery(client) else null,
            server = { updateServer(sessions.session.value) },
            autoDownload = { autoDownloadUpdatesState.value && network.isUnmetered() },
        ).also { it.start() }
    }

    init {
        scope.launch {
            sessions.session.map { updateServer(it)?.identity }.distinctUntilChanged().drop(1).collect { updater.onServerChanged() }
        }
        scope.launch {
            sessions.session.collect { state ->
                val live = sessions.signedIn
                if (live != null) adoptable(live)
                val previous = synchronized(this@AppContainer) {
                    account?.takeIf { !it.session.hasSameAccountAndToken(live) }?.also {
                        account = null
                        accountState.value = null
                    }
                }
                val expired = state is SessionState.Expired && previous != null && state.server == previous.session.server
                if (previous != null) previous.close(signedOut = expired)
                if (live == null || previous != null) playback.stop()
                if (live != null) {
                    pruneOtherAccounts(live.accountKey)
                    account(live)
                }
                if (live == null) {
                    requesting.detach()
                    resumedUpgradeFor = null
                } else if (resumedUpgradeFor != live.accountKey) {
                    resumedUpgradeFor = live.accountKey
                    requesting.resume(live)
                }
            }
        }
    }

    @Synchronized
    fun account(session: Session): AccountServices {
        account?.takeIf { it.session.hasSameAccountAndToken(session) }?.let { return it }
        adoptable(session)?.let { return it }
        val closing = account?.let { previous -> scope.launch { previous.close() } }
        val accountScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val directory = StorageLayout.accountDirectory(appContext, session.accountKey)
        val store = FileProgressStore(File(directory, StorageLayout.PROGRESS_FILE))
        val live = AtomicReference(session)
        val accountClient = buildHttpClient(
            { sessions.continuing(session)?.let { Credential(it.server, it.accessToken) } },
            { rejected, canceled -> sessions.resolveRefusalBlocking(rejected, session, canceled) },
        ) { sessions.markExpired(it) }
        val accountApi = ConsumerApi(accountClient)
        val registry = ProgressRegistry(
            store = store,
            remote = { id, update ->
                if (sessions.continuing(session) == null) throw ApiException.Unauthorized()
                accountApi.saveProgress(session.server, id, update)
            },
            scope = accountScope,
        )
        lateinit var downloads: DownloadManager
        downloads = DownloadManager(
            root = File(directory, StorageLayout.DOWNLOADS_DIRECTORY),
            client = accountClient,
            server = session.server,
            fetchPublication = { id ->
                if (sessions.continuing(session) == null) throw ApiException.Unauthorized()
                accountApi.publication(session.server, id)
            },
            scope = accountScope,
            onQueued = { transfers.request(downloads.remainingBytes) },
        )
        val titles = LibraryCache(
            file = File(directory, StorageLayout.LIBRARY_FILE),
            scope = accountScope,
            protectedIds = { downloads.records.value.keys },
            legacy = AccountPublications(directory),
        )
        val ready = accountScope.launch {
            closing?.join()
            downloads.start()
            if (!transfers.hasScheduledWork()) downloads.interruptInherited()
            downloads.resumeAfterSignIn()
        }
        return AccountServices(live, accountApi, registry, downloads, directory, titles, store, accountScope, ready)
            .also {
                account = it
                accountState.value = it
            }
    }

    fun currentAccount(): AccountServices? = sessions.signedIn?.let(::account)

    @Synchronized
    private fun adoptable(session: Session): AccountServices? {
        val existing = account ?: return null
        val live = sessions.signedIn ?: return null
        if (!live.hasSameAccountAndToken(session)) return null
        if (existing.session.accountKey != session.accountKey || existing.session.server != session.server) return null
        existing.adopt(session)
        return existing
    }

    fun setAutoDownloadUpdates(enabled: Boolean) {
        preferences.edit().putBoolean(StorageLayout.KEY_AUTO_DOWNLOAD_UPDATES, enabled).apply()
        autoDownloadUpdatesState.value = enabled
    }

    fun setAppearance(mode: AppearanceMode) {
        preferences.edit().putInt(KEY_APPEARANCE, mode.ordinal).apply()
        appearanceState.value = mode
    }

    fun setAudiobookResume(settings: AudiobookResumeSettings) {
        preferences.edit()
            .putInt(StorageLayout.KEY_AUDIOBOOK_PAUSE_REWIND, settings.afterPauseSeconds)
            .putInt(StorageLayout.KEY_AUDIOBOOK_REOPEN_REWIND, settings.onReopenSeconds)
            .apply()
        audiobookResumeState.value = settings
    }

    suspend fun cancelDownloads(accountKey: String?, ids: List<String>) {
        val current = currentAccount()
        if (current == null || current.accountKey != accountKey) {
            DownloadActionReceiver.logIgnored()
            return
        }
        ids.forEach { current.downloads.cancel(it) }
    }

    fun onForeground() {
        isVisible = true
        updater.onForeground()
        val current = currentAccount() ?: return
        scope.launch {
            current.progress.flushAll()
            current.ready.join()
            current.downloads.retryInterrupted()
            if (current.downloads.hasActiveWork) transfers.request(current.downloads.remainingBytes)
            try {
                sessions.refreshUser(current.api.me(current.session.server), current.session)
            } catch (_: ApiException) {
            }
        }
    }

    fun onBackground() {
        isVisible = false
        val listening = playback.checkpointNow()
        val current = currentAccount() ?: return
        scope.launch {
            listening?.join()
            current.progress.flushAll()
        }
    }

    private suspend fun saveBeforeInstall() {
        val listening = withContext(Dispatchers.Main.immediate) { playback.checkpointNow() }
        withTimeoutOrNull(NETWORK_GRACE_MS) {
            listening?.join()
            currentAccount()?.progress?.flushAll()
        }
    }

    fun disconnect() {
        scope.launch { forgetAccount() }
    }

    private suspend fun forgetAccount() {
        val session = sessions.signedIn
        val current = session?.let(::account)
        withTimeoutOrNull(NETWORK_GRACE_MS) {
            playback.stop()
            try {
                current?.progress?.flushAll()
                session?.let { api.revoke(it.server) }
            } catch (_: ApiException) {
            }
        }
        current?.close()
        transfers.cancel()
        transferNotifications.cancelProgress()
        sessions.clear()
        if (session != null) {
            epubCache.clear(session.accountKey)
            current?.directory?.deleteRecursively()
        }
        synchronized(this) {
            account = null
            accountState.value = null
        }
        imageLoader.memoryCache?.clear()
        imageLoader.diskCache?.clear()
    }

    private fun pruneOtherAccounts(activeAccountKey: String) {
        var removed = false
        File(appContext.filesDir, StorageLayout.ACCOUNTS_DIRECTORY).listFiles()?.forEach { child ->
            if (child.name != activeAccountKey && child.deleteRecursively()) removed = true
        }
        File(appContext.cacheDir, StorageLayout.EPUB_CACHE_DIRECTORY).listFiles()?.forEach { child ->
            if (child.name != activeAccountKey && child.deleteRecursively()) removed = true
        }
        if (removed) {
            imageLoader.memoryCache?.clear()
            imageLoader.diskCache?.clear()
        }
    }

    private companion object {
        const val KEY_APPEARANCE = StorageLayout.KEY_APPEARANCE
        const val KEY_ASKED_NOTIFICATIONS = StorageLayout.KEY_ASKED_NOTIFICATIONS
        const val NETWORK_GRACE_MS = 5_000L
        const val CLIENT_NAME = "Shelfarr Android"

        fun updateServer(state: SessionState): ServerAddress? = when (state) {
            is SessionState.SignedIn -> state.session.server
            is SessionState.Expired -> state.server
            SessionState.SignedOut -> null
        }
    }
}
