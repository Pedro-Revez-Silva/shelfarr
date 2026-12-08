import Foundation

public enum RequestAccess: Equatable, Sendable {
    case checking
    case allowed
    case serverTooOld
    case notAllowed(notice: String?)
    case approving(userCode: String, verificationURL: URL, browserURL: URL, expiresAt: Date)
}

public struct RequestingBackend: Sendable {
    public let sessions: SessionManager
    public let api: ConsumerAPI
    public let apiFor: @Sendable (Credential) -> ConsumerAPI
    public let sleep: @Sendable (UInt64) async throws -> Void

    public init(sessions: SessionManager, api: ConsumerAPI, apiFor: @escaping @Sendable (Credential) -> ConsumerAPI,
                sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.sessions = sessions
        self.api = api
        self.apiFor = apiFor
        self.sleep = sleep
    }
}

@MainActor
public final class RequestingAccess {
    public private(set) var state: RequestAccess = .checking {
        didSet { if state != oldValue { onChange?(state) } }
    }
    public var onChange: ((RequestAccess) -> Void)?

    private let backend: RequestingBackend
    private let clientName: String
    private var polling: Task<Void, Never>?
    private var pollingID: UUID?
    private var starting = false
    private var facts: [String: Bool] = [:]
    private var epoch = 0

    public init(backend: RequestingBackend, clientName: String) {
        self.backend = backend
        self.clientName = clientName
    }

    public func refresh(_ session: Session) async {
        if case .approving = state { return }
        let started = epoch
        let offered = await offersRequesting(session.server)
        guard epoch == started, isCurrent(session) else { return }
        if case .approving = state { return }
        if session.canRequest {
            state = offered == false ? .serverTooOld : .allowed
            return
        }
        if offered == false {
            state = .serverTooOld
        } else if case .notAllowed = state {
            return
        } else {
            state = .notAllowed(notice: nil)
        }
    }

    public func serverLacksRequesting(_ session: Session) {
        guard isCurrent(session) else { return }
        facts[session.server.display] = false
        if case .approving = state { return }
        state = .serverTooOld
    }

    private func isCurrent(_ session: Session) -> Bool {
        backend.sessions.signedIn?.accountKey == session.accountKey
    }

    private func offersRequesting(_ server: ServerAddress) async -> Bool? {
        if facts[server.display] == true { return true }
        let offered: Bool?
        do {
            offered = try await backend.api.serverFacts(server: server).offersRequesting
        } catch APIError.notFound {
            offered = false
        } catch {
            offered = nil
        }
        guard let offered else { return facts[server.display] }
        facts[server.display] = offered
        return offered
    }

    public func resume(_ session: Session) {
        if backend.sessions.hasPendingHandover(for: session) { return confirm(session) }
        guard let pending = backend.sessions.pendingUpgrade(accountKey: session.accountKey) else { return }
        poll(session, pending)
    }

    public func start(_ session: Session) async -> URL? {
        if case let .approving(_, _, browser, _) = state { return browser }
        guard !starting else { return nil }
        if backend.sessions.hasPendingHandover(for: session) {
            if polling == nil { confirm(session) }
            return nil
        }
        starting = true
        defer { starting = false }
        do {
            let grant = try await backend.api.startDeviceAuthorization(server: session.server, clientName: clientName, scope: RequestScopes.all)
            guard let browser = session.server.resolve(grant.verificationUriComplete),
                  let verification = session.server.resolve(grant.verificationUri),
                  browser.user == nil, browser.password == nil,
                  verification.user == nil, verification.password == nil,
                  session.server.contains(browser), session.server.contains(verification)
            else {
                state = .notAllowed(notice: "\(session.server.host) asked to approve this somewhere else, so nothing was opened.")
                return nil
            }
            let pending = PendingUpgrade(accountKey: session.accountKey, grant: grant, expiresAt: Date().addingTimeInterval(TimeInterval(grant.expiresIn)))
            backend.sessions.savePendingUpgrade(pending)
            poll(session, pending)
            return browser
        } catch let error as APIError {
            switch error {
            case .notFound: state = .serverTooOld
            case .offline(certificate: false): state = .notAllowed(notice: "You're offline. Allowing requesting needs a connection to \(session.server.host).")
            case .unauthorized: state = .notAllowed(notice: "Your sign-in has ended. Sign in again, then allow requesting.")
            default: state = .notAllowed(notice: "\(session.server.host) couldn't start the approval. Try again in a moment.")
            }
            return nil
        } catch {
            state = .notAllowed(notice: "\(session.server.host) couldn't start the approval. Try again in a moment.")
            return nil
        }
    }

