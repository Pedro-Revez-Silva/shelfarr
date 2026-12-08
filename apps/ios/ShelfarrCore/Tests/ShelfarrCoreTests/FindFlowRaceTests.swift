import Foundation
@testable import ShelfarrCore
import XCTest

@MainActor
private final class PausableBackend: FindBackend {
    var access: RequestAccess = .allowed
    var stored: [RequestItem] = []
    var pauseNextList = false
    var pauseNextDetail = false
    var pauseNextCancel = false
    var cancelUpdatedAt: String?
    var listFailure: Error?
    private(set) var lacked = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var detailGate: CheckedContinuation<Void, Never>?
    private var cancelGate: CheckedContinuation<Void, Never>?
    private var counter = 0

    var listPaused: Bool { gate != nil }
    var detailPaused: Bool { detailGate != nil }
    var cancelPaused: Bool { cancelGate != nil }

    func releaseDetail() {
        detailGate?.resume()
        detailGate = nil
    }

    func releaseCancel() {
        cancelGate?.resume()
        cancelGate = nil
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func refreshAccess() async {}
    func allowRequesting() async -> URL? { nil }
    func cancelApproval() {}
    func serverLacksRequesting() {
        lacked += 1
        access = .serverTooOld
    }
    func refreshScopes() async {}
    func discover(_ query: String) async throws -> [DiscoverItem] {
        if let listFailure { throw listFailure }
        return []
    }

    func requests() async throws -> [RequestItem] {
        let snapshot = stored
        if pauseNextList {
            pauseNextList = false
            await withCheckedContinuation { gate = $0 }
        }
        if let listFailure { throw listFailure }
        return snapshot
    }

    func request(_ id: String) async throws -> RequestItem {
        guard let found = stored.first(where: { $0.id == id }) else { throw APIError.notFound }
        if pauseNextDetail {
            pauseNextDetail = false
            await withCheckedContinuation { detailGate = $0 }
        }
        return found
    }

    func requestSender() throws -> (NewRequest) async throws -> RequestOutcome {
        { request in self.create(request) }
    }

    private func create(_ request: NewRequest) -> RequestOutcome {
        counter += 1
        let created = RequestItem(id: "new-\(counter)", stage: .queued, title: request.title, bookType: request.bookType, canCancel: true)
        stored.insert(created, at: 0)
        return .created(created)
    }

    func cancel(_ id: String) async throws -> RequestItem {
        if pauseNextCancel {
            pauseNextCancel = false
            await withCheckedContinuation { cancelGate = $0 }
        }
        guard let index = stored.firstIndex(where: { $0.id == id }) else { throw APIError.notFound }
        let current = stored[index]
        let cancelled = RequestItem(id: current.id, stage: .failed, title: current.title, bookType: current.bookType, updatedAt: cancelUpdatedAt ?? current.updatedAt)
        stored[index] = cancelled
        return cancelled
    }
}

private func open(_ id: String, _ stage: RequestStage = .downloading, at updatedAt: String? = nil) -> RequestItem {
    RequestItem(id: id, stage: stage, title: "Book \(id)", bookType: .audiobook, canCancel: true, updatedAt: updatedAt)
}

@MainActor
final class FindFlowRaceTests: XCTestCase {
    private func title() throws -> DiscoverItem {
        let json = #"{"id":"w1","work_id":"w1","title":"The Lighthouse Keeper","formats":[{"book_type":"ebook","state":"requestable"},{"book_type":"audiobook","state":"requestable"}]}"#
        return try JSONDecoder().decode(DiscoverItem.self, from: Data(json.utf8))
    }

    private func pausedList(_ backend: PausableBackend, _ flow: FindFlow) async -> Task<Void, Never> {
        backend.pauseNextList = true
        let load = Task { await flow.loadRequests() }
        for _ in 0 ..< 1_000 where !backend.listPaused { await Task.yield() }
        XCTAssertTrue(backend.listPaused, "the list request never started")
        XCTAssertTrue(flow.find.requestsRefreshing)
        return load
    }

