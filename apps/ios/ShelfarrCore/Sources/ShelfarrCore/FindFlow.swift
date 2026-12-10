import Foundation

@MainActor
public protocol FindBackend: AnyObject {
    var access: RequestAccess { get }
    func refreshAccess() async
    func allowRequesting() async -> URL?
    func cancelApproval()
    func serverLacksRequesting()
    func refreshScopes() async
    func discover(_ query: String) async throws -> [DiscoverItem]
    func requests() async throws -> [RequestItem]
    func request(_ id: String) async throws -> RequestItem
    func requestSender() throws -> (NewRequest) async throws -> RequestOutcome
    func cancel(_ id: String) async throws -> RequestItem
}

public struct FindState: Equatable, Sendable {
    public var query = ""
    public var searchedFor: String?
    public var searching = false
    public var results: [DiscoverItem] = []
    public var searchError: APIError?
    public var requests: [RequestItem] = []
    public var requestsLoaded = false
    public var requestsRefreshing = false
    public var requestsError: APIError?

    public init() {}

    public var openRequestCount: Int { requests.filter { $0.stage.isOpen }.count }
}

func isNewer(_ candidate: RequestItem, than other: RequestItem) -> Bool {
    guard let mine = candidate.updatedAt, let theirs = other.updatedAt, !mine.isEmpty, !theirs.isEmpty else { return false }
    if let left = requestTimestamp(mine), let right = requestTimestamp(theirs) { return left > right }
    return mine > theirs
}

func isStale(_ candidate: RequestItem, against current: RequestItem, concurrent: Bool) -> Bool {
    if isNewer(current, than: candidate) { return true }
    return concurrent && !current.stage.isOpen && candidate.stage.isOpen && !isNewer(candidate, than: current)
}

private func requestTimestamp(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    if let date = formatter.date(from: value) { return date }
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: value)
}

public struct TitleState: Equatable, Sendable {
    public var item: DiscoverItem?
    public var formats: [BookType]
    public var submitting = false
    public var message: String?

    public init(item: DiscoverItem? = nil, formats: [BookType] = []) {
        self.item = item
        self.formats = formats
    }
}

public struct TrackState: Equatable, Sendable {
    public var request: RequestItem?
    public var loading = false
    public var error: APIError?
    public var cancelling = false
    public var cancelMessage: String?

    public init(request: RequestItem? = nil, loading: Bool = false) {
        self.request = request
        self.loading = loading
    }
}

@MainActor
public final class FindFlow {
    public private(set) var find = FindState() { didSet { changed() } }
    public private(set) var title = TitleState() { didSet { changed() } }
    public private(set) var track = TrackState() { didSet { changed() } }
    public var onChange: (() -> Void)?
    public var onShowRequest: ((String) -> Void)?

    private let backend: FindBackend
    private let pollInterval: UInt64
    private var searchTask: Task<Void, Never>?
    private var trackTask: Task<Void, Never>?
    private var listTask: Task<Void, Never>?
    private var submitTask: Task<Void, Never>?
    private var titleVersion = 0
    private var listVersion = 0
    private var stateVersion = 0
    private var trackingRun = 0
    private var trackingId: String?

    public init(backend: FindBackend, pollIntervalNanoseconds: UInt64 = 5_000_000_000) {
        self.backend = backend
        pollInterval = pollIntervalNanoseconds
    }

    private func changed() { onChange?() }

    public var access: RequestAccess { backend.access }

    public func onShown() async {
        await backend.refreshAccess()
        if backend.access == .allowed { await loadRequests() }
    }

    public func accessChanged() async {
        changed()
        if backend.access == .allowed { await loadRequests() }
    }

    public func clearQuery() {
        searchTask?.cancel()
        find.query = ""
        find.searchedFor = nil
        find.results = []
        find.searchError = nil
        find.searching = false
    }

    public func allowRequesting() async -> URL? {
        let url = await backend.allowRequesting()
        changed()
        return url
    }

    public func cancelApproval() {
        backend.cancelApproval()
        changed()
    }

