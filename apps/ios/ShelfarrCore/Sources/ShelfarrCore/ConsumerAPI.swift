import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum LibraryFilter: String, CaseIterable, Sendable {
    case all
    case ebook
    case audiobook

    var query: String? { self == .all ? nil : rawValue }
}

public enum LibrarySort: String, CaseIterable, Sendable {
    case recent
    case title

    var query: String? { self == .recent ? nil : rawValue }
}

public struct LibraryQuery: Equatable, Sendable {
    public var filter: LibraryFilter
    public var text: String
    public var status: ReadingStatus?
    public var sort: LibrarySort

    public init(filter: LibraryFilter = .all, text: String = "", status: ReadingStatus? = nil, sort: LibrarySort = .recent) {
        self.filter = filter
        self.text = text
        self.status = status
        self.sort = sort
    }
}

public final class ConsumerAPI: Sendable {
    private let transport: HTTPTransport
    private let credential: @Sendable () -> Credential?
    private let onRejected: @Sendable (Credential) -> Void
    private let replaysAfterHandover: Bool
    private let resolveRefusal: (@Sendable (Credential) async -> RefusalResolution)?

    public init(
        transport: HTTPTransport,
        credential: @escaping @Sendable () -> Credential?,
        onRejected: @escaping @Sendable (Credential) -> Void = { _ in },
        replaysAfterHandover: Bool = false,
        resolveRefusal: (@Sendable (Credential) async -> RefusalResolution)? = nil
    ) {
        self.transport = transport
        self.credential = credential
        self.onRejected = onRejected
        self.replaysAfterHandover = replaysAfterHandover
        self.resolveRefusal = resolveRefusal
    }

    private struct ErrorBody: Decodable {
        let error: String?
        let progress: ReadingProgress?
        var message: String?
        var publication_id: String?
    }

    private struct RequestEnvelope: Decodable {
        let request: RequestItem
    }

    private struct ProgressEnvelope: Decodable {
        let progress: ReadingProgress?
    }

    public func authorized(_ url: URL, method: String = "GET", body: Data? = nil) -> URLRequest {
        authorized(url, method: method, body: body, readerFormats: false)
    }