    func testARequestSubmittedWhileTheListLoadsSurvivesTheStaleList() async throws {
        let backend = PausableBackend()
        backend.stored = [open("old")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 1_000_000)
        let load = await pausedList(backend, flow)

        flow.choose(try title())
        flow.toggleFormat(.audiobook)
        flow.submit([.audiobook])
        await flow.submitSettled()
        XCTAssertEqual(flow.find.requests.map(\.id), ["new-1"])

        backend.release()
        await load.value
        XCTAssertEqual(flow.find.requests.map(\.id), ["new-1", "old"])
        XCTAssertFalse(flow.find.requestsRefreshing)
        XCTAssertEqual(flow.find.openRequestCount, 2)

        await flow.loadRequests()
        XCTAssertEqual(flow.find.requests.map(\.id), ["new-1", "old"])
    }

    func testARequestCancelledWhileTheListLoadsStaysCancelled() async {
        let backend = PausableBackend()
        backend.stored = [open("r1")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 1_000_000)
        await flow.loadRequests()
        XCTAssertEqual(flow.find.requests.first?.stage, .downloading)

        let load = await pausedList(backend, flow)
        flow.openRequest(flow.find.requests[0])
        await flow.cancelRequest()
        XCTAssertEqual(flow.find.requests.first?.stage, .failed)

        backend.release()
        await load.value
        XCTAssertEqual(flow.find.requests.map(\.stage), [.failed])
        XCTAssertEqual(flow.find.openRequestCount, 0)
    }

    func testAnOlderDetailReadDeliveredJustBeforeTheListNeverRevivesAFinishedRequest() async {
        let backend = PausableBackend()
        backend.stored = [open("r1", at: "2026-12-08T10:00:00Z")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
        await flow.loadRequests()

        backend.stored = [open("r1", at: "2026-12-08T10:00:05Z")]
        backend.pauseNextDetail = true
        flow.startTracking("r1")
        for _ in 0 ..< 1_000 where !backend.detailPaused { await Task.yield() }
        XCTAssertTrue(backend.detailPaused, "the detail poll never started")

        backend.stored = [open("r1", .available, at: "2026-12-08T10:00:09Z")]
        let load = await pausedList(backend, flow)
        backend.releaseDetail()
        for _ in 0 ..< 1_000 where flow.track.request?.updatedAt != "2026-12-08T10:00:05Z" { await Task.yield() }
        XCTAssertEqual(flow.track.request?.stage, .downloading)

        backend.release()
        await load.value
        flow.stopTracking()
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])
        XCTAssertEqual(flow.find.openRequestCount, 0)
    }

    func testAnOlderListRowNeverReplacesANewerDetailRead() async {
        let backend = PausableBackend()
        backend.stored = [open("r1", at: "2026-12-08T10:00:00Z")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
        await flow.loadRequests()

        let load = await pausedList(backend, flow)
        backend.stored = [open("r1", .available, at: "2026-12-08T10:00:09Z")]
        flow.startTracking("r1")
        await flow.trackingSettled()
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])