    public func setQuery(_ value: String) { find.query = String(value.prefix(200)) }

    public func search() {
        let query = find.query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        guard !query.isEmpty else {
            find.searchedFor = nil
            find.results = []
            find.searchError = nil
            find.searching = false
            return
        }
        find.searching = true
        find.searchError = nil
        searchTask = Task {
            do {
                let items = try await backend.discover(query)
                guard !Task.isCancelled else { return }
                find.results = items
                find.searchError = nil
            } catch {
                guard !Task.isCancelled else { return }
                await react(error)
                find.results = []
                find.searchError = error as? APIError ?? .protocolError
            }
            find.searchedFor = query
            find.searching = false
        }
    }

    public func searchSettled() async { await searchTask?.value }

    public func loadRequests() async {
        if let listTask { return await listTask.value }
        find.requestsRefreshing = true
        let task = Task {
            do {
                if let fresh = try await unchangedRequests() {
                    find.requests = fresh
                    stateVersion += 1
                }
                find.requestsError = nil
            } catch is RequestingUnavailable {
                backend.serverLacksRequesting()
                find.requests = []
                find.requestsError = nil
            } catch {
                if error as? APIError == .forbidden { await backend.refreshScopes() }
                find.requestsError = error as? APIError ?? .protocolError
            }
            find.requestsLoaded = true
            find.requestsRefreshing = false
        }
        listTask = task
        await task.value
        listTask = nil
    }

    private func unchangedRequests() async throws -> [RequestItem]? {
        for _ in 0 ..< 2 {
            let started = listVersion
            let fresh = try await backend.requests()
            if listVersion == started { return fresh }
        }
        return nil
    }

    public func choose(_ item: DiscoverItem) {
        titleVersion += 1
        title = TitleState(item: item)
    }

    public func toggleFormat(_ type: BookType) {
        guard !title.submitting, title.item?.format(type)?.state == .requestable else { return }
        let selected = title.formats.contains(type) ? title.formats.filter { $0 != type } : title.formats + [type]
        title.formats = [BookType.ebook, .audiobook].filter { selected.contains($0) }
        title.message = nil
    }

    public func submit(_ selected: [BookType]? = nil) {
        let formats = selected ?? title.formats
        guard let item = title.item, !formats.isEmpty, formats == title.formats, !title.submitting else { return }
        let version = titleVersion
        title.submitting = true
        title.message = nil
        submitTask = Task {
            var accepted: [RequestItem] = []
            var messages: [String] = []
            do {
                let send = try backend.requestSender()
                for format in formats {
                    switch try await send(NewRequest(item, format)) {
                    case let .created(request), let .existing(request):
                        updateFormat(item, format) { $0.state = .requested; $0.request = request }
                        find.requests = [request] + find.requests.filter { $0.id != request.id }
                        listVersion += 1
                        stateVersion += 1
                        accepted.append(request)
                    case let .inLibrary(publicationId, _):
                        updateFormat(item, format) { $0.state = .inLibrary; $0.publicationId = publicationId }
                        messages.append("This \(format.word) is already in the library.")
                    case let .requestedBySomeone(message):
                        updateFormat(item, format) { $0.state = .requestedBySomeone }
                        messages.append(message ?? "Someone on this server already asked for this \(format.word). It will appear in the library when it arrives.")
                    case let .refused(message):
                        let detail = message ?? "The server didn't accept this request."
                        messages.append(formats.count == 1 ? detail : "\(format.label): \(detail)")
                    }
                }
            } catch {
                await react(error)
                messages.append(requestFailureMessage(error))
            }
            guard titleVersion == version else { return }
            if formats.count > 1, !accepted.isEmpty {
                let names = accepted.map { $0.bookType.word }.joined(separator: " and ")
                messages.insert("You can now follow the \(names) request\(accepted.count == 1 ? "" : "s").", at: 0)
            }
            title.submitting = false
            title.message = messages.isEmpty ? nil : messages.joined(separator: "\n")
            if formats.count == 1, let request = accepted.first { openRequest(request) }
        }
    }

