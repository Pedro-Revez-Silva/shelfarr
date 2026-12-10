import Foundation
import ShelfarrCore
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var state: SessionState
    @Published var appearance: AppearanceMode {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceKey) }
    }

    @Published var libraryGeneration = 0

    let sessions: SessionManager
    let transport: URLSessionTransport
    let api: ConsumerAPI
    let epubCache: EpubCache
    let playback = PlaybackEngine()
    let readerSettings = ReaderSettingsStore()
    let pageLayouts = PageLayoutStore()
    let downloads = DownloadsModel()
    let transferRouter: TransferRouter
    let backgroundDownloads: BackgroundDownloadSession
    let foregroundDownloads: InProcessDownloadExecutor

    private var registry: ProgressRegistry?
    private var registrySession: Session?
    private var downloadManager: DownloadManager?
    private var downloadSession: Session?
    private var libraryCaches: [String: LibraryCache] = [:]

    private static let appearanceKey = "appearance"

    private init() {
        #if DEBUG
        let store: SecretStore = UITestFixture.secretStore() ?? KeychainStore()
        #else
        let store: SecretStore = KeychainStore()
        #endif
        let sessions = SessionManager(store: store)
        let transport = URLSessionTransport(credential: { sessions.credential() })
        let api = ConsumerAPI(
            transport: transport,
            credential: { sessions.credential() },
            onRejected: { sessions.markExpired($0) },
            resolveRefusal: { await sessions.resolveRefusal(of: $0) }
        )
        self.sessions = sessions
        self.transport = transport
        self.api = api
        state = sessions.state
        let router = TransferRouter()
        transferRouter = router
        backgroundDownloads = BackgroundDownloadSession(router: router)
        foregroundDownloads = InProcessDownloadExecutor(
            transport: transport,
            router: router,
            scratch: FileManager.default.temporaryDirectory.appendingPathComponent("downloads", isDirectory: true)
        )
        appearance = AppearanceMode(rawValue: UserDefaults.standard.integer(forKey: Self.appearanceKey)) ?? .system

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        epubCache = EpubCache(
            root: caches.appendingPathComponent("epub", isDirectory: true),
            transport: transport,
            authorize: { api.authorized($0) }
        )

        sessions.onChange = { [weak self] _ in
            Task { @MainActor in self?.apply() }
        }
        sessions.useCandidateCheck { credential in
            try await ConsumerAPI(transport: transport, credential: { credential }).me(server: credential.server)
        }
        if sessions.signedIn != nil { _ = downloadsForSession() }
        backgroundDownloads.activate()
        if let session = sessions.signedIn, sessions.hasPendingHandover(for: session) {
            _ = requesting
        }
    }

    lazy var readAlong = ReadAlongService(app: self)

    lazy var requesting: RequestingAccess = {
        let transport = self.transport
        let access = RequestingAccess(
            backend: RequestingBackend(
                sessions: sessions,
                api: api,
                apiFor: { credential in ConsumerAPI(transport: transport, credential: { credential }) }
            ),
            clientName: "Shelfarr iOS"
        )
        if let session = sessions.signedIn { access.resume(session) }
        return access
    }()

    private var applyGeneration = 0

    private func apply() {
        let newState = sessions.state
        let changed = state != newState
        let previousState = state
        state = newState
        guard changed else { return }
        if case let .signedIn(before) = previousState, case .signedIn = newState, sessions.continuing(before) != nil {
            return
        }
        applyGeneration += 1
        let generation = applyGeneration
        readAlong.endPreparations()
        if sessions.signedIn == nil { requesting.detach() }
        if let live = sessions.signedIn { pruneOtherAccounts(keeping: live.accountKey) }
        CoverLoader.clearCache()
        let previous = registry
        registry = nil
        registrySession = nil
        let previousDownloads = downloadManager
        downloadManager = nil
        downloadSession = nil
        Task {
            await playback.stop()
            await readAlong.close()
            await previous?.stopAll()
            await previousDownloads?.close()
            guard applyGeneration == generation else { return }
            if downloadManager == nil { await downloads.attach(nil) }
            if sessions.signedIn != nil { _ = downloadsForSession() }
        }
    }

    private func pruneOtherAccounts(keeping activeAccountKey: String) {
        let accountsRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("accounts", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(at: accountsRoot, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent != activeAccountKey {
                let key = entry.lastPathComponent
                pageLayouts.forget(accountKey: key)
                Task {
                    await epubCache.clear(accountKey: key)
                    await libraryCaches.removeValue(forKey: key)?.close()
                }
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    var session: Session? {
        sessions.signedIn
    }

    func isCurrent(_ session: Session?) -> Bool {
        session.flatMap(sessions.continuing) != nil
    }

    func accountFolder(_ session: Session) -> URL {
        accountDirectory(session)
    }

    private func accountDirectory(_ session: Session) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("accounts/\(session.accountKey)", isDirectory: true)
    }

    func api(for session: Session) -> ConsumerAPI {
        SignInBinding(session: session, sessions: sessions).api(transport: transport)
    }

    func followingHandover<T>(_ session: Session, _ work: () async throws -> T) async throws -> T {
        let sent = sessions.continuing(session)
        do {
            return try await work()
        } catch APIError.unauthorized {
            guard let sent else { throw APIError.unauthorized }
            switch await sessions.resolveRefusal(of: Credential(server: sent.server, accessToken: sent.accessToken), signIn: session) {
            case .replay: return try await work()
            case .unconfirmed: throw APIError.offline(certificate: false)
            case .ended:
                sessions.markExpired(Credential(server: sent.server, accessToken: sent.accessToken))
                throw APIError.unauthorized
            }
        }
    }

    func publications(for session: Session) -> AccountPublications {
        AccountPublications(
            directory: accountDirectory(session).appendingPathComponent("publications", isDirectory: true),
            cache: libraryCache(for: session)
        )
    }

    func libraryCache(for session: Session) -> LibraryCache {
        if let cache = libraryCaches[session.accountKey] { return cache }
        let directory = accountDirectory(session)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = LibraryCache(file: directory.appendingPathComponent("library-cache.json"))
        libraryCaches[session.accountKey] = cache
        return cache
    }

    func remember(_ publication: ShelfarrCore.Publication, for session: Session) {
        let cache = libraryCache(for: session)
        let seen = Date()
        Task { await cache.record([publication], seenAt: seen) }
    }

    func progressRegistry() -> ProgressRegistry? {
        guard let session else { return nil }
        if let registrySession, isCurrent(registrySession), let registry { return registry }
        if let previous = registry { Task { await previous.stopAll() } }
        let store = FileProgressStore(file: accountDirectory(session).appendingPathComponent("progress.json"))
        let created = ProgressRegistry(store: store, remote: SessionProgressRemote.bind(
            session: session, sessions: sessions, transport: transport
        ))
        registry = created
        registrySession = session
        return created
    }

    func downloadsForSession() -> DownloadManager? {
        guard let session else { return nil }
        if let downloadSession, isCurrent(downloadSession), let downloadManager { return downloadManager }
        let previous = downloadManager
        let binding = SignInBinding(session: session, sessions: sessions)
        let api = binding.api(transport: transport)
        let root = accountDirectory(session).appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        let manager = DownloadManager(
            root: root,
            account: session.accountKey,
            currentCredential: { binding.credentialTag },
            transport: transport,
            executors: DownloadExecutors(
                foreground: foregroundDownloads,
                background: backgroundDownloads,
                mintGrant: { publicationId, assetId in
                    guard binding.isLive else { throw CancellationError() }
                    return try await api.transferGrant(server: session.server, publicationId: publicationId, assetId: assetId)
                }
            ),
            router: transferRouter,
            server: session.server,
            authorize: { api.authorized($0) },
            fetchPublication: { id in
                guard binding.isLive else { throw APIError.unauthorized }
                return try await api.publication(server: session.server, id: id)
            },
            usableSpace: {
                let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                return values?.volumeAvailableCapacityForImportantUsage
            },
            onUnauthorized: { binding.refused($0) },
            resolveRefusal: { await binding.resolveRefusal($0) }
        )
        manager.connect()
        downloadManager = manager
        downloadSession = session
        let model = downloads
        let readAlong = self.readAlong
        model.onRecords = { [weak readAlong] in readAlong?.reconcile($0) }
        model.onEnqueue = { [weak readAlong] in readAlong?.downloadRequested($0, format: $1) }
        model.onCancel = { [weak readAlong] in readAlong?.downloadCancelled($0) }
        model.onRemove = { [weak readAlong] in readAlong?.downloadRemoved($0) }
        Task {
            await previous?.close()
            await manager.start()
            await model.attach(manager)
        }
        return manager
    }

    func markStarted(_ publication: ShelfarrCore.Publication) {
        guard publication.status == .unread, let session else { return }
        let api = self.api(for: session)
        Task { _ = try? await api.setReadingStatus(server: session.server, publicationId: publication.id, status: .inProgress) }
    }

    func onForeground() {
        guard let session, let registry = progressRegistry() else { return }
        let api = self.api(for: session)
        let manager = downloadsForSession()
        Task {
            await manager?.retryInterrupted()
            await registry.flushAll()
            _ = try? await api.me(server: session.server)
        }
    }

    func onBackground() {
        playback.checkpointNow()
        guard let registry = progressRegistry() else { return }
        Task { await registry.flushAll() }
    }

    func disconnect() async {
        guard let session else {
            sessions.clear()
            CoverLoader.clearCache()
            return
        }
        readAlong.endPreparations()
        await playback.stop(flush: false)
        let registry = progressRegistry()
        let api = self.api(for: session)
        let network = Task {
            await registry?.flushAll()
            try? await api.revoke(server: session.server)
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            network.cancel()
        }
        await network.value
        timeout.cancel()

        await registry?.stopAll()
        self.registry = nil
        registrySession = nil
        await downloadManager?.close()
        downloadManager = nil
        downloadSession = nil
        await downloads.attach(nil)
        await readAlong.close()
        sessions.clear()
        await epubCache.clear(accountKey: session.accountKey)
        pageLayouts.forget(accountKey: session.accountKey)
        await libraryCaches.removeValue(forKey: session.accountKey)?.close()
        try? FileManager.default.removeItem(at: accountDirectory(session))
        CoverLoader.clearCache()
    }
}

@MainActor
final class DownloadsModel: ObservableObject {
    @Published private(set) var records: [String: DownloadRecord] = [:] {
        didSet { onRecords?(records) }
    }
    private(set) var manager: DownloadManager?
    private var observation: UUID?
    var onRecords: (@MainActor ([String: DownloadRecord]) -> Void)?
    var onEnqueue: (@MainActor (ShelfarrCore.Publication, ReaderFormat?) -> Void)?
    var onCancel: (@MainActor (String) -> Void)?
    var onRemove: (@MainActor (String) -> Void)?

    func attach(_ manager: DownloadManager?) async {
        if let previous = self.manager, let observation { await previous.stopObserving(observation) }
        self.manager = manager
        observation = nil
        records = [:]
        guard let manager else { return }
        observation = await manager.observe { [weak self] records in
            Task { @MainActor in
                guard let self, self.manager === manager else { return }
                self.records = records
            }
        }
    }

    var ready: [ShelfarrCore.Publication] {
        records.values.filter(\.isReady).sorted { $0.updatedAt > $1.updatedAt }.map(\.publication)
    }

    func enqueue(_ publication: ShelfarrCore.Publication, format: ReaderFormat? = nil) {
        guard let manager else { return }
        Task { await manager.enqueue(publication, format: format) }
        onEnqueue?(publication, format ?? records[publication.id]?.readerFormat)
    }

    func cancel(_ id: String) {
        guard let manager else { return }
        onCancel?(id)
        Task { await manager.cancel(id) }
    }

    func remove(_ id: String) {
        guard let manager else { return }
        onRemove?(id)
        Task { await manager.remove(id) }
    }

    func retry(_ id: String) {
        guard let manager else { return }
        Task { await manager.retry(id) }
        if let record = records[id] { onEnqueue?(record.publication, record.readerFormat) }
    }
}
