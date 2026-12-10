import Foundation

public protocol ReadAlongDownloads: Sendable {
    func record(_ publicationId: String) async -> DownloadRecord?
    func ready(_ publicationId: String) async -> DownloadRecord?
    func fileURL(_ record: DownloadRecord, assetId: String) async -> URL?
    func fileURLs(_ record: DownloadRecord) async -> [String: URL]?
    func enqueue(_ publication: Publication, format: ReaderFormat?) async
    @discardableResult
    func cancelUnfinished(_ publicationId: String, if allowed: @Sendable () -> Bool) async -> Bool
}

extension DownloadManager: ReadAlongDownloads {}

public final class ReadAlongPreparations: @unchecked Sendable {
    public enum StorageProblem: Equatable, Sendable {
        case unreadable
        case unwritable
    }

    public struct Ticket: Hashable, Sendable {
        public let publicationId: String
        fileprivate let epoch: UInt64
        fileprivate let key: String
    }

    public struct Cleanup: Sendable {
        public let publicationId: String
        fileprivate let epoch: UInt64
        fileprivate let request: Int
        fileprivate let released: [String]
    }

    public enum Outcome: Equatable, Sendable {
        case stale
        case onDevice
        case waitingForBook
        case downloadingAudiobook
        case audiobookMissing
        case failed(ReadAlongLibrary.Failure)
    }

    public typealias Fetched = (data: Data, manifest: ReadAlongManifest)

    private struct Running {
        let ticket: Ticket
        var task: Task<Void, Never>?
    }

    private struct Companion {
        var owned = false
        var claimants: Set<String> = []
        var intents: Set<UUID> = []
        var isNeeded: Bool { !claimants.isEmpty || !intents.isEmpty }
    }

    private struct StoredCompanion: Codable, Equatable {
        var owned: Bool
        var books: [String]
    }

    private struct StoredState: Codable {
        var version: Int
        var companions: [String: StoredCompanion]
    }

    private static let storageVersion = 1

    private struct Intent {
        let ticket: Ticket
        let audiobookId: String
        let token: UUID
        let requests: Int
    }

    private let lock = NSLock()
    private var ended = false
    private var serial: UInt64 = 0
    private var epochs: [String: UInt64] = [:]
    private var running: [String: Running] = [:]
    private var companions: [String: Companion] = [:]
    private var requests: [String: Int] = [:]
    private var wanted: Set<String> = []
    private let storage: URL?
    private var problem: StorageProblem?
    private let writeLock = NSLock()
    private var queuedWrite: UInt64 = 0
    private var writtenVersion: UInt64 = 0

