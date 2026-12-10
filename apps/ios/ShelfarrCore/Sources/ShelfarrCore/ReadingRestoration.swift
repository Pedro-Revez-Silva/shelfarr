import Foundation

public struct ReadingViewport: Sendable, Equatable {
    public struct Resource: Sendable, Equatable {
        public let href: String
        public let progression: ClosedRange<Double>

        public init(href: String, progression: ClosedRange<Double>) {
            self.href = href
            self.progression = progression
        }
    }

    public let resources: [Resource]

    public init(resources: [Resource]) {
        self.resources = resources
    }
}

public struct ReadingObservation: Sendable, Equatable {
    public let locator: JSONValue
    public let viewport: ReadingViewport?

    public init(locator: JSONValue, viewport: ReadingViewport?) {
        self.locator = locator
        self.viewport = viewport
    }
}

public struct ReadingRestoration: Sendable {
    public static let attempts = 2
    public static let attemptTimeout: TimeInterval = 5
    static let epsilon = 1e-6

    public enum Action: Sendable, Equatable {
        case none
        case record
        case correct(target: JSONValue, attempt: Int)
        case settled
        case gaveUp
        case confirm(target: JSONValue)
    }

    private enum Phase: Sendable {
        case beginning
        case awaiting(target: JSONValue)
        case correcting(target: JSONValue, attempt: Int, last: ReadingObservation?)
        case anchored(ReadingObservation, target: JSONValue?, failed: Bool)
        case unanchored(target: JSONValue)
        case confirming(target: JSONValue, attempt: Int, current: ReadingObservation, last: ReadingObservation?, afterGivingUp: Bool)
        case verifying(anchor: ReadingObservation, target: JSONValue, current: ReadingObservation)
        case reading
    }

    private var phase: Phase

    public init(opening locator: JSONValue?) {
        phase = locator.map { .awaiting(target: $0) } ?? .beginning
    }

    public var isCorrecting: Bool {
        switch phase {
        case .correcting: return true
        case let .confirming(_, attempt, _, _, _): return attempt > 0
        default: return false
        }
    }

    public var isVerifying: Bool {
        if case .verifying = phase { return true }
        return false
    }

    public mutating func reopen(at locator: JSONValue?) -> Action {
        guard let locator else { return .none }
        phase = .correcting(target: locator, attempt: 1, last: nil)
        return .correct(target: locator, attempt: 1)
    }

    public mutating func observe(_ current: ReadingObservation) -> Action {
        switch phase {
        case .reading:
            return .record
        case .beginning:
            phase = .anchored(current, target: nil, failed: false)
            return .none
        case let .awaiting(target):
            if Self.isElementTarget(target) {
                if Self.documentShown(target, in: current) {
                    phase = .confirming(target: target, attempt: 0, current: current, last: current, afterGivingUp: false)
                    return .confirm(target: target)
                }
                phase = .correcting(target: target, attempt: 1, last: current)
                return .correct(target: target, attempt: 1)
            }
            if Self.shows(target, in: current) {
                phase = .anchored(current, target: target, failed: false)
                return .settled
            }
            phase = .correcting(target: target, attempt: 1, last: current)
            return .correct(target: target, attempt: 1)
        case let .confirming(target, attempt, _, last, afterGivingUp):
            if Self.documentShown(target, in: current) {
                phase = .confirming(target: target, attempt: attempt, current: current, last: last, afterGivingUp: afterGivingUp)
                return .confirm(target: target)
            }
            if afterGivingUp {
                phase = .anchored(current, target: target, failed: true)
                return .none
            }
            phase = .correcting(target: target, attempt: max(attempt, 1), last: current)
            return attempt == 0 ? .correct(target: target, attempt: 1) : .none
        case let .correcting(target, attempt, _):
            if Self.isElementTarget(target) {
                if Self.documentShown(target, in: current) {
                    phase = .confirming(target: target, attempt: attempt, current: current, last: current, afterGivingUp: false)
                    return .confirm(target: target)
                }
                phase = .correcting(target: target, attempt: attempt, last: current)
                return .none
            }
            if Self.shows(target, in: current) {
                phase = .anchored(current, target: target, failed: false)
                return .settled
            }
            phase = .correcting(target: target, attempt: attempt, last: current)
            return .none
        case let .unanchored(target):
            if Self.isElementTarget(target), Self.documentShown(target, in: current) {
                phase = .confirming(target: target, attempt: 0, current: current, last: current, afterGivingUp: true)
                return .confirm(target: target)
            }
            let shown = Self.shows(target, in: current)
            phase = .anchored(current, target: target, failed: !shown)
            return shown ? .settled : .none
        case let .verifying(anchor, target, _):
            if Self.samePage(anchor, current) {
                phase = .anchored(anchor, target: target, failed: false)
                return .none
            }
            if Self.documentShown(target, in: current) {
                phase = .verifying(anchor: anchor, target: target, current: current)
                return .confirm(target: target)
            }
            phase = .reading
            return .record
        case let .anchored(anchor, target, failed):
            if Self.samePage(anchor, current) { return .none }
            if let target, Self.isElementTarget(target), !failed, Self.documentShown(target, in: current) {
                phase = .verifying(anchor: anchor, target: target, current: current)
                return .confirm(target: target)
            }
            if let target, !Self.isElementTarget(target), Self.shows(target, in: current) {
                phase = .anchored(current, target: target, failed: false)
                return failed ? .settled : .none
            }
            phase = .reading
            return .record
        }
    }

