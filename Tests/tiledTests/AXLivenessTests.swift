import XCTest
import ApplicationServices
@testable import tiled

/// LiveWindowGateway's liveness classification, extracted as a pure
/// function so the death standard is testable without AX elements.
///
/// Regression context, lid close/open: while the display is asleep
/// (lid closed, or the display-sleep leg of a lid cycle), WindowServer
/// answers position reads with `.attributeUnsupported`. Classifying
/// that as death made the 5-second prune timer release every slot, so
/// no tiling survived a laptop lid close/open. Verified on live AX: a
/// display-sleep cycle turns `.success` probes into
/// `.attributeUnsupported` for ~4 of 5 windows at t+2s.
///
/// Regression context, app death: a killed app's windows answer
/// `.cannotComplete` (not `.invalidUIElement`) and used to classify as
/// `.unknown` — which never prunes — so a ghost kept its slot and the
/// status icon kept showing it. Verified live on macOS 26 with the
/// throwaway host app in `tools/repro/dead-app-liveness-probe.swift`.
final class AXLivenessTests: XCTestCase {
    func testSuccessIsAlive() {
        XCTAssertEqual(
            LiveWindowGateway.liveness(
                probeError: .success, appWindowsError: .success, appWindowMatch: true,
                processAlive: true),
            .alive)
        // A window probe that succeeds outranks any process bookkeeping: a
        // pid we cannot resolve is still not evidence against a window
        // that just answered.
        XCTAssertEqual(
            LiveWindowGateway.liveness(
                probeError: .success, appWindowsError: .cannotComplete, appWindowMatch: nil,
                processAlive: false),
            .alive)
    }

    func testAppGoneIsDead() {
        // The app element itself is stale: the app quit, so its windows
        // are gone with it.
        for probeError: AXError in [.invalidUIElement, .attributeUnsupported] {
            XCTAssertEqual(
                LiveWindowGateway.liveness(
                    probeError: probeError, appWindowsError: .invalidUIElement,
                    appWindowMatch: nil, processAlive: false),
                .dead, "\(probeError)")
        }
    }

    func testDeadProcessIsDead() {
        // Regression: a tiled window whose whole application is gone
        // used to keep its slot forever. AX answers for a dead process
        // read `.cannotComplete` — not `.invalidUIElement` — and the old
        // classifier mapped that to `.unknown`, which never prunes, so
        // the status icon kept showing the ghost. A process that no
        // longer exists owns no live window: dead, whatever AX says.
        //
        // Seen live (macOS 26): after SIGKILL of the window's app both
        // the held element and the app's window list returned
        // kAXErrorCannotComplete (-25204) indefinitely, the prune timer
        // ticked every 5s with verdict unknown, and the icon stayed lit
        // for the whole 40s watch.
        for probeError: AXError in [.cannotComplete, .invalidUIElement, .failure] {
            XCTAssertEqual(
                LiveWindowGateway.liveness(
                    probeError: probeError, appWindowsError: .cannotComplete,
                    appWindowMatch: nil, processAlive: false),
                .dead, "\(probeError)")
        }
        // Even the strongest positive app answer cannot resurrect a
        // process that does not exist.
        XCTAssertEqual(
            LiveWindowGateway.liveness(
                probeError: .cannotComplete, appWindowsError: .success,
                appWindowMatch: true, processAlive: false),
            .dead)
    }

    func testNoListedWindowMatchingTheLastFrameIsDead() {
        // The app answers, every listed window's frame reads, and none
        // matches the window's last read frame: it really closed.
        XCTAssertEqual(
            LiveWindowGateway.liveness(
                probeError: .invalidUIElement, appWindowsError: .success,
                appWindowMatch: false, processAlive: true),
            .dead)
    }

