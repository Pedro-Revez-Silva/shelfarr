import Foundation

public struct SavedPosition: Codable, Equatable, Sendable {
    public let assetId: String
    public let locator: JSONValue?
    public let positionSeconds: Double?

    public init(assetId: String, locator: JSONValue? = nil, positionSeconds: Double? = nil) {
        self.assetId = assetId
        self.locator = locator
        self.positionSeconds = positionSeconds
    }

    public init(_ progress: ReadingProgress) {
        self.init(assetId: progress.assetId, locator: progress.locator, positionSeconds: progress.positionSeconds)
    }
}

public struct PendingMutation: Codable, Equatable, Sendable {
    public let position: SavedPosition
    public let expectedVersion: Int
    public let mutationId: String
    public let observedAt: Int64?
    public let resolveConflict: Bool

    public init(position: SavedPosition, expectedVersion: Int, mutationId: String, observedAt: Int64? = nil, resolveConflict: Bool = false) {
        self.position = position
        self.expectedVersion = expectedVersion
        self.mutationId = mutationId
        self.observedAt = observedAt
        self.resolveConflict = resolveConflict
    }

    enum CodingKeys: String, CodingKey {
        case position, expectedVersion, mutationId, observedAt, resolveConflict
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        position = try container.decode(SavedPosition.self, forKey: .position)
        expectedVersion = try container.decode(Int.self, forKey: .expectedVersion)
        mutationId = try container.decode(String.self, forKey: .mutationId)
        observedAt = try container.decodeIfPresent(Int64.self, forKey: .observedAt)
        resolveConflict = try container.decodeIfPresent(Bool.self, forKey: .resolveConflict) ?? false
    }

    public var update: ProgressUpdate {
        ProgressUpdate(
            assetId: position.assetId,
            locator: position.locator,
            positionSeconds: position.positionSeconds,
            expectedVersion: expectedVersion,
            clientMutationId: mutationId,
            observedAt: observedAt.map(ActivityTime.format),
            resolveConflict: resolveConflict ? true : nil
        )
    }
}

public struct LocalProgress: Codable, Equatable, Sendable {
    public var publicationId: String
    public var position: SavedPosition?
    public var baseVersion: Int
    public var dirty: Bool
    public var pending: PendingMutation?
    public var conflict: ReadingProgress?
    public var touched: Bool
    public var observedAt: Int64?
    public var assetIds: [String]?
    public var rejected: Bool

    public init(publicationId: String, position: SavedPosition? = nil, baseVersion: Int = 0, dirty: Bool = false, pending: PendingMutation? = nil, conflict: ReadingProgress? = nil, touched: Bool = false, observedAt: Int64? = nil, assetIds: [String]? = nil, rejected: Bool = false) {
        self.publicationId = publicationId
        self.position = position
        self.baseVersion = baseVersion
        self.dirty = dirty
        self.pending = pending
        self.conflict = conflict
        self.touched = touched
        self.observedAt = observedAt
        self.assetIds = assetIds
        self.rejected = rejected
    }

    enum CodingKeys: String, CodingKey {
        case publicationId, position, baseVersion, dirty, pending, conflict, touched, observedAt, assetIds, rejected
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        publicationId = try container.decode(String.self, forKey: .publicationId)
        position = try container.decodeIfPresent(SavedPosition.self, forKey: .position)
        baseVersion = try container.decodeIfPresent(Int.self, forKey: .baseVersion) ?? 0
        dirty = try container.decodeIfPresent(Bool.self, forKey: .dirty) ?? false
        pending = try container.decodeIfPresent(PendingMutation.self, forKey: .pending)
        conflict = try container.decodeIfPresent(ReadingProgress.self, forKey: .conflict)
        touched = try container.decodeIfPresent(Bool.self, forKey: .touched) ?? false
        observedAt = try container.decodeIfPresent(Int64.self, forKey: .observedAt)
        assetIds = try container.decodeIfPresent([String].self, forKey: .assetIds)
        rejected = try container.decodeIfPresent(Bool.self, forKey: .rejected) ?? false
    }

    public var hasUnsyncedChanges: Bool { dirty || pending != nil }

    public var isSendable: Bool { hasUnsyncedChanges && conflict == nil && !rejected }
}

public enum ProgressStoreError: Error, Equatable, Sendable {
    case unreadable
    case unwritable
}

