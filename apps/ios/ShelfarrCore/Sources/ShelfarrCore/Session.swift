import Foundation

public protocol SecretStore: AnyObject, Sendable {
    func read(_ name: String) -> Data?
    func write(_ name: String, _ value: Data)
    func delete(_ name: String)
}

public struct Session: Equatable, Sendable, CustomStringConvertible {
    public let server: ServerAddress
    public let user: Me
    public let accessToken: String
    public let grantedScopes: [String]?

    public init(server: ServerAddress, user: Me, accessToken: String, grantedScopes: [String]? = nil) {
        self.server = server
        self.user = user
        self.accessToken = accessToken
        self.grantedScopes = grantedScopes
    }

    public var scopes: [String] { user.scopes ?? grantedScopes ?? RequestScopes.base }

    public var canRequest: Bool { RequestScopes.allows(scopes) }

    public func hasSameAccountAndToken(_ other: Session?) -> Bool {
        guard let other else { return false }
        return accountKey == other.accountKey && accessToken == other.accessToken
    }

    public var accountKey: String { Self.accountKey(server: server, userId: user.id) }

    public static func accountKey(server: ServerAddress, userId: String) -> String {
        String(SHA256.hexDigest(Data("\(server.display)\n\(userId)".utf8)).prefix(32))
    }

    public var description: String { "Session(server: \(server.display), user: \(user.id))" }
}

public enum SessionState: Equatable, Sendable {
    case signedOut
    case expired(ServerAddress, String?)
    case signedIn(Session)
}

public struct PendingAuthorization: Codable, Equatable, Sendable {
    public let server: ServerAddress
    public let grant: DeviceGrant
    public let expiresAt: Date

    public init(server: ServerAddress, grant: DeviceGrant, expiresAt: Date) {
        self.server = server
        self.grant = grant
        self.expiresAt = expiresAt
    }
}

public struct PendingUpgrade: Codable, Equatable, Sendable {
    public let accountKey: String
    public let grant: DeviceGrant
    public let expiresAt: Date
    public var issued: IssuedReplacement?

    public init(accountKey: String, grant: DeviceGrant, expiresAt: Date, issued: IssuedReplacement? = nil) {
        self.accountKey = accountKey
        self.grant = grant
        self.expiresAt = expiresAt
        self.issued = issued
    }
}

public struct IssuedReplacement: Codable, Equatable, Sendable, CustomStringConvertible {
    public let accessToken: String
    public let scopes: [String]
    public let replaces: String

    public init(accessToken: String, scopes: [String], replaces: String) {
        self.accessToken = accessToken
        self.scopes = scopes
        self.replaces = replaces
    }

    public var description: String { "IssuedReplacement(scopes: \(scopes))" }
}

public enum HandoverOutcome: Equatable, Sendable {
    case adopted(Session)
    case otherAccount(Credential)
    case refused
    case unconfirmed
    case ended
}

public enum RefusalResolution: Equatable, Sendable {
    case replay(Credential)
    case ended
    case unconfirmed
}

public final class SessionManager: @unchecked Sendable {
    public typealias CandidateCheck = @Sendable (Credential) async throws -> Me

    private struct Stored: Codable {
        let server: ServerAddress
        let accessToken: String
        let user: Me
        var scopes: [String]?
    }