    func testTransientProbeFailuresAreNeverDead() {
        // The lid-cycle evidence: while window-level probes fail
        // (.invalidUIElement on held refs, .attributeUnsupported on fresh
        // refs), the app element keeps answering `.success` — but element
        // identity is useless there (a held ref stops comparing equal to
        // the app's fresh ref for the same window, observed live as
        // `listed=no`), so confirmation is geometric: a listed frame
        // matching the last read frame means alive, and undeterminable
        // membership (frame reads failing mid-teardown) is a maybe. A
        // maybe never untiles.
        let probeErrors: [AXError] = [
            .invalidUIElement, .attributeUnsupported, .cannotComplete,
            .failure, .apiDisabled, .noValue, .notImplemented,
        ]
        for probeError in probeErrors {
            XCTAssertEqual(
                LiveWindowGateway.liveness(
                    probeError: probeError, appWindowsError: .success,
                    appWindowMatch: true, processAlive: true),
                .unknown, "\(probeError): a matching frame is membership, not death")
            XCTAssertEqual(
                LiveWindowGateway.liveness(
                    probeError: probeError, appWindowsError: .success,
                    appWindowMatch: nil, processAlive: true),
                .unknown, "\(probeError): undeterminable match is a maybe")
            XCTAssertEqual(
                LiveWindowGateway.liveness(
                    probeError: probeError, appWindowsError: .cannotComplete,
                    appWindowMatch: nil, processAlive: true),
                .unknown, "\(probeError): unanswerable app is a maybe")
        }
    }

    func testProcessProbe() {
        // The live signal behind `processAlive`: our own pid exists, a
        // pid past the system's pid space does not, and launchd exists
        // but refuses the signal (EPERM) — which must not read as death.
        XCTAssertTrue(LiveWindowGateway.processExists(getpid()))
        XCTAssertFalse(
            LiveWindowGateway.processExists(999_999),
            "a pid past the system's pid space is not a live process")
        XCTAssertTrue(
            LiveWindowGateway.processExists(1), "launchd exists but is not signallable: EPERM is not death")
    }

    // MARK: A moved listed frame is membership