    public init(storage: URL? = nil) {
        self.storage = storage
        guard let storage, FileManager.default.fileExists(atPath: storage.path) else { return }
        if let data = try? Data(contentsOf: storage),
           let state = try? JSONDecoder().decode(StoredState.self, from: data),
           state.version == Self.storageVersion,
           state.companions.allSatisfy({ !$0.key.isEmpty && !$0.value.books.contains(where: \.isEmpty) }) {
            companions = state.companions.mapValues { Companion(owned: $0.owned, claimants: Set($0.books)) }
        } else {
            let aside = storage.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: aside)
            if (try? FileManager.default.moveItem(at: storage, to: aside)) == nil { try? FileManager.default.removeItem(at: storage) }
            problem = .unreadable
        }
    }

    public var storageProblem: StorageProblem? { lock.withLock { problem } }

    private func update<T>(_ body: () -> T) -> T {
        let (result, pending): (T, (StoredState, UInt64)?) = lock.withLock {
            let before = durable()
            let result = body()
            let after = durable()
            guard storage != nil, !ended, after != before else { return (result, nil) }
            queuedWrite += 1
            return (result, (StoredState(version: Self.storageVersion, companions: after), queuedWrite))
        }
        if let pending { write(pending.0, version: pending.1) }
        return result
    }

    private func durable() -> [String: StoredCompanion] {
        companions.compactMapValues { companion in
            companion.owned || !companion.claimants.isEmpty ? StoredCompanion(owned: companion.owned, books: companion.claimants.sorted()) : nil
        }
    }

    private func write(_ state: StoredState, version: UInt64) {
        writeLock.withLock {
            guard let storage, !lock.withLock({ ended }), version > writtenVersion else { return }
            writtenVersion = version
            do {
                try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(state).write(to: storage, options: .atomic)
                lock.withLock { if problem == .unwritable { problem = nil } }
            } catch {
                try? FileManager.default.removeItem(at: storage)
                lock.withLock { problem = .unwritable }
            }
        }
    }

    public func isCurrent(_ ticket: Ticket) -> Bool {
        lock.withLock { current(ticket) }
    }

    private func current(_ ticket: Ticket) -> Bool {
        !ended && (epochs[ticket.publicationId] ?? 0) == ticket.epoch
    }

    public var isEnded: Bool { lock.withLock { ended } }

    public func isPreparing(_ publicationId: String) -> Bool {
        lock.withLock { running[publicationId] != nil }
    }

    public func snapshot(_ publicationId: String) -> Ticket? {
        lock.withLock { ended ? nil : Ticket(publicationId: publicationId, epoch: epochs[publicationId] ?? 0, key: "") }
    }

    @discardableResult
    public func launch(_ publicationId: String, key: String, _ work: @escaping @Sendable (Ticket) async -> Void) -> Task<Void, Never>? {
        let (ticket, kept, superseded): (Ticket?, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
            guard !ended else { return (nil, nil, nil) }
            var superseded: Task<Void, Never>?
            if let existing = running[publicationId] {
                if existing.ticket.key == key { return (nil, existing.task, nil) }
                superseded = existing.task
            }
            bump(publicationId)
            let ticket = Ticket(publicationId: publicationId, epoch: epochs[publicationId] ?? 0, key: key)
            running[publicationId] = Running(ticket: ticket)
            return (ticket, nil, superseded)
        }
        superseded?.cancel()
        guard let ticket else { return kept }
        let task = Task {
            await work(ticket)
            self.finish(ticket)
        }
        let owned: Bool = lock.withLock {
            guard running[publicationId]?.ticket == ticket else { return false }
            running[publicationId]?.task = task
            return true
        }
        if !owned { task.cancel() }
        return task
    }

    private func finish(_ ticket: Ticket) {
        lock.withLock {
            if running[ticket.publicationId]?.ticket == ticket { running[ticket.publicationId] = nil }
        }
    }

    private func bump(_ publicationId: String) {
        serial += 1
        epochs[publicationId] = serial
    }

    @discardableResult
    public func invalidate(_ publicationId: String) -> Cleanup {
        let (task, cleanup): (Task<Void, Never>?, Cleanup) = update {
            bump(publicationId)
            let task = running.removeValue(forKey: publicationId)?.task
            let released = unclaim(publicationId, except: nil)
            return (task, Cleanup(publicationId: publicationId, epoch: epochs[publicationId] ?? 0,
                                  request: requests[publicationId] ?? 0, released: released))
        }
        task?.cancel()
        return cleanup
    }

    public func interruptedCleanup(_ publicationId: String) -> Cleanup? {
        lock.withLock {
            guard !ended, epochs[publicationId] == nil, requests[publicationId] == nil,
                  running[publicationId] == nil else { return nil }
            return Cleanup(publicationId: publicationId, epoch: 0, request: 0, released: [])
        }
    }

    public func end() {
        let tasks: [Task<Void, Never>] = lock.withLock {
            ended = true
            let tasks = running.values.compactMap(\.task)
            running.removeAll()
            companions.removeAll()
            return tasks
        }
        writeLock.withLock {}
        tasks.forEach { $0.cancel() }
    }

    public func userRequested(_ publicationId: String) {
        update {
            requests[publicationId, default: 0] += 1
            wanted.insert(publicationId)
            companions[publicationId]?.owned = false
        }
    }

    public func userStopped(_ publicationId: String) {
        update {
            requests[publicationId, default: 0] += 1
            wanted.remove(publicationId)
            companions[publicationId]?.owned = false
        }
    }

    public func releasable(_ audiobookId: String) -> Bool {
        lock.withLock { !ended && !wanted.contains(audiobookId) && companions[audiobookId]?.isNeeded != true }
    }

    private func unclaim(_ publicationId: String, except: String?) -> [String] {
        var released: [String] = []
        for (audiobookId, var companion) in companions where audiobookId != except && companion.claimants.contains(publicationId) {
            companion.claimants.remove(publicationId)
            if companion.isNeeded {
                companions[audiobookId] = companion
            } else if companion.owned && !wanted.contains(audiobookId) {
                companions[audiobookId] = companion
                released.append(audiobookId)
            } else {
                companions[audiobookId] = nil
            }
        }
        return released.sorted()
    }

    private func reserve(_ intent: Intent, created: Bool) -> Bool {
        update {
            guard current(intent.ticket) else { return false }
            let audiobookId = intent.audiobookId
            var companion = companions[audiobookId] ?? Companion()
            if created, (requests[audiobookId] ?? 0) == intent.requests, !wanted.contains(audiobookId) {
                companion.owned = true
            }
            companion.claimants.insert(intent.ticket.publicationId)
            companions[audiobookId] = companion
            return true
        }
    }

    private func intend(_ ticket: Ticket, _ audiobookId: String) -> Intent? {
        lock.withLock {
            guard current(ticket) else { return nil }
            let token = UUID()
            companions[audiobookId, default: Companion()].intents.insert(token)
            return Intent(ticket: ticket, audiobookId: audiobookId, token: token, requests: requests[audiobookId] ?? 0)
        }
    }

    private func settle(_ intent: Intent, queued: Bool) -> [String] {
        update {
            let audiobookId = intent.audiobookId
            var companion = companions[audiobookId] ?? Companion()
            companion.intents.remove(intent.token)
            if queued, current(intent.ticket) {
                companions[audiobookId] = companion
                return unclaim(intent.ticket.publicationId, except: audiobookId)
            }
            if companion.isNeeded {
                companions[audiobookId] = companion
                return []
            }
            if companion.owned, !wanted.contains(audiobookId), !ended {
                companions[audiobookId] = companion
                return [audiobookId]
            }
            companions[audiobookId] = nil
            return []
        }
    }

    private func released(_ audiobookId: String) {
        update {
            if let companion = companions[audiobookId], !companion.isNeeded { companions[audiobookId] = nil }
        }
    }

    public func resumeReleases(downloads: ReadAlongDownloads) async {
        let pending: [String] = lock.withLock {
            companions.filter { $0.value.owned && !$0.value.isNeeded && !wanted.contains($0.key) }.keys.sorted()
        }
        await release(pending, downloads)
    }

    public func store(
        _ ticket: Ticket,
        library: ReadAlongLibrary,
        downloads: ReadAlongDownloads?,
        fetchManifest: @Sendable () async throws -> Fetched,
        fetchAudiobook: @Sendable (String) async throws -> Publication
    ) async throws -> ReadAlongLibrary.Stored? {
        let valid: @Sendable () -> Bool = { [self] in isCurrent(ticket) }
        guard valid() else { return nil }
        let fetched = try await fetchManifest()
        guard valid(),
              let stored = try await library.save(manifestData: fetched.data, manifest: fetched.manifest, publicationId: ticket.publicationId, while: valid)
        else { return nil }
        if fetched.manifest.source == .imported, let audiobookId = fetched.manifest.audiobookPublicationId, let downloads {
            try await queueCompanion(audiobookId, for: fetched.manifest, ticket: ticket, downloads: downloads, fetchAudiobook: fetchAudiobook)
        }
        return valid() ? stored : nil
    }

    private func queueCompanion(
        _ audiobookId: String,
        for manifest: ReadAlongManifest,
        ticket: Ticket,
        downloads: ReadAlongDownloads,
        fetchAudiobook: @Sendable (String) async throws -> Publication
    ) async throws {
        guard let intent = intend(ticket, audiobookId) else { return }
        var queued = false
        do {
            let existing = await downloads.ready(audiobookId)
            let covers = existing.map { record in manifest.audio.allSatisfy { record.pinnedAssetIds.contains($0.assetId ?? "") } } ?? false
            if !covers, isCurrent(ticket) {
                let audiobook = try await fetchAudiobook(audiobookId)
                if isCurrent(ticket) {
                    let before = await downloads.record(audiobookId)
                    if reserve(intent, created: before == nil || before?.state == .cancelled) {
                        await downloads.enqueue(audiobook, format: nil)
                        queued = true
                    }
                }
            }
        } catch {
            await release(settle(intent, queued: false), downloads)
            throw error
        }
        await release(settle(intent, queued: queued), downloads)
    }

    private func release(_ audiobookIds: [String], _ downloads: ReadAlongDownloads) async {
        for audiobookId in audiobookIds {
            await downloads.cancelUnfinished(audiobookId, if: { [self] in releasable(audiobookId) })
            released(audiobookId)
        }
    }

    public func complete(
        _ ticket: Ticket,
        stored: ReadAlongLibrary.Stored,
        library: ReadAlongLibrary,
        downloads: ReadAlongDownloads?,
        willCopyAudio: @Sendable () async -> Void = {}
    ) async -> Outcome {
        let valid: @Sendable () -> Bool = { [self] in isCurrent(ticket) }
        guard valid() else { return .stale }
        guard let downloads, let record = await downloads.ready(ticket.publicationId),
              let epub = await downloads.fileURL(record, assetId: stored.manifest.ebookAssetId)
        else { return valid() ? .waitingForBook : .stale }
        guard valid() else { return .stale }
        switch stored.manifest.source {
        case .mediaOverlay:
            if stored.overlayAudio == nil { await willCopyAudio() }
            do {
                guard try await library.prepareAudio(stored, epub: epub, while: valid) != nil else { return .stale }
                return valid() ? .onDevice : .stale
            } catch let failure as ReadAlongLibrary.Failure {
                return valid() ? .failed(failure) : .stale
            } catch {
                return valid() ? .failed(.storage) : .stale
            }
        case .imported:
            var files: [String: URL]?
            if let audiobookId = stored.manifest.audiobookPublicationId, let audiobook = await downloads.ready(audiobookId) {
                files = await downloads.fileURLs(audiobook)
            }
            guard valid() else { return .stale }
            if case .ready = ReadAlongLibrary.readiness(stored, audiobookFiles: files) {
                let promoted = (try? await library.promote(stored, while: valid)) ?? true
                return promoted && valid() ? .onDevice : .stale
            }
            if let audiobookId = stored.manifest.audiobookPublicationId, let audiobook = await downloads.record(audiobookId), audiobook.isActive {
                return valid() ? .downloadingAudiobook : .stale
            }
            return valid() ? .audiobookMissing : .stale
        }
    }

    @discardableResult
    public func stopped(_ publicationId: String, removing: Bool, library: ReadAlongLibrary, downloads: ReadAlongDownloads?) -> Task<Void, Never> {
        let cleanup = invalidate(publicationId)
        return Task {
            await self.cleanUp(cleanup, removing: removing, library: library, downloads: downloads)
        }
    }

    public func cleanUp(_ cleanup: Cleanup, removing: Bool, library: ReadAlongLibrary, downloads: ReadAlongDownloads?) async {
        let unchanged: @Sendable () -> Bool = { [self] in
            lock.withLock {
                !ended && (epochs[cleanup.publicationId] ?? 0) == cleanup.epoch
                    && (requests[cleanup.publicationId] ?? 0) == cleanup.request
            }
        }
        if removing {
            await library.remove(cleanup.publicationId, while: unchanged)
        } else {
            await library.discardPending(cleanup.publicationId, while: unchanged)
        }
        if let downloads { await release(cleanup.released, downloads) }
    }
}
