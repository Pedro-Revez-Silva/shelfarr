import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ShelfarrCore
import XCTest

private final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(_ name: String) -> Data? { lock.withLock { values[name] } }
    func write(_ name: String, _ value: Data) { lock.withLock { values[name] = value } }
    func delete(_ name: String) { _ = lock.withLock { values.removeValue(forKey: name) } }
}

private final class TwoServers: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var goHosts: Set<String> = ["go.example"]
    private var withoutRequests: Set<String> = []
    private var heldPaths: Set<String> = []
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private var offline = false

    func hold(_ host: String, _ path: String) { lock.withLock { _ = heldPaths.insert("\(host) \(path)") } }
    func isWaiting(_ host: String, _ path: String) -> Bool { lock.withLock { waiting["\(host) \(path)"] != nil } }
    func release(_ host: String, _ path: String) {
        let continuation = lock.withLock { waiting.removeValue(forKey: "\(host) \(path)") }
        continuation?.resume()
    }
    func advertise(_ host: String, _ offered: Bool) {
        lock.withLock { if offered { withoutRequests.remove(host) } else { withoutRequests.insert(host) } }
    }
    func setOffline(_ value: Bool) { lock.withLock { offline = value } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let host = url.host ?? ""
        let path = url.path.replacingOccurrences(of: "/s/api/consumer/v1/", with: "")
        let key = "\(host) \(path)"
        if lock.withLock({ heldPaths.remove(key) != nil }) {
            await withCheckedContinuation { continuation in lock.withLock { waiting[key] = continuation } }
        }
        if lock.withLock({ offline }) { throw APIError.offline(certificate: false) }
        let (status, body) = lock.withLock { () -> (Int, String) in
            let go = goHosts.contains(host)
            switch path {
            case "server.json":
                let offered = !go && !withoutRequests.contains(host)
                return (200, #"{"schema_version":1,"consumer_features":\#(offered ? #"["requests"]"# : "[]"),"reader_features":[]}"#)
            case "requests":
                return go ? (501, #"{"error":"not_implemented_in_go_runtime"}"#) : (200, #"{"items":[]}"#)
            default:
                return (404, #"{"error":"not_found"}"#)
            }
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [:])!)
    }

    func download(_ request: URLRequest, to file: URL, onResponse: @escaping @Sendable (HTTPURLResponse) -> Void, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> HTTPURLResponse {
        throw APIError.protocolError
    }
}

@MainActor
private final class World {
    let transport = TwoServers()
    let sessions = SessionManager(store: MemorySecrets())
    let api: ConsumerAPI
    let requesting: RequestingAccess

    init() {
        let sessions = self.sessions
        let transport = self.transport
        api = ConsumerAPI(transport: transport, credential: { sessions.credential() })
        requesting = RequestingAccess(
            backend: RequestingBackend(
                sessions: sessions,
                api: api,
                apiFor: { credential in ConsumerAPI(transport: transport, credential: { credential }) },
                sleep: { _ in await Task.yield() }
            ),
            clientName: "Shelfarr iPad"
        )
    }

    func signIn(_ host: String) -> Session {
        guard case let .valid(server) = ServerAddress.parse("https://\(host)/s") else { fatalError() }
        let scopes = RequestScopes.base + RequestScopes.requesting
        let session = Session(server: server, user: Me(id: "u1", name: "Ada", scopes: scopes), accessToken: "tok-\(host)", grantedScopes: scopes)
        sessions.signIn(session)
        return session
    }

    func switchAccount(to host: String) -> Session {
        requesting.detach()
        sessions.clear()
        return signIn(host)
    }

    func waitUntilWaiting(_ host: String, _ path: String) async {
        for _ in 0 ..< 2_000 where !transport.isWaiting(host, path) {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(transport.isWaiting(host, path), "\(host) \(path) never reached the server")
    }
}

@MainActor
private final class OwnedBackend: FindBackend {
    let world: World
    let owner: Session

    init(_ world: World, owner: Session) {
        self.world = world
        self.owner = owner
    }

    var access: RequestAccess { world.requesting.state }
    func refreshAccess() async { await world.requesting.refresh(owner) }
    func allowRequesting() async -> URL? { nil }
    func cancelApproval() {}
    func serverLacksRequesting() { world.requesting.serverLacksRequesting(owner) }
    func refreshScopes() async {}
    func discover(_ query: String) async throws -> [DiscoverItem] { [] }
    func requests() async throws -> [RequestItem] { try await world.api.requests(server: owner.server) }
    func request(_ id: String) async throws -> RequestItem { throw APIError.notFound }
    func requestSender() throws -> (NewRequest) async throws -> RequestOutcome { throw APIError.notFound }
    func cancel(_ id: String) async throws -> RequestItem { throw APIError.notFound }
}

@MainActor
final class RequestingSessionTests: XCTestCase {
    func testALateCapabilityAnswerFromThePreviousServerNeverDecidesTheNextAccount() async {
        let world = World()
        let old = world.signIn("go.example")
        world.transport.hold("go.example", "server.json")
        let late = Task { await world.requesting.refresh(old) }
        await world.waitUntilWaiting("go.example", "server.json")

        let next = world.switchAccount(to: "rails.example")
        await world.requesting.refresh(next)
        XCTAssertEqual(world.requesting.state, .allowed)

        world.transport.release("go.example", "server.json")
        await late.value
        XCTAssertEqual(world.requesting.state, .allowed)
        await world.requesting.refresh(next)
        XCTAssertEqual(world.requesting.state, .allowed)
    }

    func testALateNotImplementedFromThePreviousServerNeverDisablesTheNextAccount() async {
        let world = World()
        let old = world.signIn("go.example")
        let flow = FindFlow(backend: OwnedBackend(world, owner: old), pollIntervalNanoseconds: 1_000_000)
        world.transport.hold("go.example", "requests")
        let load = Task { await flow.loadRequests() }
        await world.waitUntilWaiting("go.example", "requests")

        let next = world.switchAccount(to: "rails.example")
        await world.requesting.refresh(next)
        XCTAssertEqual(world.requesting.state, .allowed)

        world.transport.release("go.example", "requests")
        await load.value
        XCTAssertEqual(world.requesting.state, .allowed)
        await world.requesting.refresh(next)
        XCTAssertEqual(world.requesting.state, .allowed)
    }

    func testAServerThatRestoresRequestingIsRecheckedOnTheSameSession() async {
        let world = World()
        world.transport.advertise("rails.example", false)
        let session = world.signIn("rails.example")
        await world.requesting.refresh(session)
        XCTAssertEqual(world.requesting.state, .serverTooOld)

        world.transport.advertise("rails.example", true)
        await world.requesting.refresh(session)
        XCTAssertEqual(world.requesting.state, .allowed)

        world.requesting.serverLacksRequesting(session)
        XCTAssertEqual(world.requesting.state, .serverTooOld)
        await world.requesting.refresh(session)
        XCTAssertEqual(world.requesting.state, .allowed)
    }

    func testAnOfflineRecheckKeepsAServerThatLackedRequestingTooOld() async {
        let world = World()
        world.transport.advertise("rails.example", false)
        let session = world.signIn("rails.example")
        await world.requesting.refresh(session)
        XCTAssertEqual(world.requesting.state, .serverTooOld)

        world.transport.setOffline(true)
        await world.requesting.refresh(session)
        XCTAssertEqual(world.requesting.state, .serverTooOld)
    }
}
