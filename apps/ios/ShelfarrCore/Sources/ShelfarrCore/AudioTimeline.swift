import Foundation

public struct AudioChapter: Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String?
    public let start: Double
    public let end: Double?

    public init(id: Int, title: String?, start: Double, end: Double? = nil) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
    }
}

public struct AudioTimeline: Codable, Equatable, Sendable {
    public let duration: Double?
    public let chapters: [AudioChapter]

    public init(duration: Double?, chapters: [AudioChapter]) {
        self.duration = duration
        self.chapters = chapters
    }

    enum CodingKeys: String, CodingKey {
        case duration = "duration_seconds"
        case chapters
    }

    private struct WireChapter: Codable {
        let title: String?
        let start: Double
        let end: Double

        enum CodingKeys: String, CodingKey {
            case title
            case start = "start_seconds"
            case end = "end_seconds"
        }

        init(title: String?, start: Double, end: Double) {
            self.title = title
            self.start = start
            self.end = end
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? nil
            start = try container.decode(Double.self, forKey: .start)
            end = try container.decode(Double.self, forKey: .end)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let declared = (try? container.decodeIfPresent(Double.self, forKey: .duration)) ?? nil
        let duration = declared.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let wire = (try? container.decodeIfPresent([WireChapter].self, forKey: .chapters)) ?? nil
        self.duration = duration
        chapters = wire.flatMap { Self.verified($0, duration: duration) } ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(duration, forKey: .duration)
        let wire = chapters.map { WireChapter(title: $0.title, start: $0.start, end: $0.end ?? $0.start) }
        try container.encode(wire, forKey: .chapters)
    }

    private static func verified(_ wire: [WireChapter], duration: Double?) -> [AudioChapter]? {
        var accepted: [WireChapter] = []
        for chapter in wire {
            guard chapter.start.isFinite, chapter.end.isFinite, chapter.start >= 0, chapter.end > chapter.start else { return nil }
            if let duration, chapter.start >= duration { return nil }
            let title = chapter.title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            accepted.append(WireChapter(title: title, start: chapter.start, end: duration.map { min(chapter.end, $0) } ?? chapter.end))
        }
        var seen = Set<Double>()
        return accepted
            .sorted { $0.start < $1.start }
            .filter { seen.insert($0.start).inserted }
            .enumerated()
            .map { AudioChapter(id: $0.offset, title: $0.element.title, start: $0.element.start, end: $0.element.end) }
    }
}

public struct ChapterSpan: Equatable, Sendable {
    public let chapter: AudioChapter
    public let start: Double
    public let end: Double?

    public init(chapter: AudioChapter, start: Double, end: Double?) {
        self.chapter = chapter
        self.start = start
        self.end = end
    }

    public var title: String { chapter.title ?? "Chapter \(chapter.id + 1)" }
    public var duration: Double? { end.map { $0 - start } }

    public func elapsed(at position: Double) -> Double {
        min(max(position - start, 0), duration ?? .greatestFiniteMagnitude)
    }

    public func remaining(at position: Double) -> Double? {
        guard let end else { return nil }
        return min(max(end - position, 0), end - start)
    }
}

public enum ChapterTimeline {
    public static func span(_ chapters: [AudioChapter], index: Int, trackDuration: Double?) -> ChapterSpan? {
        guard chapters.indices.contains(index) else { return nil }
        let chapter = chapters[index]
        let boundary = chapters.indices.contains(index + 1) ? chapters[index + 1].start : trackDuration
        let end = [chapter.end, boundary].compactMap { $0 }.min().flatMap { $0 > chapter.start ? $0 : nil }
        return ChapterSpan(chapter: chapter, start: chapter.start, end: end)
    }

    public static func active(_ chapters: [AudioChapter], position: Double, trackDuration: Double?) -> ChapterSpan? {
        guard let index = chapters.lastIndex(where: { $0.start <= position }),
              let span = span(chapters, index: index, trackDuration: trackDuration) else { return nil }
        guard let end = span.end else { return span }
        let atTrackEnd = trackDuration.map { end >= $0 } ?? false
        return position < end || atTrackEnd ? span : nil
    }

    public static func bookPosition(trackDurations: [Double?], trackIndex: Int, position: Double) -> Double? {
        guard trackDurations.indices.contains(trackIndex) else { return nil }
        var before = 0.0
        for duration in trackDurations[..<trackIndex] {
            guard let duration, duration > 0 else { return nil }
            before += duration
        }
        return before + max(position, 0)
    }

    public static func bookRemaining(trackDurations: [Double?], trackIndex: Int, position: Double) -> Double? {
        guard trackDurations.indices.contains(trackIndex) else { return nil }
        var known: [Double] = []
        for duration in trackDurations[trackIndex...] {
            guard let duration, duration > 0 else { return nil }
            known.append(duration)
        }
        return max(known[0] - position, 0) + known.dropFirst().reduce(0, +)
    }

    private static let audioExtensions: Set<String> = ["mp3", "m4b", "m4a", "flac", "ogg", "opus", "aac", "wav", "wma", "mp4"]

    public static func trackTitle(_ filename: String) -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let dot = trimmed.lastIndex(of: ".") {
            let ext = trimmed[trimmed.index(after: dot)...].lowercased()
            if audioExtensions.contains(ext) {
                return String(trimmed[..<dot]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }
}

public enum GoToTarget: Equatable, Sendable {
    case position(Double)
    case invalid(String)
}

public enum GoToTime {
    public static let formatMessage = "Enter a time as M:SS or H:MM:SS."

    public static func parse(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { ("0" ... "9").contains($0) } }) else { return nil }
        let leadingLimit = parts.count == 2 ? 4 : 3
        guard parts[0].count <= leadingLimit, parts.dropFirst().allSatisfy({ $0.count == 2 }) else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count, values.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
        return Double(values.reduce(0) { $0 * 60 + $1 })
    }

    public static func resolve(_ text: String, chapter: ChapterSpan?, trackDuration: Double?, format: (Double) -> String) -> GoToTarget {
        guard let offset = parse(text) else { return .invalid(formatMessage) }
        if let chapter {
            let length = chapter.duration ?? trackDuration.map { $0 - chapter.start }
            if let length, offset > length { return .invalid("That's past the end of this chapter (\(format(length))).") }
            return .position(chapter.start + offset)
        }
        if let trackDuration, offset > trackDuration {
            return .invalid("That's past the end of this audio file (\(format(trackDuration))).")
        }
        return .position(offset)
    }
}

public func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let total = Int(min(seconds, Double(Int.max / 2)))
    let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
    return hours > 0
        ? String(format: "%d:%02d:%02d", hours, minutes, rest)
        : String(format: "%d:%02d", minutes, rest)
}