    public func submitSettled() async { await submitTask?.value }

    public func openRequest(_ request: RequestItem) {
        track = TrackState(request: request)
        onShowRequest?(request.id)
    }

    public func startTracking(_ id: String) {
        if track.request?.id != id { track = TrackState(loading: true) }
        trackingRun += 1
        let run = trackingRun
        trackingId = id
        trackTask?.cancel()
        trackTask = Task {
            defer { if trackingRun == run { trackingId = nil } }
            var seen: RequestItem?
            while !Task.isCancelled {
                do {
                    let started = stateVersion
                    let fresh = try await backend.request(id)
                    guard !Task.isCancelled else { return }
                    let applied = observe(fresh, lastObserved: seen, concurrent: stateVersion != started)
                    seen = fresh
                    track.loading = false
                    track.error = nil
                    if let applied {
                        track.request = applied
                        if !applied.stage.isOpen { return }
                    } else if let current = knownRequest(id) {
                        track.request = current
                        if !current.stage.isOpen { return }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    let apiError = error as? APIError ?? .protocolError
                    await react(error)
                    track.loading = false
                    track.error = apiError
                    if !apiError.isRetryable { return }
                }
                try? await Task.sleep(nanoseconds: pollInterval)
            }
        }
    }

    public func stopTracking() {
        trackingRun += 1
        trackingId = nil
        trackTask?.cancel()
        trackTask = nil
    }

    public func trackingSettled() async { await trackTask?.value }

    public func cancelRequest() async {
        guard let request = track.request, !track.cancelling else { return }
        let wasTracking = trackTask != nil
        trackTask?.cancel()
        trackTask = nil
        track.cancelling = true
        track.cancelMessage = nil
        do {
            let updated = try await backend.cancel(request.id)
            acknowledge(updated)
            if track.request?.id == request.id || trackingId == request.id {
                track.request = updated
                track.loading = false
                track.error = nil
                track.cancelling = false
                if !updated.stage.isOpen {
                    stopTracking()
                } else if wasTracking {
                    startTracking(request.id)
                }
            }
        } catch {
            if track.request?.id == request.id || trackingId == request.id {
                track.cancelMessage = requestFailureMessage(error)
                track.cancelling = false
                if wasTracking { startTracking(request.id) }
            }
        }
    }

    private func updateFormat(_ item: DiscoverItem, _ type: BookType, _ change: (inout FormatOption) -> Void) {
        func updated(_ item: DiscoverItem) -> DiscoverItem {
            var result = item
            result.formats = item.formats.map { option in
                var option = option
                if option.bookType == type { change(&option) }
                return option
            }
            return result
        }
        if let current = title.item, current.id == item.id {
            title.item = updated(current)
            let available = title.item
            title.formats.removeAll { available?.format($0)?.state != .requestable }
        }
        find.results = find.results.map { $0.id == item.id ? updated($0) : $0 }
    }

    private func knownRequest(_ id: String) -> RequestItem? {
        if let listed = find.requests.first(where: { $0.id == id }) { return listed }
        if track.request?.id == id { return track.request }
        return nil
    }

    private func observe(_ request: RequestItem, lastObserved: RequestItem?, concurrent: Bool) -> RequestItem? {
        if let current = track.request, current.id == request.id, isStale(request, against: current, concurrent: concurrent) { return nil }
        guard let index = find.requests.firstIndex(where: { $0.id == request.id }) else {
            if lastObserved != request { listVersion += 1 }
            return request
        }
        let existing = find.requests[index]
        if isStale(request, against: existing, concurrent: concurrent) { return nil }
        if existing != request {
            find.requests[index] = request
            listVersion += 1
        }
        return request
    }

    private func acknowledge(_ request: RequestItem) {
        find.requests = find.requests.map { $0.id == request.id ? request : $0 }
        listVersion += 1
        stateVersion += 1
    }

    private func react(_ error: Error) async {
        if error is RequestingUnavailable {
            backend.serverLacksRequesting()
        } else if error as? APIError == .forbidden {
            await backend.refreshScopes()
        }
    }
}
