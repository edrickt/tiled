import Foundation
import XCTest

@testable import tiled

/// The short-lived alive cache: it spares the prune and the action's own
/// resolution a repeated synchronous AX read, but never keeps a dead or
/// unknowable answer past the confirmation rules.
final class LivenessCacheTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private let handle = WindowHandle(id: 7)

    func testAnAliveAnswerHitsWithinTheLifetimeAndExpiresAfterIt() {
        var cache = LivenessCache(lifetime: 1)
        cache.record(.alive, for: handle, at: start)

        XCTAssertTrue(cache.isAlive(handle, at: start))
        XCTAssertTrue(
            cache.isAlive(handle, at: start.addingTimeInterval(0.99)),
            "the same action turn stays inside the lifetime")
        XCTAssertFalse(
            cache.isAlive(handle, at: start.addingTimeInterval(1)),
            "the next prune re-probes")
    }

    func testDeadAndUnknownAnswersAreNeverCached() {
        var cache = LivenessCache(lifetime: 1)

        cache.record(.dead, for: handle, at: start)
        XCTAssertFalse(cache.isAlive(handle, at: start))
        XCTAssertEqual(cache.cachedCount, 0)

        cache.record(.alive, for: handle, at: start)
        XCTAssertTrue(cache.isAlive(handle, at: start))

        cache.record(.unknown, for: handle, at: start)
        XCTAssertFalse(
            cache.isAlive(handle, at: start),
            "a recovered maybe must not inherit the older alive answer")
        XCTAssertEqual(cache.cachedCount, 0)
    }

    func testARecordedAliveAnswerReplacesAnOlderOne() {
        var cache = LivenessCache(lifetime: 1)
        cache.record(.alive, for: handle, at: start)
        let later = start.addingTimeInterval(0.6)

        cache.record(.alive, for: handle, at: later)

        XCTAssertTrue(
            cache.isAlive(handle, at: later.addingTimeInterval(0.9)),
            "the stamp is the latest successful probe, not the first")
    }

    func testForgettingAReleasedBindingDropsItsCachedAnswer() {
        var cache = LivenessCache(lifetime: 60)
        cache.record(.alive, for: handle, at: start)

        cache.forget(handle)

        XCTAssertFalse(cache.isAlive(handle, at: start))
        XCTAssertEqual(cache.cachedCount, 0)
    }
}
