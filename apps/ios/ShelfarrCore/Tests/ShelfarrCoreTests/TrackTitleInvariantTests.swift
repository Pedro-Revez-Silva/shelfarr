import Foundation
@testable import ShelfarrCore
import XCTest

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class TrackTitleInvariantTests: XCTestCase {
    private let extensions = ["mp3", "MP3", "m4b", "M4a", "flac", "ogg", "opus", "aac", "wav", "wma", "mp4"]

    func testKnownNamesLoseOnlyOneTrailingAudioExtension() {
        XCTAssertEqual(ChapterTimeline.trackTitle("Chapter 1.mp3"), "Chapter 1")
        XCTAssertEqual(ChapterTimeline.trackTitle("Chapter 1.MP3"), "Chapter 1")
        XCTAssertEqual(ChapterTimeline.trackTitle("Part 1.2"), "Part 1.2")
        XCTAssertEqual(ChapterTimeline.trackTitle("Part 1.2.m4b"), "Part 1.2")
        XCTAssertEqual(ChapterTimeline.trackTitle("notes.txt"), "notes.txt")
        XCTAssertEqual(ChapterTimeline.trackTitle("a.mp3.mp3"), "a.mp3")
        XCTAssertEqual(ChapterTimeline.trackTitle("  Track 3.mp3 \t\n"), "Track 3")
        XCTAssertEqual(ChapterTimeline.trackTitle("Track 3 .mp3"), "Track 3")
        XCTAssertEqual(ChapterTimeline.trackTitle(".mp3"), "")
        XCTAssertEqual(ChapterTimeline.trackTitle("mp3"), "mp3")
    }

    func testTitlesAreTrimmedNeverLongerAndIdempotentForOneExtension() {
        var random = SeededGenerator(state: 702)
        let alphabet = Array("abcXYZ 019._-")
        for _ in 0 ..< 2_000 {
            let base = String((0 ..< Int.random(in: 0 ..< 14, using: &random)).map { _ in alphabet.randomElement(using: &random)! })
            let padded = String(repeating: " ", count: Int.random(in: 0 ..< 3, using: &random)) + base
                + String(repeating: " ", count: Int.random(in: 0 ..< 3, using: &random))
            let trimmed = padded.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = ChapterTimeline.trackTitle(padded)
            XCTAssertLessThanOrEqual(title.count, trimmed.count, padded)
            XCTAssertEqual(title, title.trimmingCharacters(in: .whitespacesAndNewlines), padded)

            let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
            if ChapterTimeline.trackTitle(base) == trimmedBase {
                let named = base + "." + extensions.randomElement(using: &random)!
                let once = ChapterTimeline.trackTitle(named)
                XCTAssertEqual(once, trimmedBase, named)
                XCTAssertEqual(ChapterTimeline.trackTitle(once), once, named)
            }
        }
    }

    func testDurationsClampBelowZeroAndKeepCountingHoursPastADay() {
        XCTAssertEqual(formatDuration(0), "0:00")
        XCTAssertEqual(formatDuration(0.4), "0:00")
        XCTAssertEqual(formatDuration(-1), "0:00")
        XCTAssertEqual(formatDuration(-90_000), "0:00")
        XCTAssertEqual(formatDuration(-.infinity), "0:00")
        XCTAssertEqual(formatDuration(.infinity), "0:00")
        XCTAssertEqual(formatDuration(.nan), "0:00")
        XCTAssertEqual(formatDuration(59.9), "0:59")
        XCTAssertEqual(formatDuration(3_599), "59:59")
        XCTAssertEqual(formatDuration(3_600), "1:00:00")
        XCTAssertEqual(formatDuration(86_400), "24:00:00")
        XCTAssertEqual(formatDuration(90_061), "25:01:01")
        XCTAssertEqual(formatDuration(360_000), "100:00:00")

        var random = SeededGenerator(state: 24)
        for _ in 0 ..< 1_000 {
            let seconds = Int.random(in: 0 ..< 400 * 3_600, using: &random)
            let parts = formatDuration(Double(seconds)).split(separator: ":").map { Int($0)! }
            XCTAssertEqual(parts.reduce(0) { $0 * 60 + $1 }, seconds)
            XCTAssertTrue(parts.dropFirst().allSatisfy { (0 ..< 60).contains($0) })
        }
    }
}
