import Foundation

public struct SignInBinding: Sendable {
    public let session: Session
    private let sessions: SessionManager

    public init(session: Session, sessions: SessionManager) {
        self.session = session
        self.sessions = sessions
    }

    public var live: Session? { sessions.continuing(session) }

    public var isLive: Bool { live != nil }

    public var credential: Credential? {
        live.map { Credential(server: $0.server, accessToken: $0.accessToken) }
    }

    public var credentialTag: String {
        live.map { DownloadManager.credentialTag($0.accessToken) } ?? ""
    }

    public func api(transport: HTTPTransport) -> ConsumerAPI {
        let sessions = self.sessions, session = self.session
        return ConsumerAPI(
            transport: transport,
            credential: { sessions.continuing(session).map { Credential(server: $0.server, accessToken: $0.accessToken) } },
            onRejected: { sessions.markExpired($0) },
            replaysAfterHandover: true,
            resolveRefusal: { await sessions.resolveRefusal(of: $0, signIn: session) }
        )
    }

    public func resolveRefusal(_ refused: String) async -> RefusalResolution {
        guard let live else { return .ended }
        let credential = Credential(server: live.server, accessToken: live.accessToken)
        guard DownloadManager.credentialTag(live.accessToken) == refused else { return .replay(credential) }
        let resolution = await sessions.resolveRefusal(of: credential, signIn: session)
        if resolution == .ended { self.refused(refused) }
        return resolution
    }

    public func refused(_ refused: String) {
        guard let live, DownloadManager.credentialTag(live.accessToken) == refused else { return }
        sessions.markExpired(Credential(server: live.server, accessToken: live.accessToken))
    }
}