    private func authorized(_ url: URL, method: String = "GET", body: Data? = nil, readerFormats: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        if readerFormats { request.setValue(ReaderFormat.declared, forHTTPHeaderField: ReaderFormat.header) }
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let credential = credential(), credential.server.contains(url) {
            request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    public func startDeviceAuthorization(server: ServerAddress, clientName: String, scope: String? = nil) async throws -> DeviceGrant {
        var fields = ["client_name": clientName]
        if let scope { fields["scope"] = scope }
        let body = try JSONEncoder().encode(fields)
        return try await decode(perform(authorized(server.api("auth/device"), method: "POST", body: body)))
    }

    public func serverFacts(server: ServerAddress) async throws -> ServerFacts {
        let facts: ServerFacts = try await decode(perform(authorized(server.api("server.json"))))
        if facts.readerFeatures?.contains(ReaderFeatures.declared) == true {
            Self.readerFeaturesLock.withLock { _ = Self.serversWithoutReaderFeatures.remove(server.display) }
        }
        return facts
    }

    private struct DiscoverPage: Decodable { let items: [DiscoverItem] }
    private struct RequestList: Decodable { let items: [RequestItem] }

    public func discover(server: ServerAddress, query: String, limit: Int = 12) async throws -> [DiscoverItem] {
        let page: DiscoverPage = try await decode(performRequesting(authorized(server.api("discover", query: [("q", query), ("limit", String(limit))]))))
        return page.items
    }

    public func requests(server: ServerAddress, limit: Int = 30) async throws -> [RequestItem] {
        let list: RequestList = try await decode(performRequesting(authorized(server.api("requests", query: [("limit", String(limit))]))))
        return list.items
    }

    public func request(server: ServerAddress, id: String) async throws -> RequestItem {
        let envelope: RequestEnvelope = try await decode(performRequesting(authorized(server.api("requests/\(ServerAddress.pathSegment(id))"))))
        return envelope.request
    }

    public func createRequest(server: ServerAddress, _ request: NewRequest) async throws -> RequestOutcome {
        let (data, response) = try await send(authorized(server.api("requests"), method: "POST", body: try JSONEncoder().encode(request)))
        let error = try? JSONDecoder().decode(ErrorBody.self, from: data)
        switch (response.statusCode, error?.error) {
        case (201, _): return .created(try (decode(data) as RequestEnvelope).request)
        case (200 ..< 300, _): return .existing(try (decode(data) as RequestEnvelope).request)
        case (409, "already_in_library"): return .inLibrary(publicationId: error?.publication_id, message: error?.message)
        case (409, "already_requested"): return .requestedBySomeone(message: error?.message)
        case (422, "request_rejected"): return .refused(message: error?.message)
        default:
            try checkRequesting(data, response)
            try check(data, response)
            throw APIError.protocolError
        }
    }

    public func cancelRequest(server: ServerAddress, id: String) async throws -> RequestItem {
        let (data, response) = try await send(authorized(server.api("requests/\(ServerAddress.pathSegment(id))"), method: "DELETE"))
        if response.statusCode == 422 {
            throw APIError.rejected((try? JSONDecoder().decode(ErrorBody.self, from: data))?.message ?? "This request can't be cancelled now.")
        }
        try checkRequesting(data, response)
        try check(data, response)
        return try (decode(data) as RequestEnvelope).request
    }

    public func exchangeDeviceCode(server: ServerAddress, deviceCode: String) async throws -> TokenResponse {
        let body = try JSONEncoder().encode(["device_code": deviceCode])
        let (data, response) = try await send(authorized(server.api("auth/token"), method: "POST", body: body))
        if response.statusCode == 400 || response.statusCode == 429 {
            let code = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            throw APIError.authorization(code ?? (response.statusCode == 429 ? "slow_down" : "invalid_request"))
        }
        try check(data, response)
        return try decode(data)
    }

    public func me(server: ServerAddress) async throws -> Me {
        try await decode(perform(authorized(server.api("me"))))
    }

    public func revoke(server: ServerAddress) async throws {
        _ = try await perform(authorized(server.api("auth/revoke"), method: "POST", body: Data("{}".utf8)))
    }

    public func library(
        server: ServerAddress,
        filter: LibraryFilter = .all,
        query: String? = nil,
        cursor: String? = nil,
        limit: Int = 30
    ) async throws -> LibraryPage {
        try await library(server: server, query: LibraryQuery(filter: filter, text: query ?? ""), cursor: cursor, limit: limit)
    }

    public func library(server: ServerAddress, query: LibraryQuery, cursor: String? = nil, limit: Int = 30) async throws -> LibraryPage {
        var items: [(String, String)] = []
        if let type = query.filter.query { items.append(("type", type)) }
        if !query.text.isEmpty { items.append(("q", query.text)) }
        if let status = query.status { items.append(("status", status.rawValue)) }
        if let sort = query.sort.query { items.append(("sort", sort)) }
        if let cursor { items.append(("cursor", cursor)) }
        items.append(("limit", String(limit)))
        return try await decode(perform(authorized(server.api("library", query: items), readerFormats: true)))
    }

    public func continueReading(server: ServerAddress, limit: Int = 10) async throws -> [Publication] {
        let list: ContinueList = try await decode(perform(authorized(server.api("continue", query: [("limit", String(limit))]), readerFormats: true)))
        return list.items
    }

    public func setReadingStatus(server: ServerAddress, publicationId: String, status: ReadingStatus) async throws -> Publication {
        let url = server.api("library/\(ServerAddress.pathSegment(publicationId))/reading_status")
        let body = try JSONEncoder().encode(["status": status.rawValue])
        return try await decode(perform(authorized(url, method: "PUT", body: body, readerFormats: true)))
    }

    public func transferGrant(server: ServerAddress, publicationId: String, assetId: String) async throws -> TransferGrant {
        let url = server.api("library/\(ServerAddress.pathSegment(publicationId))/assets/\(ServerAddress.pathSegment(assetId))/transfer_grant")
        return try await decode(perform(authorized(url, method: "POST", body: Data("{}".utf8))))
    }

    private static let readerFeaturesLock = NSLock()
    private nonisolated(unsafe) static var serversWithoutReaderFeatures: Set<String> = []

    public func publication(server: ServerAddress, id: String) async throws -> Publication {
        let url = server.api("library/\(ServerAddress.pathSegment(id))")
        let skipFeatures = Self.readerFeaturesLock.withLock { Self.serversWithoutReaderFeatures.contains(server.display) }
        if !skipFeatures {
            var request = authorized(url, readerFormats: true)
            request.setValue(ReaderFeatures.declared, forHTTPHeaderField: ReaderFeatures.header)
            let (data, response) = try await send(request)
            if response.statusCode == 501,
               (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error == "unsupported_reader_feature" {
                Self.readerFeaturesLock.withLock { _ = Self.serversWithoutReaderFeatures.insert(server.display) }
            } else {
                try check(data, response)
                return try decode(data)
            }
        }
        return try await decode(perform(authorized(url, readerFormats: true)))
    }

    public func saveProgress(server: ServerAddress, publicationId: String, update: ProgressUpdate) async throws -> ReadingProgress {
        let url = server.api("library/\(ServerAddress.pathSegment(publicationId))/progress")
        let body = try JSONEncoder().encode(update)
        let envelope: ProgressEnvelope = try await decode(perform(authorized(url, method: "PUT", body: body)))
        guard let progress = envelope.progress else { throw APIError.protocolError }
        return progress
    }

    public func data(from url: URL) async throws -> Data {
        try await perform(authorized(url))
    }

    public func bytes(at url: URL, range: ClosedRange<Int64>) async throws -> (Data, HTTPURLResponse) {
        var request = authorized(url)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        let (data, response) = try await send(request)
        try check(data, response)
        return (data, response)
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let result = try await transport.send(request)
        guard result.1.statusCode == 401 else { return result }
        if let replay = replayedAfterHandover(request) {
            return try await sendReplay(replay)
        }
        if let resolveRefusal, let sent = sentLiveCredential(request) {
            switch await resolveRefusal(sent) {
            case let .replay(next) where next.server.contains(request.url!) && next.accessToken != sent.accessToken:
                var replay = request
                replay.setValue("Bearer \(next.accessToken)", forHTTPHeaderField: "Authorization")
                return try await sendReplay(replay)
            case .unconfirmed:
                try Task.checkCancellation()
                throw APIError.offline(certificate: false)
            case .replay, .ended:
                break
            }
        }
        noteRejection(result.1, request)
        return result
    }

    private func sendReplay(_ replay: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let second = try await transport.send(replay)
        noteRejection(second.1, replay)
        return second
    }

    private func sentLiveCredential(_ request: URLRequest) -> Credential? {
        guard let sent = request.value(forHTTPHeaderField: "Authorization"), let url = request.url,
              let credential = credential(), credential.server.contains(url),
              sent == "Bearer \(credential.accessToken)"
        else { return nil }
        return credential
    }

    private func replayedAfterHandover(_ request: URLRequest) -> URLRequest? {
        guard replaysAfterHandover, let sent = request.value(forHTTPHeaderField: "Authorization"),
              let url = request.url, let credential = credential(), credential.server.contains(url)
        else { return nil }
        let live = "Bearer \(credential.accessToken)"
        guard sent != live else { return nil }
        var replay = request
        replay.setValue(live, forHTTPHeaderField: "Authorization")
        return replay
    }

    private func noteRejection(_ response: HTTPURLResponse, _ request: URLRequest) {
        guard response.statusCode == 401, let credential = credential(),
              request.value(forHTTPHeaderField: "Authorization") == "Bearer \(credential.accessToken)",
              request.url.map(credential.server.contains) == true
        else { return }
        onRejected(credential)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await send(request)
        try check(data, response)
        return data
    }

    private func performRequesting(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await send(request)
        try checkRequesting(data, response)
        try check(data, response)
        return data
    }

    private func checkRequesting(_ data: Data, _ response: HTTPURLResponse) throws {
        if response.statusCode == 501, (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error == RequestingUnavailable.code {
            throw RequestingUnavailable()
        }
    }

    private func check(_ data: Data, _ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200 ..< 300: return
        case 401: throw APIError.unauthorized
        case 403: throw APIError.forbidden
        case 404: throw APIError.notFound
        case 409:
            throw APIError.progressConflict((try? JSONDecoder().decode(ErrorBody.self, from: data))?.progress)
        case 400, 422:
            throw APIError.rejected((try? JSONDecoder().decode(ErrorBody.self, from: data))?.error)
        case 429:
            throw APIError.server(429)
        case 500 ..< 600: throw APIError.server(response.statusCode)
        default: throw APIError.protocolError
        }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.protocolError
        }
    }
}