    private enum Keys {
        static let session = "session"
        static let authorization = "pending_authorization"
        static let upgrade = "pending_upgrade"
    }

    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<HandoverOutcome, Never>?
        var cancelled = false
    }

    private final class Handover: @unchecked Sendable {
        let accountKey: String
        let server: ServerAddress
        let replaces: String
        let candidate: String
        let scopes: [String]
        let check: CandidateCheck?
        var refused = false
        var isChecking = false
        var task: Task<Void, Never>?
        var waiters: [Waiter] = []

        init(accountKey: String, server: ServerAddress, replaces: String, candidate: String, scopes: [String], check: CandidateCheck?) {
            self.accountKey = accountKey
            self.server = server
            self.replaces = replaces
            self.candidate = candidate
            self.scopes = scopes
            self.check = check
        }
    }

    private struct Effects {
        var changed: SessionState?
        var released: [(CheckedContinuation<HandoverOutcome, Never>, HandoverOutcome)] = []
        var cancelled: Task<Void, Never>?
        var start: (Handover, CandidateCheck)?
    }

    private let store: SecretStore
    private let transition = NSLock()
    private let lock = NSLock()
    private var current: SessionState
    private var provisional: Credential?
    private var lineage: Set<String>
    private var handover: Handover?
    private var candidateCheck: CandidateCheck?

    public var onChange: (@Sendable (SessionState) -> Void)?

    public init(store: SecretStore) {
        self.store = store
        let loaded = Self.load(store)
        current = loaded
        lineage = Self.lineage(starting: loaded)
        handover = restoredHandover(loaded)
    }

    static func fingerprint(_ token: String) -> String {
        SHA256.hexDigest(Data("shelfarr-sign-in\n\(token)".utf8))
    }

    private static func lineage(starting state: SessionState) -> Set<String> {
        if case let .signedIn(session) = state { return [fingerprint(session.accessToken)] }
        return []
    }

    private static func load(_ store: SecretStore) -> SessionState {
        guard let data = store.read(Keys.session),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return .signedOut }
        if stored.accessToken.isEmpty { return .expired(stored.server, stored.user.displayName) }
        return .signedIn(Session(server: stored.server, user: stored.user, accessToken: stored.accessToken, grantedScopes: stored.scopes))
    }

    private func restoredHandover(_ state: SessionState) -> Handover? {
        guard let pending = storedUpgrade(), let issued = pending.issued else { return nil }
        guard case let .signedIn(live) = state, pending.accountKey == live.accountKey,
              issued.replaces == Self.fingerprint(live.accessToken), issued.accessToken != live.accessToken
        else {
            store.delete(Keys.upgrade)
            return nil
        }
        return Handover(accountKey: live.accountKey, server: live.server, replaces: live.accessToken,
                        candidate: issued.accessToken, scopes: issued.scopes, check: nil)
    }

    public var state: SessionState { lock.withLock { current } }

    public var signedIn: Session? {
        if case let .signedIn(session) = state { return session }
        return nil
    }

    public func continuing(_ earlier: Session) -> Session? {
        lock.withLock { continuingLocked(earlier) }
    }

    private func continuingLocked(_ earlier: Session) -> Session? {
        guard case let .signedIn(live) = current, live.accountKey == earlier.accountKey,
              lineage.contains(Self.fingerprint(earlier.accessToken))
        else { return nil }
        return live
    }

    public func credential() -> Credential? {
        lock.withLock {
            if let provisional { return provisional }
            if case let .signedIn(session) = current {
                return Credential(server: session.server, accessToken: session.accessToken)
            }
            return nil
        }
    }

    public func useProvisional(_ credential: Credential?) {
        lock.withLock { provisional = credential }
    }

    public func useCandidateCheck(_ check: @escaping CandidateCheck) {
        lock.withLock { candidateCheck = check }
    }

    public func signIn(_ session: Session) {
        run {
            persist(Stored(server: session.server, accessToken: session.accessToken, user: session.user, scopes: session.grantedScopes))
            store.delete(Keys.authorization)
            if storedUpgrade()?.issued != nil { store.delete(Keys.upgrade) }
            return apply(.signedIn(session))
        }
    }

    public func refreshUser(_ user: Me, expected: Session) {
        run {
            guard let current = signedIn, current.hasSameAccountAndToken(expected), current.user.id == user.id, current.user != user else { return Effects() }
            let refreshed = Session(server: current.server, user: user, accessToken: current.accessToken, grantedScopes: current.grantedScopes)
            persist(Stored(server: refreshed.server, accessToken: refreshed.accessToken, user: refreshed.user, scopes: refreshed.grantedScopes))
            return apply(.signedIn(refreshed), continuingSignIn: true)
        }
    }

    @discardableResult
    public func replaceToken(expected: Session, upgraded: Session) -> Bool {
        var replaced = false
        run {
            guard let current = signedIn, current.hasSameAccountAndToken(expected), upgraded.accountKey == current.accountKey else { return Effects() }
            persist(Stored(server: upgraded.server, accessToken: upgraded.accessToken, user: upgraded.user, scopes: upgraded.grantedScopes))
            store.delete(Keys.upgrade)
            replaced = true
            return apply(.signedIn(upgraded), continuingSignIn: true)
        }
        return replaced
    }

    @discardableResult
    public func beginHandover(expected: Session, pending: PendingUpgrade, accessToken: String, grantedScopes: [String],
                              check: @escaping CandidateCheck) -> Bool {
        transition.withLock {
            guard let live = signedIn, live.hasSameAccountAndToken(expected), pending.accountKey == live.accountKey,
                  accessToken != live.accessToken, lock.withLock({ handover == nil })
            else { return false }
            var stored = pending
            stored.issued = IssuedReplacement(accessToken: accessToken, scopes: grantedScopes, replaces: Self.fingerprint(live.accessToken))
            guard let data = try? JSONEncoder().encode(stored) else { return false }
            store.write(Keys.upgrade, data)
            lock.withLock {
                handover = Handover(accountKey: live.accountKey, server: live.server, replaces: live.accessToken,
                                    candidate: accessToken, scopes: grantedScopes, check: check)
            }
            return true
        }
    }

    public func hasPendingHandover(for session: Session) -> Bool {
        lock.withLock {
            guard let handover, let live = continuingLocked(session) else { return false }
            return handover.accountKey == live.accountKey && handover.replaces == live.accessToken
        }
    }

    public func confirmHandover(refused: Bool = false) async -> HandoverOutcome {
        let waiter = Waiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<HandoverOutcome, Never>) in
                var now: HandoverOutcome?
                var effects = Effects()
                transition.withLock {
                    lock.withLock {
                        guard !waiter.cancelled else { now = .unconfirmed; return }
                        guard let handover else { now = .ended; return }
                        if refused { handover.refused = true }
                        waiter.continuation = continuation
                        handover.waiters.append(waiter)
                        if !handover.isChecking, let check = handover.check ?? candidateCheck {
                            handover.isChecking = true
                            effects.start = (handover, check)
                        }
                    }
                    if now == nil, effects.start == nil, lock.withLock({ handover?.isChecking == false }) {
                        effects = abandonLocked(.unconfirmed)
                    }
                }
                if let now { continuation.resume(returning: now) }
                perform(effects)
            }
        } onCancel: {
            let continuation = lock.withLock { () -> CheckedContinuation<HandoverOutcome, Never>? in
                waiter.cancelled = true
                defer { waiter.continuation = nil }
                return waiter.continuation
            }
            continuation?.resume(returning: .unconfirmed)
        }
    }

    public func resolveRefusal(of rejected: Credential, signIn earlier: Session? = nil) async -> RefusalResolution {
        func settled() -> RefusalResolution? {
            lock.withLock {
                let holder: Session?
                if let earlier {
                    holder = continuingLocked(earlier)
                } else if case let .signedIn(live) = current, lineage.contains(Self.fingerprint(rejected.accessToken)) {
                    holder = live
                } else {
                    holder = nil
                }
                guard let live = holder, live.server == rejected.server else { return .ended }
                if live.accessToken != rejected.accessToken {
                    return .replay(Credential(server: live.server, accessToken: live.accessToken))
                }
                guard let handover, handover.accountKey == live.accountKey, handover.replaces == live.accessToken else { return .ended }
                return nil
            }
        }
        if let answer = settled() { return answer }
        let outcome = await confirmHandover(refused: true)
        if let answer = settled() { return answer }
        return outcome == .unconfirmed || Task.isCancelled ? .unconfirmed : .ended
    }

    private func startCheck(_ handover: Handover, _ check: @escaping CandidateCheck) {
        let candidate = Credential(server: handover.server, accessToken: handover.candidate)
        let task = Task.detached { [weak self] in
            let result: Result<Me, Error>
            do {
                result = .success(try await check(candidate))
            } catch {
                result = .failure(error)
            }
            self?.settle(handover, result)
        }
        lock.withLock { handover.task = task }
    }

    private func settle(_ settling: Handover, _ result: Result<Me, Error>) {
        run {
            guard lock.withLock({ handover === settling }), let live = signedIn,
                  live.accountKey == settling.accountKey, live.accessToken == settling.replaces
            else { return Effects() }
            switch result {
            case let .success(me) where me.id == live.user.id:
                let upgraded = Session(server: live.server, user: me, accessToken: settling.candidate, grantedScopes: settling.scopes)
                persist(Stored(server: upgraded.server, accessToken: upgraded.accessToken, user: upgraded.user, scopes: upgraded.grantedScopes))
                store.delete(Keys.upgrade)
                var effects = lock.withLock { () -> Effects in
                    var effects = Effects()
                    effects.released = release(settling, .adopted(upgraded))
                    handover = nil
                    return effects
                }
                let applied = apply(.signedIn(upgraded), continuingSignIn: true)
                effects.changed = applied.changed
                return effects
            case .success:
                return abandonLocked(.otherAccount(Credential(server: settling.server, accessToken: settling.candidate)))
            case .failure(APIError.unauthorized):
                return abandonLocked(.refused)
            case .failure:
                return lock.withLock {
                    var effects = Effects()
                    settling.isChecking = false
                    settling.task = nil
                    effects.released = release(settling, .unconfirmed)
                    return effects
                }
            }
        }
    }

    private func abandonLocked(_ outcome: HandoverOutcome) -> Effects {
        guard let dropped = lock.withLock({ handover }) else { return Effects() }
        if outcome == .unconfirmed && !dropped.refused {
            return lock.withLock {
                var effects = Effects()
                effects.released = release(dropped, .unconfirmed)
                return effects
            }
        }
        store.delete(Keys.upgrade)
        var effects = lock.withLock { () -> Effects in
            var effects = Effects()
            effects.released = release(dropped, outcome == .unconfirmed ? .ended : outcome)
            effects.cancelled = dropped.task
            handover = nil
            return effects
        }
        if dropped.refused, let live = signedIn, live.accessToken == dropped.replaces {
            effects.changed = expireLocked(live).changed
        }
        return effects
    }

    private func release(_ handover: Handover, _ outcome: HandoverOutcome) -> [(CheckedContinuation<HandoverOutcome, Never>, HandoverOutcome)] {
        let taken = handover.waiters.compactMap { waiter -> CheckedContinuation<HandoverOutcome, Never>? in
            defer { waiter.continuation = nil }
            return waiter.continuation
        }
        handover.waiters = []
        return taken.map { ($0, outcome) }
    }

    public func savePendingUpgrade(_ pending: PendingUpgrade) {
        transition.withLock {
            guard lock.withLock({ handover == nil }), storedUpgrade()?.issued == nil else { return }
            if let data = try? JSONEncoder().encode(pending) { store.write(Keys.upgrade, data) }
        }
    }

    public func pendingUpgrade(accountKey: String, now: Date = Date()) -> PendingUpgrade? {
        transition.withLock {
            guard let pending = storedUpgrade() else { return nil }
            if pending.accountKey != accountKey || (pending.issued == nil && pending.expiresAt <= now) {
                store.delete(Keys.upgrade)
                return nil
            }
            return pending
        }
    }

    public func clearPendingUpgrade() {
        transition.withLock {
            guard lock.withLock({ handover == nil }), storedUpgrade()?.issued == nil else { return }
            store.delete(Keys.upgrade)
        }
    }

    private func storedUpgrade() -> PendingUpgrade? {
        store.read(Keys.upgrade).flatMap { try? JSONDecoder().decode(PendingUpgrade.self, from: $0) }
    }

    public func markExpired(_ rejected: Credential) {
        run {
            guard let session = signedIn, session.server == rejected.server, session.accessToken == rejected.accessToken else { return Effects() }
            let deferred = lock.withLock { () -> Effects? in
                guard let handover, handover.accountKey == session.accountKey, handover.replaces == session.accessToken else { return nil }
                handover.refused = true
                var effects = Effects()
                if !handover.isChecking {
                    guard let check = handover.check ?? candidateCheck else { return nil }
                    handover.isChecking = true
                    effects.start = (handover, check)
                }
                return effects
            }
            if let deferred { return deferred }
            if lock.withLock({ handover != nil }) {
                var effects = abandonLocked(.refused)
                if effects.changed == nil { effects.changed = expireLocked(session).changed }
                return effects
            }
            return expireLocked(session)
        }
    }

    private func expireLocked(_ session: Session) -> Effects {
        persist(Stored(server: session.server, accessToken: "", user: session.user, scopes: session.grantedScopes))
        store.delete(Keys.upgrade)
        return apply(.expired(session.server, session.user.displayName))
    }

    public func clear() {
        run {
            store.delete(Keys.session)
            store.delete(Keys.authorization)
            store.delete(Keys.upgrade)
            return apply(.signedOut)
        }
    }

    private func persist(_ stored: Stored) {
        if let data = try? JSONEncoder().encode(stored) { store.write(Keys.session, data) }
    }

    private func run(_ body: () -> Effects) {
        let effects = transition.withLock(body)
        perform(effects)
    }

    private func perform(_ effects: Effects) {
        effects.cancelled?.cancel()
        for (continuation, outcome) in effects.released { continuation.resume(returning: outcome) }
        if let (handover, check) = effects.start { startCheck(handover, check) }
        if let changed = effects.changed { onChange?(changed) }
    }

    private func apply(_ state: SessionState, continuingSignIn: Bool = false) -> Effects {
        lock.withLock {
            var effects = Effects()
            if continuingSignIn, case let .signedIn(session) = state {
                lineage.insert(Self.fingerprint(session.accessToken))
            } else {
                lineage = Self.lineage(starting: state)
            }
            current = state
            provisional = nil
            if let handover {
                let keeps: Bool
                if continuingSignIn, case let .signedIn(session) = state {
                    keeps = session.accountKey == handover.accountKey && session.accessToken == handover.replaces
                } else {
                    keeps = false
                }
                if !keeps {
                    effects.released = release(handover, .ended)
                    effects.cancelled = handover.task
                    self.handover = nil
                }
            }
            effects.changed = state
            return effects
        }
    }

    public func savePendingAuthorization(_ pending: PendingAuthorization) {
        if let data = try? JSONEncoder().encode(pending) { store.write(Keys.authorization, data) }
    }

    public func pendingAuthorization(now: Date = Date()) -> PendingAuthorization? {
        guard let data = store.read(Keys.authorization),
              let pending = try? JSONDecoder().decode(PendingAuthorization.self, from: data)
        else { return nil }
        if pending.expiresAt <= now {
            store.delete(Keys.authorization)
            return nil
        }
        return pending
    }

    public func clearPendingAuthorization() { store.delete(Keys.authorization) }
}

