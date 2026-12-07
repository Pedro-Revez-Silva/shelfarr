@testable import ShelfarrCore
import XCTest

final class AudioTimelineTests: XCTestCase {
    private func asset(_ timeline: String?) throws -> Asset {
        let field = timeline.map { ",\"audio_timeline\":\($0)" } ?? ""
        let json = "{\"id\":\"t\",\"filename\":\"t.m4b\",\"media_type\":\"audio/mp4\",\"format\":\"m4b\",\"content_url\":\"/c/t\"\(field)}"
        return try JSONDecoder().decode(Asset.self, from: Data(json.utf8))
    }

    private func format(_ seconds: Double) -> String { "\(Int(seconds))s" }

    func testAnOlderServersAssetHasNoTimelineAndDecodesAsBefore() throws {
        let older = try asset(nil)
        XCTAssertNil(older.audioTimeline)
        XCTAssertEqual(older, Asset(id: "t", filename: "t.m4b", mediaType: "audio/mp4", format: "m4b", contentUrl: "/c/t"))
    }

    func testAQualifiedTimelineDecodesOrderedWithBlankTitlesUnnamed() throws {
        let timeline = try asset("""
            {"duration_seconds":600.5,"chapters":[
              {"title":"Two","start_seconds":300,"end_seconds":600.5},
              {"title":" ","start_seconds":0,"end_seconds":300.25}]}
            """).audioTimeline
        XCTAssertEqual(timeline, AudioTimeline(duration: 600.5, chapters: [
            AudioChapter(id: 0, title: nil, start: 0, end: 300.25),
            AudioChapter(id: 1, title: "Two", start: 300, end: 600.5),
        ]))
    }