        backend.release()
        await load.value
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])
        XCTAssertEqual(flow.find.openRequestCount, 0)
    }

    func testAnUnchangedListIsReplacedByTheServerList() async {
        let backend = PausableBackend()
        backend.stored = [open("a")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 1_000_000)
        await flow.loadRequests()
        backend.stored = [open("b"), open("a", .available)]
        await flow.loadRequests()
        XCTAssertEqual(flow.find.requests.map(\.id), ["b", "a"])
        XCTAssertEqual(flow.find.requests.map(\.stage), [.downloading, .available])
    }

    func testAGoRuntimeWithoutRequestsMovesAccessToServerTooOld() async {
        let backend = PausableBackend()
        backend.stored = [open("r1")]
        backend.listFailure = RequestingUnavailable()
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 1_000_000)
        await flow.loadRequests()
        XCTAssertEqual(backend.lacked, 1)
        XCTAssertEqual(flow.access, .serverTooOld)
        XCTAssertTrue(flow.find.requests.isEmpty)
        XCTAssertNil(flow.find.requestsError)

        flow.setQuery("light")
        flow.search()
        await flow.searchSettled()
        XCTAssertEqual(backend.lacked, 2)
    }

    func testASubmittedRequestADetailReadFinishedStaysFinishedWhenAnOlderListLands() async throws {
        let backend = PausableBackend()
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
        let load = await pausedList(backend, flow)

        flow.choose(try title())
        flow.toggleFormat(.audiobook)
        flow.submit([.audiobook])
        await flow.submitSettled()
        XCTAssertEqual(flow.find.requests.map(\.stage), [.queued])

        backend.stored = [open("new-1", .available, at: "2026-12-08T10:00:09Z")]
        flow.startTracking("new-1")
        await flow.trackingSettled()
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])

        backend.release()
        await load.value
        XCTAssertEqual(flow.find.requests.map(\.id), ["new-1"])
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])
        XCTAssertEqual(flow.find.openRequestCount, 0)
    }

    func testAListHeldAcrossADetailReadInTheSameSecondNeverRevivesAFinishedRequest() async {
        let backend = PausableBackend()
        backend.stored = [open("r1", at: "2026-12-08T10:00:00Z")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
        await flow.loadRequests()

        backend.stored = [open("r1", at: "2026-12-08T10:00:05Z")]
        let load = await pausedList(backend, flow)
        backend.stored = [open("r1", .available, at: "2026-12-08T10:00:05Z")]
        flow.startTracking("r1")
        await flow.trackingSettled()
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])

        backend.release()
        await load.value
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])
        XCTAssertEqual(flow.find.openRequestCount, 0)
    }

    func testAFirstListHeldAcrossADetailReadRefetchesTheFinishedRow() async {
        let backend = PausableBackend()
        backend.stored = [open("r1", at: "2026-12-08T10:00:05Z")]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)

        let load = await pausedList(backend, flow)
        XCTAssertTrue(flow.find.requests.isEmpty)

        backend.stored = [open("r1", .available, at: "2026-12-08T10:00:05Z")]
        flow.openRequest(open("r1", at: "2026-12-08T10:00:05Z"))
        flow.startTracking("r1")
        await flow.trackingSettled()
        XCTAssertEqual(flow.track.request?.stage, .available)

        backend.release()
        await load.value
        XCTAssertEqual(flow.find.requests.map(\.id), ["r1"])
        XCTAssertEqual(flow.find.requests.map(\.stage), [.available])
        XCTAssertEqual(flow.find.openRequestCount, 0)
    }

    func testAnOlderDetailPollNeverRevivesAnAcknowledgedCancellation() async {
        for cancelAt in ["2026-12-08T10:00:06Z", "2026-12-08T10:00:05Z"] {
            let backend = PausableBackend()
            let queued = open("r1", .queued, at: "2026-12-08T10:00:05Z")
            backend.stored = [queued]
            backend.cancelUpdatedAt = cancelAt
            let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
            await flow.loadRequests()

            flow.openRequest(queued)
            backend.pauseNextCancel = true
            let cancelling = Task { await flow.cancelRequest() }
            for _ in 0 ..< 1_000 where !backend.cancelPaused { await Task.yield() }
            XCTAssertTrue(backend.cancelPaused)

            flow.stopTracking()
            flow.openRequest(queued)
            backend.pauseNextDetail = true
            flow.startTracking("r1")
            for _ in 0 ..< 1_000 where !backend.detailPaused { await Task.yield() }
            XCTAssertTrue(backend.detailPaused)

            backend.releaseCancel()
            await cancelling.value
            XCTAssertEqual(flow.find.requests.map(\.stage), [.failed])
            XCTAssertEqual(flow.track.request?.stage, .failed)

            backend.releaseDetail()
            await flow.trackingSettled()
            XCTAssertEqual(flow.find.requests.map(\.stage), [.failed], cancelAt)
            XCTAssertEqual(flow.track.request?.stage, .failed, cancelAt)
            XCTAssertEqual(flow.find.openRequestCount, 0, cancelAt)

            if cancelAt == "2026-12-08T10:00:06Z" {
                backend.stored = [queued]
                flow.startTracking("r1")
                await flow.trackingSettled()
                XCTAssertEqual(flow.find.requests.map(\.stage), [.failed], cancelAt)
                XCTAssertEqual(flow.track.request?.stage, .failed, cancelAt)
                XCTAssertEqual(flow.find.openRequestCount, 0, cancelAt)
            }
        }
    }

    func testACancellationStopsAResumedByIDDetailPollOutsideTheList() async {
        let backend = PausableBackend()
        let queued = open("old-outside", .queued, at: "2026-12-08T10:00:05Z")
        let other = open("other", .downloading, at: "2026-12-08T10:00:05Z")
        backend.stored = [other]
        backend.cancelUpdatedAt = "2026-12-08T10:00:06Z"
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
        await flow.loadRequests()

        backend.stored.append(queued)
        flow.openRequest(queued)
        backend.pauseNextCancel = true
        let cancelling = Task { await flow.cancelRequest() }
        for _ in 0 ..< 1_000 where !backend.cancelPaused { await Task.yield() }
        XCTAssertTrue(backend.cancelPaused)

        flow.openRequest(other)
        backend.pauseNextDetail = true
        flow.startTracking(queued.id)
        XCTAssertNil(flow.track.request)
        for _ in 0 ..< 1_000 where !backend.detailPaused { await Task.yield() }
        XCTAssertTrue(backend.detailPaused)

        backend.releaseCancel()
        await cancelling.value
        XCTAssertEqual(flow.track.request?.id, queued.id)
        XCTAssertEqual(flow.track.request?.stage, .failed)
        XCTAssertEqual(flow.find.requests.map(\.id), [other.id])

        backend.releaseDetail()
        await flow.trackingSettled()
        XCTAssertEqual(flow.track.request?.stage, .failed)
    }

    func testAFreshDetailReadAcceptsASameSecondRetryFromFailedToQueued() async {
        let backend = PausableBackend()
        let failed = open("r1", .failed, at: "2026-12-08T10:00:05Z")
        backend.stored = [failed]
        let flow = FindFlow(backend: backend, pollIntervalNanoseconds: 60_000_000_000)
        await flow.loadRequests()
        flow.openRequest(failed)

        backend.stored = [open("r1", .queued, at: "2026-12-08T10:00:05Z")]
        flow.startTracking("r1")
        for _ in 0 ..< 1_000 where flow.track.request?.stage != .queued { await Task.yield() }
        flow.stopTracking()
        XCTAssertEqual(flow.track.request?.stage, .queued)
        XCTAssertEqual(flow.find.requests.map(\.stage), [.queued])
        XCTAssertEqual(flow.find.openRequestCount, 1)
    }

    func testTheRequestsBadgeCountsOnlyOpenStages() throws {
        let stages: [RequestStage] = [.queued, .searching, .notFound, .awaitingPurchase, .downloading, .processing, .available, .completed, .failed, .unknown]
        for stage in stages {
            var state = FindState()
            state.requests = [open("r", stage)]
            XCTAssertEqual(state.openRequestCount, stage.isOpen ? 1 : 0, "\(stage)")
        }
        let cancelled = try JSONDecoder().decode(RequestItem.self, from: Data(#"{"id":"c","stage":"cancelled","title":"T","book_type":"ebook"}"#.utf8))
        XCTAssertEqual(cancelled.stage, .unknown)
        let ready = RequestItem(id: "ready", stage: .available, title: "T", bookType: .ebook, publicationId: "pub-1")
        XCTAssertTrue(ready.isReady)

        var state = FindState()
        state.requests = [ready, cancelled, open("f", .failed), open("d", .completed)]
        XCTAssertEqual(state.openRequestCount, 0)
        state.requests += [open("q", .queued), open("p", .processing), open("nf", .notFound)]
        XCTAssertEqual(state.openRequestCount, 3)
    }
}
