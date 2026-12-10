import Foundation

public struct ReadAlongSession: Sendable {
    public let manifest: ReadAlongManifest

    public enum Arrival: Sendable, Equatable {
        case resume
        case adopted
    }

    public enum Plan: Sendable, Equatable {
        case fromPage
        case open(ReadAlongManifest.Point, Arrival)
        case resume
        case awaitingPage
    }

    private struct PendingTurn: Sendable, Equatable {
        let id: Int
        let whilePlaying: Bool
    }

    public private(set) var follow: Bool
    public private(set) var suspended = false
    public private(set) var started = false
    public private(set) var playing = false
    public private(set) var finished = false
    public private(set) var highlighted: Int?
    public private(set) var heard: ReadAlongManifest.Point?
    public private(set) var restored: ReadAlongManifest.Point?
    public private(set) var arrival = Arrival.resume
    public private(set) var readSinceHeard = true
    public private(set) var offer: ReadAlongManifest.Point?
    private var followed: Int?
    private var pendingTurn: PendingTurn?
    private var turnCounter = 0

    public init(manifest: ReadAlongManifest, follow: Bool = true) {
        self.manifest = manifest
        self.follow = follow
    }

    public mutating func restore(_ locator: JSONValue?, arrival: Arrival = .resume) {
        let point = manifest.point(from: locator)
        pendingTurn = nil
        restored = point
        heard = point ?? heard
        self.arrival = arrival
        if arrival == .adopted { highlighted = nil; followed = nil }
        readSinceHeard = point == nil || !ReadAlongManifest.isHeard(locator)
    }

    public mutating func consider(audiobook point: ReadAlongManifest.Point?, observedAt audiobookTime: Int64?, ebookObservedAt ebookTime: Int64?, now: Int64 = ActivityTime.now()) {
        offer = nil
        guard let point, let audiobookTime, ActivityTime.isPlausible(audiobookTime, now: now) else { return }
        let ebook = ebookTime.flatMap { ActivityTime.isPlausible($0, now: now) ? $0 : nil }
        guard ebook.map({ audiobookTime > $0 }) ?? true else { return }
        guard point.cue != restored?.cue else { return }
        offer = point
    }

    public mutating func acceptOffer() -> ReadAlongManifest.Point? {
        guard let point = offer else { return nil }
        offer = nil
        pendingTurn = nil
        restored = point
        heard = point
        arrival = .adopted
        highlighted = nil
        followed = nil
        readSinceHeard = false
        suspended = false
        return point
    }

    public mutating func dismissOffer() {
        offer = nil
    }

    public func plan(loaded: Bool) -> Plan {
        if let pendingTurn, !pendingTurn.whilePlaying { return .awaitingPage }
        if let restored, arrival == .adopted, !readSinceHeard { return .open(restored, .adopted) }
        if !loaded {
            if let restored, !readSinceHeard { return .open(restored, arrival) }
            return .fromPage
        }
        if readSinceHeard || finished { return .fromPage }
        return .resume
    }

    public mutating func began() {
        pendingTurn = nil
        started = true
        playing = true
        finished = false
        readSinceHeard = false
        restored = nil
        suspended = false
    }

    public mutating func paused() {
        playing = false
    }

    public mutating func ended() {
        playing = false
        finished = true
    }

    public struct Tick: Sendable, Equatable {
        public let highlight: Int?
        public let changed: Bool
        public let follow: Int?
    }

    public mutating func tick(audio: Int, ms: Int64, playing: Bool) -> Tick {
        self.playing = playing
        if !playing, restored != nil, arrival == .adopted, !readSinceHeard {
            return Tick(highlight: highlighted, changed: false, follow: nil)
        }
        let cue = manifest.cue(at: ms, audio: audio)
        if let reached = manifest.cueReached(at: ms, audio: audio) {
            heard = ReadAlongManifest.Point(audio: audio, ms: ms, cue: reached, exact: true)
        }
        let shown = started ? cue : nil
        let changed = shown != highlighted
        highlighted = shown
        var target: Int?
        if playing, follow, !suspended, let cue, cue != followed {
            followed = cue
            target = cue
        }
        return Tick(highlight: shown, changed: changed, follow: target)
    }

