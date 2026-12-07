import Foundation

public struct ListeningCheckpoints: Sendable {
    public static let rewind = 5.0
    public static let interval = 4.0

    private let interval: Double
    private var held: SavedPosition?
    private var lastCheckpointAt: Double?
    private var rewindArmed = false

    public init(interval: Double = ListeningCheckpoints.interval) {
        self.interval = interval
    }

    public mutating func open(_ saved: SavedPosition?, firstTrack: String) -> Double {
        held = saved ?? SavedPosition(assetId: firstTrack, positionSeconds: 0)
        rewindArmed = false
        lastCheckpointAt = nil
        return Self.rewound(saved?.positionSeconds ?? 0)
    }

    public mutating func hold(_ saved: SavedPosition) {
        held = saved
        rewindArmed = false
    }

    public mutating func paused() {
        rewindArmed = true
    }

    public mutating func carriedOn() {
        rewindArmed = false
    }

    public mutating func movedDeliberately() {
        rewindArmed = false
        held = nil
    }

    public mutating func resumed(at current: SavedPosition) -> Double? {
        guard rewindArmed else { return nil }
        rewindArmed = false
        let seconds = current.positionSeconds ?? 0
        let target = Self.rewound(seconds)
        guard millis(target) < millis(seconds) else { return nil }
        if let place = held, place.assetId == current.assetId, millis(place.positionSeconds ?? 0) >= millis(seconds) {
            return nil
        }
        held = current
        return target
    }

    public mutating func isActivity(_ position: SavedPosition) -> Bool {
        guard let place = held else { return true }
        if position.assetId == place.assetId, millis(position.positionSeconds ?? 0) <= millis(place.positionSeconds ?? 0) {
            return false
        }
        held = nil
        return true
    }

    public func due(at elapsed: Double) -> Bool {
        guard let lastCheckpointAt else { return true }
        return elapsed - lastCheckpointAt >= interval
    }

    public mutating func checkpointed(at elapsed: Double) {
        lastCheckpointAt = elapsed
    }

    public static func rewound(_ seconds: Double) -> Double {
        max(0, seconds - rewind)
    }

    private func millis(_ seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let clamped = min(seconds, Double(Int64.max / 1000))
        return Int64((clamped * 1000).rounded())
    }
}

extension JSONValue {
    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }
}