public protocol ProgressStore: Sendable {
    func get(_ publicationId: String) async throws -> LocalProgress?
    func put(_ record: LocalProgress) async throws
    func unsynced() async throws -> [LocalProgress]
}

public actor FileProgressStore: ProgressStore {
    private let file: URL
    private var records: [String: LocalProgress]?

    public init(file: URL) {
        self.file = file
    }

    private func loaded() throws -> [String: LocalProgress] {
        if let records { return records }
        guard FileManager.default.fileExists(atPath: file.path) else {
            records = [:]
            return [:]
        }
        guard let data = try? Data(contentsOf: file) else { throw ProgressStoreError.unreadable }
        if let parsed = try? JSONDecoder().decode([String: LocalProgress].self, from: data) {
            records = parsed
            return parsed
        }
        setAside()
        records = [:]
        return [:]
    }

    private func setAside() {
        let damaged = file.appendingPathExtension("damaged")
        try? FileManager.default.removeItem(at: damaged)
        try? FileManager.default.moveItem(at: file, to: damaged)
    }

    public func get(_ publicationId: String) throws -> LocalProgress? { try loaded()[publicationId] }

    public func put(_ record: LocalProgress) throws {
        var all = try loaded()
        all[record.publicationId] = record
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: file, options: .atomic)
        } catch {
            throw ProgressStoreError.unwritable
        }
        records = all
    }

    public func unsynced() throws -> [LocalProgress] {
        try loaded().values.filter(\.isSendable)
    }
}

public enum ResumeDecision: Equatable, Sendable {
    case beginning
    case resume(SavedPosition, baseVersion: Int, observedAt: Int64?)
    case choose(local: SavedPosition, server: ReadingProgress)
    case editionChanged(staleVersion: Int)

    public static func decide(publication: Publication, server: ReadingProgress?, local: LocalProgress?, offline: Bool = false, now: Int64 = ActivityTime.now()) -> ResumeDecision {
        let assets = Set(publication.playableAssets.map(\.id))
        let serverVersion = server?.version ?? 0
        let usableServer = server.flatMap { $0.version > 0 && $0.isUsable && assets.contains($0.assetId) ? $0 : nil }
        let serverTime = server?.observedAtMillis

        let acknowledged = local?.pending.map { $0.mutationId == server?.clientMutationId } ?? false
        let localBase = acknowledged ? serverVersion : local?.baseVersion ?? 0
        let unsynced = local.map { $0.dirty || ($0.pending != nil && !acknowledged) } ?? false

        if let local, unsynced || offline, let position = local.position, assets.contains(position.assetId) {
            guard !offline, let usableServer, serverVersion > localBase else {
                return .resume(position, baseVersion: max(localBase, serverVersion), observedAt: local.observedAt)
            }
            if position == SavedPosition(usableServer) {
                return .resume(position, baseVersion: serverVersion, observedAt: local.observedAt ?? serverTime)
            }
            if local.rejected { return .choose(local: position, server: usableServer) }
            return byActivityTime(position, local.observedAt, usableServer, now: now)
        }

        if let usableServer { return .resume(SavedPosition(usableServer), baseVersion: serverVersion, observedAt: serverTime) }
        if serverVersion > 0 { return .editionChanged(staleVersion: serverVersion) }
        return .beginning
    }

    private static func byActivityTime(_ local: SavedPosition, _ localTime: Int64?, _ server: ReadingProgress, now: Int64) -> ResumeDecision {
        let mine = localTime.flatMap { ActivityTime.isPlausible($0, now: now) ? $0 : nil }
        let theirs = server.observedAtMillis.flatMap { ActivityTime.isPlausible($0, now: now) ? $0 : nil }
        guard let mine, let theirs, mine != theirs else { return .choose(local: local, server: server) }
        if mine > theirs { return .resume(local, baseVersion: server.version, observedAt: mine) }
        return .resume(SavedPosition(server), baseVersion: server.version, observedAt: theirs)
    }
}

public enum SyncStatus: Equatable, Sendable {
    case idle
    case pending
    case saved
    case waitingForServer
    case conflict(local: SavedPosition?, server: ReadingProgress)
    case needsSignIn
    case rejected
    case storageFailed
}

public struct SyncTiming: Sendable {
    public var debounce: Duration = .seconds(5)
    public var maxWait: Duration = .seconds(20)
    public var firstRetry: Duration = .seconds(5)
    public var maxRetry: Duration = .seconds(300)
    public var maxRetries = 8
    public var maxRebases = 4

    public init() {}
}