    public enum Turn: Sendable, Equatable {
        case browsing
        case reading
    }

    public mutating func readerTurned() -> Turn {
        apply(whilePlaying: playing)
    }

    public mutating func turnReported() -> Int {
        turnCounter += 1
        pendingTurn = PendingTurn(id: turnCounter, whilePlaying: playing)
        return turnCounter
    }

    public mutating func turnAnswered(_ id: Int, moved: Bool) -> Turn? {
        guard let pending = pendingTurn, pending.id == id else { return nil }
        pendingTurn = nil
        return moved ? apply(whilePlaying: pending.whilePlaying) : nil
    }

    public var awaitingTurn: Bool { pendingTurn != nil }

    public mutating func turnAbandoned() {
        pendingTurn = nil
    }

    private mutating func apply(whilePlaying: Bool) -> Turn {
        if whilePlaying {
            if follow { suspended = true }
            return .browsing
        }
        readSinceHeard = true
        return .reading
    }

    public mutating func returnToNarration() -> Int? {
        if pendingTurn?.whilePlaying == true { pendingTurn = nil }
        suspended = false
        followed = highlighted
        return highlighted ?? heard?.cue
    }

    public mutating func setFollow(_ on: Bool) -> Int? {
        if pendingTurn?.whilePlaying == true { pendingTurn = nil }
        follow = on
        guard on else { return nil }
        suspended = false
        guard playing else { return nil }
        followed = highlighted
        return highlighted
    }

    public mutating func heardCheckpoint(cueReached: Bool) {
        if cueReached { readSinceHeard = false }
    }
}

public struct ReadAlongProgress: Sendable {
    public let manifest: ReadAlongManifest
    public let ebook: ProgressSync
    public let audiobook: ProgressSync?

    public init(manifest: ReadAlongManifest, ebook: ProgressSync, audiobook: ProgressSync?) {
        self.manifest = manifest
        self.ebook = ebook
        self.audiobook = manifest.source == .imported ? audiobook : nil
    }

    public func flush() async {
        await ebook.requestFlush()
        await audiobook?.requestFlush()
    }

    public struct Written: Sendable, Equatable {
        public let ebook: SavedPosition?
        public let audiobook: SavedPosition?
        public let observedAt: Int64
    }

    @discardableResult
    public func checkpoint(audio: Int, ms: Int64, observedAt: Int64, totalProgression: (String) -> Double? = { _ in nil }, flush: Bool) async -> Written {
        var ebookPlace: SavedPosition?
        if let cue = manifest.cueReached(at: ms, audio: audio),
           let locator = manifest.locator(heardAt: ms, audio: audio, totalProgression: totalProgression(manifest.href(ofCue: cue))) {
            ebookPlace = SavedPosition(assetId: manifest.ebookAssetId, locator: locator)
        }
        var audiobookPlace: SavedPosition?
        if audiobook != nil, manifest.audio.indices.contains(audio), let assetId = manifest.audio[audio].assetId {
            audiobookPlace = SavedPosition(assetId: assetId, positionSeconds: Double(max(0, ms)) / 1000)
        }
        var stamp = observedAt
        if ebookPlace != nil { stamp = max(stamp, ActivityTime.next(observedAt, after: await ebook.snapshot().observedAt)) }
        if audiobookPlace != nil, let audiobook { stamp = max(stamp, ActivityTime.next(observedAt, after: await audiobook.snapshot().observedAt)) }
        var ebookNew = false
        if let ebookPlace { ebookNew = await ebook.record(ebookPlace, observedAt: stamp) }
        var audiobookNew = false
        if let audiobookPlace, let audiobook { audiobookNew = await audiobook.record(audiobookPlace, observedAt: stamp) }
        if flush {
            if ebookPlace != nil { await ebook.requestFlush() }
            if audiobookPlace != nil { await audiobook?.requestFlush() }
        } else {
            if ebookNew { await ebook.sendSoon() }
            if audiobookNew { await audiobook?.sendSoon() }
        }
        return Written(ebook: ebookPlace, audiobook: audiobookPlace, observedAt: stamp)
    }
}
