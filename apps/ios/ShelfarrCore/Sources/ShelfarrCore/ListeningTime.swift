import Foundation

public enum ListeningTime {
    public static func bookTimeLeft(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(max(seconds, 0), Double(Int.max / 2)) : 0
        let minutes = Int(clamped) / 60
        let hours = minutes / 60, rest = minutes % 60
        if minutes < 1 { return "< 1m left" }
        if hours == 0 { return "\(rest)m left" }
        if rest == 0 { return "\(hours)h left" }
        return "\(hours)h \(rest)m left"
    }

    public static func sleepRemaining(endsAt: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Duration? {
        guard let endsAt else { return nil }
        let remaining = now.duration(to: endsAt)
        return remaining > .zero ? remaining : nil
    }

    public static func sleepCountdown(_ remaining: Duration) -> String? {
        guard remaining > .zero else { return nil }
        let (secs, attos) = remaining.components
        let total: Int64 = attos > 0 ? (secs == Int64.max ? Int64.max : secs + 1) : secs
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return "\(hours):\(twoDigits(minutes)):\(twoDigits(seconds))"
        }
        return "\(minutes):\(twoDigits(seconds))"
    }

    public static func nextTick(endsAt: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Duration? {
        let remaining = now.duration(to: endsAt)
        guard remaining > .zero else { return nil }
        let (_, attos) = remaining.components
        if attos > 0 {
            return Duration(secondsComponent: 0, attosecondsComponent: attos)
        }
        return .seconds(1)
    }

    private static func twoDigits(_ value: Int64) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }
}
