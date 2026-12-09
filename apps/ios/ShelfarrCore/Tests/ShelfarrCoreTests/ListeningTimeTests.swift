import Foundation
@testable import ShelfarrCore
import XCTest

final class ListeningTimeTests: XCTestCase {
    private let start = ContinuousClock().now

    func testWholeBookTimeLeftReadsInCompactHoursAndMinutes() {
        XCTAssertEqual(ListeningTime.bookTimeLeft(6 * 3600 + 42 * 60 + 59), "6h 42m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(42 * 60 + 30), "42m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(60), "1m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(2 * 3600 + 59.9), "2h left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(3660), "1h 1m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(120 * 3600 + 300), "120h 5m left")
    }

    func testWholeBookTimeUnderAMinuteNeverReadsAsZero() {
        XCTAssertEqual(ListeningTime.bookTimeLeft(59.999), "< 1m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(0), "< 1m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(-5), "< 1m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(.nan), "< 1m left")
        XCTAssertEqual(ListeningTime.bookTimeLeft(.infinity), "< 1m left")
    }

    func testSleepTimeRemainingUsesTheMonotonicClockAndEndsAtTheDeadline() {
        XCTAssertNil(ListeningTime.sleepRemaining(endsAt: nil, now: start))
        XCTAssertEqual(ListeningTime.sleepRemaining(endsAt: start.advanced(by: .seconds(900)), now: start), .seconds(900))
        XCTAssertNil(ListeningTime.sleepRemaining(endsAt: start, now: start))
        XCTAssertNil(ListeningTime.sleepRemaining(endsAt: start, now: start.advanced(by: .seconds(3000))))
    }

    func testASleepCountdownStartsOnTheWholeDurationAndNeverShowsZero() {
        XCTAssertEqual(ListeningTime.sleepCountdown(.seconds(900)), "15:00")
        XCTAssertEqual(ListeningTime.sleepCountdown(.milliseconds(899_001)), "15:00")
        XCTAssertEqual(ListeningTime.sleepCountdown(.seconds(899)), "14:59")
        XCTAssertEqual(ListeningTime.sleepCountdown(.milliseconds(41_200)), "0:42")
        XCTAssertEqual(ListeningTime.sleepCountdown(.milliseconds(1)), "0:01")
        XCTAssertEqual(ListeningTime.sleepCountdown(.seconds(3600)), "1:00:00")
        XCTAssertEqual(ListeningTime.sleepCountdown(.milliseconds(3_911_500)), "1:05:12")
        XCTAssertEqual(ListeningTime.sleepCountdown(.seconds(3599)), "59:59")
        XCTAssertEqual(ListeningTime.sleepCountdown(.seconds(Int64(Int32.max) + 100)), "596523:15:47")
        XCTAssertNil(ListeningTime.sleepCountdown(.zero))
        XCTAssertNil(ListeningTime.sleepCountdown(.seconds(-1)))
    }

    func testNextTickLandsExactlyWhenTheShownSecondChanges() {
        let endsAt = start.advanced(by: .milliseconds(900_400))
        for offsetMs in [0, 100, 400, 410, 900, 61_250, 899_900, 900_399] {
            let now = start.advanced(by: .milliseconds(offsetMs))
            let wait = ListeningTime.nextTick(endsAt: endsAt, now: now)
            XCTAssertNotNil(wait)
            guard let wait else { continue }
            XCTAssertGreaterThan(wait, .zero)
            XCTAssertLessThanOrEqual(wait, .seconds(1))
            let before = ListeningTime.sleepRemaining(endsAt: endsAt, now: now).flatMap(ListeningTime.sleepCountdown)
            let justBeforeTick = ListeningTime.sleepRemaining(endsAt: endsAt, now: now.advanced(by: wait - .nanoseconds(1))).flatMap(ListeningTime.sleepCountdown)
            let atTick = ListeningTime.sleepRemaining(endsAt: endsAt, now: now.advanced(by: wait)).flatMap(ListeningTime.sleepCountdown)
            XCTAssertEqual(before, justBeforeTick)
            XCTAssertNotEqual(before, atTick)
        }
        XCTAssertNil(ListeningTime.nextTick(endsAt: start, now: start))
        XCTAssertNil(ListeningTime.nextTick(endsAt: start, now: start.advanced(by: .seconds(5))))
    }
}