    public func cancel() {
        polling?.cancel()
        polling = nil
        pollingID = nil
        backend.sessions.clearPendingUpgrade()
        state = .notAllowed(notice: nil)
    }

    public func detach() {
        polling?.cancel()
        polling = nil
        pollingID = nil
        facts = [:]
        epoch += 1
        state = .checking
    }

    public func settle() async {
        await polling?.value
    }

    private func poll(_ session: Session, _ pending: PendingUpgrade) {
        polling?.cancel()
        let server = session.server
        guard let verificationURL = server.resolve(pending.grant.verificationUri),
              let browserURL = server.resolve(pending.grant.verificationUriComplete),
              verificationURL.user == nil, verificationURL.password == nil,
              browserURL.user == nil, browserURL.password == nil,
              server.contains(verificationURL), server.contains(browserURL)
        else {
            backend.sessions.clearPendingUpgrade()
            state = .notAllowed(notice: "\(server.host) asked to approve this somewhere else, so nothing was opened.")
            return
        }
        let id = UUID()
        pollingID = id
        state = .approving(
            userCode: pending.grant.userCode,
            verificationURL: verificationURL,
            browserURL: browserURL,
            expiresAt: pending.expiresAt
        )
        let api = backend.api
        let authorizer = DeviceAuthorizer(
            exchange: { server, code in try await api.exchangeDeviceCode(server: server, deviceCode: code) },
            sleep: backend.sleep
        )
        polling = Task { [weak self] in
            defer { self?.finishedPolling(id) }
            let ended: RequestAccess
            do {
                switch try await authorizer.await(PendingAuthorization(server: server, grant: pending.grant, expiresAt: pending.expiresAt)) {
                case let .approved(token): ended = await self?.adopt(session, pending, token) ?? .checking
                case .denied: ended = .notAllowed(notice: "Requesting wasn't allowed. The app still reads and plays everything as before.")
                case .expired: ended = .notAllowed(notice: "The approval code expired. Try again when you're ready.")
                }
            } catch is CancellationError {
                return
            } catch APIError.offline(certificate: false) {
                ended = .notAllowed(notice: "The connection dropped before approval finished. Try again.")
            } catch {
                ended = .notAllowed(notice: "Approval couldn't finish. Try again.")
            }
            guard let self, !Task.isCancelled else { return }
            self.backend.sessions.clearPendingUpgrade()
            self.state = ended
        }
    }

    private func confirm(_ session: Session) {
        polling?.cancel()
        let id = UUID()
        pollingID = id
        state = .checking
        polling = Task { [weak self] in
            defer { self?.finishedPolling(id) }
            guard let ended = await self?.settleHandover(session), let self, !Task.isCancelled else { return }
            self.backend.sessions.clearPendingUpgrade()
            self.state = ended
        }
    }

    private func finishedPolling(_ id: UUID) {
        guard pollingID == id else { return }
        polling = nil
        pollingID = nil
    }

    private func adopt(_ session: Session, _ pending: PendingUpgrade, _ token: TokenResponse) async -> RequestAccess {
        let granted = (token.scope ?? "").split(separator: " ").map(String.init)
        guard backend.sessions.beginHandover(expected: session, pending: pending, accessToken: token.accessToken,
                                             grantedScopes: granted, check: candidateCheck(session.server))
        else {
            try? await backend.apiFor(Credential(server: session.server, accessToken: token.accessToken)).revoke(server: session.server)
            return .notAllowed(notice: nil)
        }
        return await settleHandover(session)
    }

    private func candidateCheck(_ server: ServerAddress) -> SessionManager.CandidateCheck {
        let apiFor = backend.apiFor
        return { credential in try await apiFor(credential).me(server: server) }
    }

    private func settleHandover(_ session: Session) async -> RequestAccess {
        switch await backend.sessions.confirmHandover() {
        case let .adopted(upgraded):
            try? await backend.apiFor(Credential(server: session.server, accessToken: session.accessToken)).revoke(server: session.server)
            if upgraded.canRequest {
                facts[session.server.display] = nil
                return .allowed
            }
            facts[session.server.display] = false
            return .serverTooOld
        case let .otherAccount(stray):
            try? await backend.apiFor(stray).revoke(server: session.server)
            return .notAllowed(notice: "That approval was for a different account, so nothing changed.")
        case .refused, .unconfirmed:
            return .notAllowed(notice: "Approval finished, but \(session.server.host) couldn't confirm it. Try again.")
        case .ended:
            return .notAllowed(notice: nil)
        }
    }
}