    /// The window the app still lists has moved or rescaled (lid sleep,
    /// display-mode change) while its own probe transiently fails. Its
    /// frame no longer matches the baseline, but the app naming the window
    /// is membership, not death: the verdict is not `.dead`. (A failed
    /// probe is never asserted `.alive`; membership only lifts it out of
    /// death.) The stale baseline is refreshed to where the app now
    /// reports the window.
    func testListedWindowAtAMovedFrameIsNotDead() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        let moved = CGRect(x: 40, y: 60, width: 700, height: 500)
        let pass = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .invalidUIElement, frame: nil),
            baseline: baseline,
            appAnswer: LiveWindowGateway.AppWindowAnswer(
                appWindowsError: .success, listedFrames: [moved], processAlive: true,
                identityListed: true, identityFrame: moved))
        XCTAssertEqual(
            pass.verdict, .unknown,
            "the app still lists the window: a moved frame is membership, not death")
        XCTAssertEqual(
            pass.baseline, moved,
            "the successful listing refreshes the baseline to the window's new frame")
    }

    /// A successful probe is the baseline's one chance to catch up with a
    /// window nothing else re-reads (unregistered move notifications): the
    /// verdict is alive and the cached baseline becomes the probed frame.
    /// A frame that will not read keeps the old baseline — a maybe, never
    /// a reset to nothing.
    func testSuccessfulProbeRefreshesTheFrameBaseline() {
        let stale = CGRect(x: 0, y: 0, width: 400, height: 300)
        let moved = CGRect(x: 300, y: 200, width: 400, height: 300)
        let appAnswer = LiveWindowGateway.AppWindowAnswer(
            appWindowsError: .cannotComplete, listedFrames: [], processAlive: true,
            identityListed: false, identityFrame: nil)
        let pass = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .success, frame: moved),
            baseline: stale, appAnswer: appAnswer)
        XCTAssertEqual(pass.verdict, .alive)
        XCTAssertEqual(
            pass.baseline, moved,
            "a successful probe refreshes the baseline to where the window is now")

        let unreadable = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .success, frame: nil),
            baseline: stale, appAnswer: appAnswer)
        XCTAssertEqual(
            unreadable.baseline, stale,
            "an unreadable probe frame leaves the baseline alone")
    }

    /// The point of the refresh: the next failed probe compares against the
    /// frame the window is at now, not the one it left — so the geometry
    /// fallback matches even when element identity does not.
    func testRefreshedBaselineFeedsTheNextComparison() {
        let start = CGRect(x: 0, y: 0, width: 400, height: 300)
        let moved = CGRect(x: 300, y: 200, width: 400, height: 300)
        let first = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .success, frame: moved),
            baseline: start,
            appAnswer: LiveWindowGateway.AppWindowAnswer(
                appWindowsError: .cannotComplete, listedFrames: [], processAlive: true,
                identityListed: false, identityFrame: nil))
        XCTAssertEqual(first.baseline, moved, "the successful probe refreshes the baseline")

        let second = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .invalidUIElement, frame: nil),
            baseline: first.baseline,
            appAnswer: LiveWindowGateway.AppWindowAnswer(
                appWindowsError: .success, listedFrames: [moved], processAlive: true,
                identityListed: false, identityFrame: nil))
        XCTAssertEqual(
            second.verdict, .unknown,
            "the listed frame matches the refreshed baseline: a maybe, never death")
    }

    /// Genuine death is unaffected: the app answered with a complete list
    /// and the window is not on it. Neither an empty list nor a list whose
    /// frames all read and miss the baseline is membership.
    func testAbsentWindowIsDead() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        let elsewhere = CGRect(x: 900, y: 900, width: 400, height: 300)
        let absentFromOthers = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .invalidUIElement, frame: nil),
            baseline: baseline,
            appAnswer: LiveWindowGateway.AppWindowAnswer(
                appWindowsError: .success, listedFrames: [elsewhere], processAlive: true,
                identityListed: false, identityFrame: nil))
        XCTAssertEqual(
            absentFromOthers.verdict, .dead,
            "the app answered, every listed frame read, and none is the window")

        let absentFromEmpty = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .invalidUIElement, frame: nil),
            baseline: baseline,
            appAnswer: LiveWindowGateway.AppWindowAnswer(
                appWindowsError: .success, listedFrames: [], processAlive: true,
                identityListed: false, identityFrame: nil))
        XCTAssertEqual(
            absentFromEmpty.verdict, .dead,
            "the app lists no windows at all: the window is really gone")
    }

    /// The within-a-point tolerance is inclusive at its boundary. A
    /// window whose app rounded one edge by exactly a point is still the
    /// same window: the old exclusive comparison read that rounding as
    /// absence and confirmed death for a live window.
    func testExactlyOnePointOfDriftIsStillMembership() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        let drifted = CGRect(x: 1, y: 0, width: 400, height: 300)
        let pass = LiveWindowGateway.livenessPass(
            probe: LiveWindowGateway.LivenessProbe(error: .invalidUIElement, frame: nil),
            baseline: baseline,
            appAnswer: LiveWindowGateway.AppWindowAnswer(
                appWindowsError: .success, listedFrames: [drifted], processAlive: true,
                identityListed: false, identityFrame: nil))
        XCTAssertEqual(
            pass.verdict, .unknown,
            "one point of rounding is the same window: a maybe, never death")
        XCTAssertEqual(
            pass.baseline, baseline,
            "the identity did not name the window, so no baseline refresh")
    }

    // MARK: Bounded failed-probe fan-out (TO-01)

    /// A failed probe used to read every listed window's frame: two
    /// synchronous main-thread AX round trips per window, each bounded only
    /// by its own messaging timeout, so a hung app's answers multiplied
    /// into a frozen main loop. A responsive app's whole list is read
    /// (absence must stay provable, or every closed window of a busy app
    /// parks its slot as an unprunable "unknown").
    func testAFailedProbeReadsTheWholeListWhileTheAppAnswers() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        let clock = Date(timeIntervalSince1970: 0)
        var reads: [Int] = []
        let answers = LiveWindowGateway.listedFrameAnswers(
            count: 120, identityIndex: nil, baseline: baseline, now: { clock },
            read: { index in
                reads.append(index)
                return CGRect(
                    x: CGFloat(index + 1) * 500, y: 0, width: 400, height: 300)
            })

        XCTAssertEqual(reads.count, 120, "a prompt app is read whole")
        XCTAssertEqual(answers.listedFrames.count, 120)
        XCTAssertEqual(
            LiveWindowGateway.appWindowMatch(
                baseline: baseline, listedFrames: answers.listedFrames,
                identityListed: false),
            false,
            "every frame read and none matched: the window is really gone")
        XCTAssertNil(answers.identityFrame)
    }

    /// A hung app's reads each take the AX timeout. The budget stops the
    /// fan-out, and the windows it never reached stay undeterminable, so
    /// the pass can never prove a live window absent from partial silence.
    func testAFailedProbeStopsAtTheReadBudget() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        var clock = Date(timeIntervalSince1970: 0)
        var reads = 0
        let answers = LiveWindowGateway.listedFrameAnswers(
            count: 120, identityIndex: nil, baseline: baseline,
            now: {
                // Every read spends 0.6 s: the timeout a hung app imposes.
                defer { clock = clock.addingTimeInterval(0.6) }
                return clock
            },
            read: { _ in
                reads += 1
                return CGRect(x: 900, y: 0, width: 400, height: 300)
            })

        XCTAssertLessThanOrEqual(
            reads, 2,
            "the fan-out stops once the budget is spent (\(reads) reads)")
        XCTAssertEqual(answers.listedFrames.count, 120, "one entry per listed window")
        XCTAssertNil(answers.listedFrames[119], "an unread window is undeterminable")
        XCTAssertNil(
            LiveWindowGateway.appWindowMatch(
                baseline: baseline, listedFrames: answers.listedFrames,
                identityListed: false),
            "a partial list cannot prove the window absent")
    }

    /// A list short enough to read inside the budget keeps the exact
    /// geometry answer, death included.
    func testAShortListIsStillReadWholeSoAbsenceStillReadsDead() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        let elsewhere = CGRect(x: 900, y: 900, width: 400, height: 300)
        let clock = Date(timeIntervalSince1970: 0)
        var reads = 0
        let answers = LiveWindowGateway.listedFrameAnswers(
            count: 2, identityIndex: nil, baseline: baseline, now: { clock },
            read: { _ in
                reads += 1
                return elsewhere
            })

        XCTAssertEqual(reads, 2)
        XCTAssertEqual(
            LiveWindowGateway.appWindowMatch(
                baseline: baseline, listedFrames: answers.listedFrames,
                identityListed: false),
            false, "both frames read and neither matched: the window is gone")
    }

    /// A window the app lists by identity needs no geometry for
    /// membership: only its own frame is read, once, and reused for the
    /// baseline.
    func testIdentityListedWindowReadsOnlyItsOwnFrame() {
        let baseline = CGRect(x: 0, y: 0, width: 400, height: 300)
        let moved = CGRect(x: 900, y: 900, width: 400, height: 300)
        let clock = Date(timeIntervalSince1970: 0)
        var reads: [Int] = []
        let answers = LiveWindowGateway.listedFrameAnswers(
            count: 40, identityIndex: 7, baseline: baseline, now: { clock },
            read: { index in
                reads.append(index)
                return moved
            })

        XCTAssertEqual(reads, [7], "one read pair, not 40, plus a duplicate")
        XCTAssertEqual(answers.listedFrames.count, 40)
        XCTAssertEqual(answers.identityFrame, moved)
        XCTAssertEqual(answers.listedFrames[7], moved)
        XCTAssertEqual(
            LiveWindowGateway.appWindowMatch(
                baseline: baseline, listedFrames: answers.listedFrames,
                identityListed: true),
            true)
    }

    /// No baseline means no comparison to make, so a failed probe reads
    /// nothing at all.
    func testNoBaselineReadsNoListedFrames() {
        var reads = 0
        let clock = Date(timeIntervalSince1970: 0)
        let answers = LiveWindowGateway.listedFrameAnswers(
            count: 9, identityIndex: nil, baseline: nil, now: { clock },
            read: { _ in
                reads += 1
                return .zero
            })

        XCTAssertEqual(reads, 0)
        XCTAssertTrue(answers.listedFrames.isEmpty)
        XCTAssertNil(answers.identityFrame)
    }
}