    public mutating func abandonVerification(for observation: ReadingObservation) {
        guard case let .verifying(_, target, current) = phase, current == observation else { return }
        phase = .anchored(current, target: target, failed: true)
    }

    public mutating func elementShown(_ visible: Bool, for observation: ReadingObservation) -> Action {
        if case let .verifying(_, target, current) = phase {
            guard current == observation else { return .none }
            if visible {
                phase = .anchored(current, target: target, failed: false)
                return .none
            }
            phase = .reading
            return .record
        }
        guard case let .confirming(target, attempt, current, _, afterGivingUp) = phase, current == observation else { return .none }
        if visible {
            phase = .anchored(current, target: target, failed: false)
            return .settled
        }
        if afterGivingUp {
            phase = .anchored(current, target: target, failed: true)
            return .none
        }
        if attempt == 0 {
            phase = .correcting(target: target, attempt: 1, last: current)
            return .correct(target: target, attempt: 1)
        }
        phase = .correcting(target: target, attempt: attempt, last: current)
        return .none
    }

    public mutating func timedOut(attempt: Int) -> Action {
        if case let .confirming(target, current, observation, _, false) = phase, current == attempt, current > 0 {
            phase = .correcting(target: target, attempt: current, last: observation)
        }
        guard case let .correcting(target, current, last) = phase, current == attempt else { return .none }
        if attempt < Self.attempts {
            phase = .correcting(target: target, attempt: attempt + 1, last: last)
            return .correct(target: target, attempt: attempt + 1)
        }
        if let last {
            phase = .anchored(last, target: target, failed: true)
        } else {
            phase = .unanchored(target: target)
        }
        return .gaveUp
    }

    public static func isElementTarget(_ target: JSONValue) -> Bool {
        guard target["locations"]?["progression"]?.doubleValue == nil,
              case let .array(fragments)? = target["locations"]?["fragments"],
              case let .string(first)? = fragments.first
        else { return false }
        return !first.isEmpty && !first.contains("=")
    }

    static func documentShown(_ target: JSONValue, in current: ReadingObservation) -> Bool {
        guard let href = target["href"]?.stringValue else { return false }
        if let viewport = current.viewport {
            return viewport.resources.contains { same($0.href, href) }
        }
        return current.locator["href"]?.stringValue.map { same($0, href) } ?? false
    }

    public static func shows(_ target: JSONValue, in current: ReadingObservation) -> Bool {
        guard let href = target["href"]?.stringValue else { return false }
        let progression = target["locations"]?["progression"]?.doubleValue ?? 0
        if let viewport = current.viewport {
            return viewport.resources.contains { resource in
                same(resource.href, href) && within(progression, resource.progression)
            }
        }
        guard let shown = current.locator["href"]?.stringValue, same(shown, href) else { return false }
        let at = current.locator["locations"]?["progression"]?.doubleValue ?? 0
        return abs(at - progression) <= epsilon
    }

    static func within(_ progression: Double, _ range: ClosedRange<Double>) -> Bool {
        guard progression >= range.lowerBound - epsilon else { return false }
        if range.upperBound >= 1 - epsilon { return progression <= 1 + epsilon }
        return progression < range.upperBound - epsilon
    }

    static func samePage(_ anchor: ReadingObservation, _ current: ReadingObservation) -> Bool {
        guard let href = current.locator["href"]?.stringValue,
              let anchored = anchor.locator["href"]?.stringValue,
              same(href, anchored)
        else { return false }
        let at = current.locator["locations"]?["progression"]?.doubleValue ?? 0
        let start = anchor.locator["locations"]?["progression"]?.doubleValue ?? 0
        if abs(at - start) <= epsilon { return true }
        if let range = anchor.viewport?.resources.first(where: { same($0.href, href) })?.progression {
            return within(at, range)
        }
        return false
    }

    public static func same(_ a: String, _ b: String) -> Bool {
        normalized(a) == normalized(b)
    }

    private static func normalized(_ href: String) -> String {
        var path = Substring(href)
        if let cut = path.firstIndex(where: { $0 == "#" || $0 == "?" }) { path = path[..<cut] }
        let trimmed = String(path.drop { $0 == "/" })
        return trimmed.removingPercentEncoding ?? trimmed
    }
}