public enum AuthorizationOutcome: Equatable, Sendable {
    case approved(TokenResponse)
    case expired
    case denied
}

public struct DeviceAuthorizer: Sendable {
    private let exchange: @Sendable (ServerAddress, String) async throws -> TokenResponse
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (UInt64) async throws -> Void

    public init(
        exchange: @escaping @Sendable (ServerAddress, String) async throws -> TokenResponse,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.exchange = exchange
        self.now = now
        self.sleep = sleep
    }

    public func await(_ pending: PendingAuthorization) async throws -> AuthorizationOutcome {
        var interval = max(pending.grant.interval, 1)
        var failures = 0
        while true {
            let backoff = failures > 0 ? min(30, 1 << min(failures, 5)) : 0
            try await sleep(UInt64(interval + backoff) * 1_000_000_000)
            try Task.checkCancellation()
            if now() >= pending.expiresAt { return .expired }
            do {
                return .approved(try await exchange(pending.server, pending.grant.deviceCode))
            } catch let APIError.authorization(code) {
                failures = 0
                switch code {
                case "authorization_pending": continue
                case "slow_down": interval += 5
                case "access_denied": return .denied
                default: return .expired
                }
            } catch let error as APIError where error.isRetryable {
                failures += 1
            }
        }
    }
}