    func testAnUnknownDurationOrMissingChapterListKeepsWhatIsKnown() throws {
        XCTAssertEqual(
            try asset(#"{"duration_seconds":null,"chapters":[{"title":"A","start_seconds":0,"end_seconds":90}]}"#).audioTimeline,
            AudioTimeline(duration: nil, chapters: [AudioChapter(id: 0, title: "A", start: 0, end: 90)])
        )
        XCTAssertEqual(try asset(#"{"duration_seconds":120}"#).audioTimeline, AudioTimeline(duration: 120, chapters: []))
    }

    func testOneUnusableChapterDiscardsTheServersChaptersButKeepsItsDuration() throws {
        let unusable = [
            #"{"title":"A","start_seconds":-1,"end_seconds":10}"#,
            #"{"title":"A","start_seconds":10,"end_seconds":10}"#,
            #"{"title":"A","start_seconds":"0","end_seconds":10}"#,
            #"{"title":"A","start_seconds":0}"#,
            #"{"title":"A","start_seconds":700,"end_seconds":800}"#,
            #""Chapter""#,
        ]
        for bad in unusable {
            let timeline = try asset(#"{"duration_seconds":600,"chapters":[{"title":"Fine","start_seconds":0,"end_seconds":60},"# + bad + "]}").audioTimeline
            XCTAssertEqual(timeline, AudioTimeline(duration: 600, chapters: []), bad)
        }
    }

    func testAnEndPastTheDurationStopsAtTheDuration() throws {
        let timeline = try asset(#"{"duration_seconds":100,"chapters":[{"title":"A","start_seconds":0,"end_seconds":100.4}]}"#).audioTimeline
        XCTAssertEqual(timeline?.chapters, [AudioChapter(id: 0, title: "A", start: 0, end: 100)])
    }

    func testAMalformedTimelineIsIgnoredAndNeverFailsTheAsset() throws {
        for wire in ["\"soon\"", "[]", "42", #"{"duration_seconds":"600","chapters":{}}"#] {
            let decoded = try asset(wire)
            XCTAssertEqual(decoded.id, "t")
            XCTAssertNil(decoded.audioTimeline?.duration, wire)
            XCTAssertEqual(decoded.audioTimeline?.chapters ?? [], [], wire)
        }
    }

    func testAStoredAssetKeepsItsTimelineThroughARoundTrip() throws {
        let original = try asset(#"{"duration_seconds":60,"chapters":[{"title":"A","start_seconds":0,"end_seconds":60}]}"#)
        let encoded = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(Asset.self, from: encoded), original)
        let bare = try JSONEncoder().encode(try asset(nil))
        XCTAssertFalse(String(decoding: bare, as: UTF8.self).contains("audio_timeline"))
    }

    private let embedded = [
        AudioChapter(id: 0, title: "One", start: 0),
        AudioChapter(id: 1, title: "Two", start: 120),
        AudioChapter(id: 2, title: "Three", start: 300),
    ]

    func testAnEmbeddedChapterEndsWhereTheNextBeginsAndTheLastAtTheTracksEnd() {
        XCTAssertEqual(ChapterTimeline.active(embedded, position: 150, trackDuration: 500), ChapterSpan(chapter: embedded[1], start: 120, end: 300))
        XCTAssertEqual(ChapterTimeline.active(embedded, position: 499, trackDuration: 500), ChapterSpan(chapter: embedded[2], start: 300, end: 500))
        XCTAssertEqual(ChapterTimeline.active(embedded, position: 500, trackDuration: 500), ChapterSpan(chapter: embedded[2], start: 300, end: 500))
        XCTAssertEqual(ChapterTimeline.active(embedded, position: 310, trackDuration: nil), ChapterSpan(chapter: embedded[2], start: 300, end: nil))
    }

    func testAChapterIsEnteredExactlyAtItsStart() {
        XCTAssertEqual(ChapterTimeline.active(embedded, position: 119.999, trackDuration: 500)?.chapter.id, 0)
        XCTAssertEqual(ChapterTimeline.active(embedded, position: 120, trackDuration: 500)?.chapter.id, 1)
    }

    func testAudioBeforeTheFirstChapterOrInAGapBelongsToNoChapter() {
        let spaced = [AudioChapter(id: 0, title: "A", start: 10, end: 60), AudioChapter(id: 1, title: "B", start: 90, end: 120)]
        XCTAssertNil(ChapterTimeline.active(spaced, position: 5, trackDuration: 200))
        XCTAssertNil(ChapterTimeline.active(spaced, position: 70, trackDuration: 200))
        XCTAssertNil(ChapterTimeline.active(spaced, position: 150, trackDuration: 200))
        XCTAssertEqual(ChapterTimeline.active(spaced, position: 100, trackDuration: 200), ChapterSpan(chapter: spaced[1], start: 90, end: 120))
    }

    func testAnEndOverlappingTheNextChapterStopsAtTheNextChapter() {
        let overlapping = [AudioChapter(id: 0, title: "A", start: 0, end: 150), AudioChapter(id: 1, title: "B", start: 120)]
        XCTAssertEqual(ChapterTimeline.active(overlapping, position: 60, trackDuration: 200), ChapterSpan(chapter: overlapping[0], start: 0, end: 120))
    }

    func testChapterElapsedAndRemainingStayInsideTheChapter() {
        let span = ChapterSpan(chapter: embedded[1], start: 120, end: 300)
        XCTAssertEqual(span.elapsed(at: 150), 30)
        XCTAssertEqual(span.remaining(at: 150), 150)
        XCTAssertEqual(span.duration, 180)
        XCTAssertEqual(span.elapsed(at: 100), 0)
        XCTAssertEqual(span.remaining(at: 400), 0)
        XCTAssertEqual(span.title, "Two")
        let untitled = ChapterSpan(chapter: AudioChapter(id: 3, title: nil, start: 0), start: 0, end: nil)
        XCTAssertEqual(untitled.title, "Chapter 4")
        XCTAssertNil(untitled.remaining(at: 10))
    }

    func testWholeBookRemainingNeedsEveryTracksLength() {
        XCTAssertEqual(ChapterTimeline.bookRemaining(trackDurations: [100, 100, 200, 300], trackIndex: 1, position: 60), 540)
        XCTAssertNil(ChapterTimeline.bookRemaining(trackDurations: [100, 100, nil], trackIndex: 1, position: 60))
        XCTAssertEqual(ChapterTimeline.bookRemaining(trackDurations: [nil, 100, 200], trackIndex: 1, position: 60), 240)
        XCTAssertNil(ChapterTimeline.bookRemaining(trackDurations: [100, 0], trackIndex: 0, position: 0))
        XCTAssertEqual(ChapterTimeline.bookRemaining(trackDurations: [100], trackIndex: 0, position: 120), 0)
        XCTAssertNil(ChapterTimeline.bookRemaining(trackDurations: [], trackIndex: 0, position: 0))
    }

    func testGoToTimeReadsMSSAndHMMSSExactly() {
        XCTAssertEqual(GoToTime.parse("0:00"), 0)
        XCTAssertEqual(GoToTime.parse(" 12:34 "), 754)
        XCTAssertEqual(GoToTime.parse("90:00"), 5_400)
        XCTAssertEqual(GoToTime.parse("1:02:03"), 3_723)
        for text in ["", "12", "1:2", "1:60", "1:00:60", "1:60:00", "-1:00", "1:00.5", "a:bc", "1::00", "1:00:00:00", "١:٠٠"] {
            XCTAssertNil(GoToTime.parse(text), text)
        }
    }

    func testGoToTimeInAChapterIsMeasuredFromItsStartAndKeptInsideIt() {
        let chapter = ChapterSpan(chapter: embedded[1], start: 120, end: 300)
        XCTAssertEqual(GoToTime.resolve("0:30", chapter: chapter, trackDuration: 500, format: format), .position(150))
        XCTAssertEqual(GoToTime.resolve("3:00", chapter: chapter, trackDuration: 500, format: format), .position(300))
        XCTAssertEqual(GoToTime.resolve("3:01", chapter: chapter, trackDuration: 500, format: format), .invalid("That's past the end of this chapter (180s)."))
        XCTAssertEqual(GoToTime.resolve("3", chapter: chapter, trackDuration: 500, format: format), .invalid(GoToTime.formatMessage))
    }

    func testGoToTimeInAChapterOfUnknownEndIsBoundedByTheTrack() {
        let open = ChapterSpan(chapter: embedded[2], start: 300, end: nil)
        XCTAssertEqual(GoToTime.resolve("3:20", chapter: open, trackDuration: 500, format: format), .position(500))
        XCTAssertEqual(GoToTime.resolve("3:21", chapter: open, trackDuration: 500, format: format), .invalid("That's past the end of this chapter (200s)."))
        XCTAssertEqual(GoToTime.resolve("20:00", chapter: open, trackDuration: nil, format: format), .position(1_500))
    }

    func testGoToTimeWithoutAChapterIsMeasuredFromTheTracksStart() {
        XCTAssertEqual(GoToTime.resolve("1:02:03", chapter: nil, trackDuration: 4_000, format: format), .position(3_723))
        XCTAssertEqual(
            GoToTime.resolve("1:10:00", chapter: nil, trackDuration: 4_000, format: format),
            .invalid("That's past the end of this audio file (4000s).")
        )
    }

    func testBookPositionAndTrackTitleFormatting() {
        XCTAssertEqual(ChapterTimeline.bookPosition(trackDurations: [600, 1200], trackIndex: 1, position: 90), 690)
        XCTAssertNil(ChapterTimeline.bookPosition(trackDurations: [nil, 1200], trackIndex: 1, position: 90))
        XCTAssertEqual(ChapterTimeline.trackTitle("Chapter 01 - The Boy Who Lived.mp3"), "Chapter 01 - The Boy Who Lived")
        XCTAssertEqual(ChapterTimeline.trackTitle("  Part 2.M4B  "), "Part 2")
        XCTAssertEqual(ChapterTimeline.trackTitle("Prologue"), "Prologue")
        XCTAssertEqual(ChapterTimeline.trackTitle("   "), "")
    }
}