public actor ProgressSync {
    public typealias Remote = @Sendable (String, ProgressUpdate) async throws -> ReadingProgress

    public nonisolated let publicationId: String
    private let store: ProgressStore
    private let remote: Remote
    private let timing: SyncTiming
    private let clock: ContinuousClock
    private let now: @Sendable () -> Int64
    private let newMutationId: @Sendable () -> String

    private var record: LocalProgress?
    private var dirtySince: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    private var retries = 0
    private var sending = false
    private var sendAgain = false
    private var stopped = false
    private var storageFailed = false
    private var reported: SavedPosition?
    private var requestTask: Task<ReadingProgress, Error>?
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [UUID: @Sendable (SyncStatus) -> Void] = [:]
    private var underlying: SyncStatus = .idle

    public private(set) var status: SyncStatus = .idle {
        didSet { observers.values.forEach { $0(status) } }
    }

    public init(
        publicationId: String,
        store: ProgressStore,
        remote: @escaping Remote,
        timing: SyncTiming = SyncTiming(),
        now: @escaping @Sendable () -> Int64 = { ActivityTime.now() },
        newMutationId: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        initiallyStopped: Bool = false
    ) {
        self.publicationId = publicationId
        self.store = store
        self.remote = remote
        self.timing = timing
        clock = ContinuousClock()
        self.now = now
        self.newMutationId = newMutationId
        stopped = initiallyStopped
    }

    @discardableResult
    public func observe(_ observer: @escaping @Sendable (SyncStatus) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        observer(status)
        return id
    }

    public func stopObserving(_ id: UUID) { observers[id] = nil }

    private func current() async -> LocalProgress {
        if let record { return record }
        var loaded: LocalProgress?
        var failed = false
        do {
            loaded = try await store.get(publicationId)
        } catch {
            failed = true
        }
        if let record { return record }
        let value = loaded ?? LocalProgress(publicationId: publicationId)
        record = value
        if failed { storageFailed = true }
        if let conflict = value.conflict {
            publish(.conflict(local: value.position, server: conflict))
        } else if failed {
            publish(underlying)
        }
        return value
    }

    private func save(_ updated: LocalProgress) async {
        guard !stopped else { return }
        record = updated
        do {
            try await store.put(updated)
            if storageFailed {
                storageFailed = false
                publish(underlying)
            }
        } catch {
            storageFailed = true
            publish(underlying)
        }
    }

    private func publish(_ value: SyncStatus) {
        underlying = value
        if case .conflict = value {
            status = value
        } else {
            status = storageFailed ? .storageFailed : value
        }
    }

    public func snapshot() async -> LocalProgress { await current() }

    public func begin(position: SavedPosition?, baseVersion: Int, observedAt: Int64? = nil, assets: [String]? = nil) async {
        guard !stopped else { return }
        let existing = await current()
        reported = position
        let samePlace = existing.position == position
        let base = samePlace ? max(existing.baseVersion, baseVersion) : baseVersion
        let pending = samePlace ? existing.pending.flatMap { $0.expectedVersion == base ? $0 : nil } : nil
        var updated = existing
        updated.position = position
        updated.baseVersion = base
        updated.pending = pending
        updated.dirty = samePlace && (existing.dirty || (existing.pending != nil && pending == nil))
        updated.conflict = nil
        updated.observedAt = samePlace ? existing.observedAt ?? observedAt : observedAt
        updated.assetIds = assets ?? existing.assetIds
        updated.rejected = false
        if updated != existing { await save(updated) }
        if updated.hasUnsyncedChanges {
            publish(.pending)
            schedule(after: .zero)
        } else {
            publish(.idle)
        }
    }

    public func update(_ position: SavedPosition, observedAt: Int64) async {
        guard await record(position, observedAt: observedAt) else { return }
        sendSoon()
    }

    @discardableResult
    public func record(_ position: SavedPosition, observedAt: Int64) async -> Bool {
        guard !stopped else { return false }
        var existing = await current()
        if position == reported || existing.position == position {
            reported = position
            return false
        }
        reported = position
        existing.position = position
        existing.dirty = true
        existing.touched = true
        existing.observedAt = ActivityTime.next(observedAt, after: existing.observedAt)
        await save(existing)
        return existing.conflict == nil && !existing.rejected
    }

    public func sendSoon() {
        guard !stopped else { return }
        publish(.pending)
        let instant = clock.now
        let started = dirtySince ?? instant
        dirtySince = started
        let remaining = timing.maxWait - started.duration(to: instant)
        schedule(after: max(.zero, min(timing.debounce, remaining)))
    }

    public func flush() async {
        guard !stopped else { return }
        timer?.cancel()
        timer = nil
        await send()
    }

    public func requestFlush() {
        guard !stopped else { return }
        schedule(after: .zero)
    }

    public func stop() async {
        stopped = true
        timer?.cancel()
        timer = nil
        requestTask?.cancel()
        sendAgain = false
        observers.removeAll()
        _ = try? await store.get(publicationId)
    }

    public func keepLocal() async {
        let chosenAt = now()
        var existing = await current()
        guard let server = existing.conflict, let position = existing.position else { return }
        existing.pending = PendingMutation(position: position, expectedVersion: server.version, mutationId: newMutationId(), observedAt: chosenAt, resolveConflict: true)
        existing.baseVersion = server.version
        existing.conflict = nil
        existing.dirty = false
        existing.observedAt = chosenAt
        existing.rejected = false
        await save(existing)
        publish(.pending)
        await flush()
    }

    public func useServer() async -> SavedPosition? {
        let existing = await current()
        guard let server = existing.conflict else { return nil }
        let position = SavedPosition(server)
        reported = position
        await save(adopted(existing, server))
        publish(.saved)
        return position
    }

    public func chooseAtOpen(position: SavedPosition, server: ReadingProgress, keepLocal: Bool) async {
        let chosenAt = now()
        var existing = await current()
        reported = position
        if keepLocal {
            existing.position = position
            existing.baseVersion = server.version
            existing.dirty = false
            existing.pending = PendingMutation(position: position, expectedVersion: server.version, mutationId: newMutationId(), observedAt: chosenAt, resolveConflict: true)
            existing.conflict = nil
            existing.observedAt = chosenAt
            existing.rejected = false
            await save(existing)
            publish(.pending)
            schedule(after: .zero)
        } else {
            await save(adopted(existing, server))
            publish(.saved)
        }
    }

    private func adopted(_ existing: LocalProgress, _ server: ReadingProgress) -> LocalProgress {
        var updated = existing
        updated.position = SavedPosition(server)
        updated.baseVersion = server.version
        updated.conflict = nil
        updated.pending = nil
        updated.dirty = false
        updated.observedAt = server.observedAtMillis
        updated.rejected = false
        return updated
    }

    private func schedule(after delay: Duration) {
        guard !stopped else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            if Task.isCancelled { return }
            await self?.send()
        }
    }

    private func send() async {
        guard !stopped else { return }
        if sending {
            sendAgain = true
            await withCheckedContinuation { sendWaiters.append($0) }
            return
        }
        sending = true
        defer {
            sending = false
            requestTask = nil
            let waiting = sendWaiters
            sendWaiters = []
            waiting.forEach { $0.resume() }
        }
        var rebases = 0

        repeat {
            sendAgain = false
            while let mutation = await nextMutation() {
                guard !stopped else { return }
                do {
                    let remote = self.remote, id = publicationId, update = mutation.update
                    let task = Task { try await remote(id, update) }
                    requestTask = task
                    let result = try await task.value
                    guard !stopped else { return }
                    await accept(mutation, result)
                } catch let APIError.progressConflict(server) {
                    guard !stopped else { return }
                    if let server, server.clientMutationId == mutation.mutationId {
                        await accept(mutation, server)
                        continue
                    }
                    guard await reconcile(mutation, server) else { return }
                    rebases += 1
                    if rebases > timing.maxRebases {
                        waitAndRetry()
                        return
                    }
                } catch APIError.unauthorized {
                    guard !stopped else { return }
                    publish(.needsSignIn)
                    return
                } catch is CancellationError {
                    return
                } catch let error as APIError {
                    guard !stopped else { return }
                    switch error {
                    case .offline, .server, .protocolError, .redirectBlocked:
                        waitAndRetry()
                    default:
                        await reject(mutation)
                    }
                    return
                } catch {
                    guard !stopped else { return }
                    waitAndRetry()
                    return
                }
            }
        } while sendAgain
    }

    private func nextMutation() async -> PendingMutation? {
        var existing = await current()
        guard !stopped else { return nil }
        if existing.conflict != nil || existing.rejected { return nil }
        if let queued = existing.pending { return queued }
        guard existing.dirty, let position = existing.position else {
            publish(existing.touched ? .saved : .idle)
            dirtySince = nil
            return nil
        }
        let created = PendingMutation(position: position, expectedVersion: existing.baseVersion, mutationId: newMutationId(), observedAt: existing.observedAt)
        existing.pending = created
        existing.dirty = false
        await save(existing)
        return created
    }

    private func reconcile(_ mutation: PendingMutation, _ server: ReadingProgress?) async -> Bool {
        var existing = await current()
        guard existing.pending?.mutationId == mutation.mutationId else { return true }
        let local = existing.position ?? mutation.position
        guard let server, server.isUsable else {
            await rebase(existing, local, server?.version ?? 0)
            return true
        }
        if local == SavedPosition(server) {
            let clock = now()
            let mine = existing.observedAt.flatMap { ActivityTime.isPlausible($0, now: clock) ? $0 : nil }
            let theirs = server.observedAtMillis.flatMap { ActivityTime.isPlausible($0, now: clock) ? $0 : nil }
            if let mine, let theirs, mine > theirs {
                await rebase(existing, local, server.version)
            } else if let theirs, mine == nil || theirs >= mine! {
                await save(adopted(existing, server))
            } else {
                existing.baseVersion = server.version
                existing.pending = nil
                existing.dirty = false
                await save(existing)
            }
            return true
        }
        let clock = now()
        let mappable = existing.assetIds?.contains(server.assetId) ?? (server.assetId == local.assetId)
        let serverTime = server.observedAtMillis.flatMap { ActivityTime.isPlausible($0, now: clock) ? $0 : nil }
        let localTime = existing.observedAt.flatMap { ActivityTime.isPlausible($0, now: clock) ? $0 : nil }
        guard mappable, let serverTime, let localTime, serverTime != localTime else {
            existing.conflict = server
            existing.pending = nil
            existing.dirty = true
            await save(existing)
            publish(.conflict(local: local, server: server))
            return false
        }
        if localTime > serverTime {
            await rebase(existing, local, server.version)
            return true
        }
        await save(adopted(existing, server))
        publish(.saved)
        return false
    }

    private func rebase(_ existing: LocalProgress, _ local: SavedPosition, _ version: Int) async {
        var updated = existing
        updated.position = local
        updated.baseVersion = version
        updated.pending = PendingMutation(position: local, expectedVersion: version, mutationId: newMutationId(), observedAt: existing.observedAt)
        updated.dirty = false
        await save(updated)
    }

    private func accept(_ mutation: PendingMutation, _ saved: ReadingProgress) async {
        retries = 0
        var existing = await current()
        guard existing.pending?.mutationId == mutation.mutationId else { return }
        existing.baseVersion = saved.version
        existing.pending = nil
        existing.touched = true
        await save(existing)
    }

    private func reject(_ mutation: PendingMutation) async {
        var existing = await current()
        guard existing.pending?.mutationId == mutation.mutationId else { return }
        existing.pending = nil
        existing.dirty = true
        existing.rejected = true
        await save(existing)
        publish(.rejected)
    }

    private func waitAndRetry() {
        publish(.waitingForServer)
        guard retries < timing.maxRetries else { return }
        var delay = timing.firstRetry
        for _ in 0 ..< retries { delay = min(delay * 2, timing.maxRetry) }
        retries += 1
        schedule(after: delay)
    }
}

public final class ProgressRegistry: @unchecked Sendable {
    private let store: ProgressStore
    private let remote: ProgressSync.Remote
    private let lock = NSLock()
    private var syncs: [String: ProgressSync] = [:]
    private var stopped = false

    public init(store: ProgressStore, remote: @escaping ProgressSync.Remote) {
        self.store = store
        self.remote = remote
    }

    public func sync(for publicationId: String) -> ProgressSync {
        lock.withLock {
            if let existing = syncs[publicationId] { return existing }
            let created = ProgressSync(publicationId: publicationId, store: store, remote: remote, initiallyStopped: stopped)
            syncs[publicationId] = created
            return created
        }
    }

    public func flushAll() async {
        guard !lock.withLock({ stopped }) else { return }
        let outstanding = (try? await store.unsynced()) ?? []
        for record in outstanding where record.isSendable {
            await sync(for: record.publicationId).flush()
        }
    }

    public func stopAll() async {
        let pending = lock.withLock { () -> [ProgressSync] in
            stopped = true
            let values = Array(syncs.values)
            syncs.removeAll()
            return values
        }
        for sync in pending { await sync.stop() }
    }
}
