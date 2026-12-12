import XCTest
@testable import tiled

/// Phase 2: app-level settings (menu-bar icon visibility). Launch-at-login
/// itself goes through SMAppService and isn't unit-testable; the persisted
/// flag is.
final class AppSettingsTests: XCTestCase {
    /// One suite per test, stable across accesses, removed afterwards:
    /// a computed property minted a fresh domain per read and leaked it.
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "tiledTests-\(UUID().uuidString)"
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeSettings() -> (AppSettings, UserDefaults) {
        let defaults = UserDefaults(suiteName: suiteName)!
        return (AppSettings(defaults: defaults), defaults)
    }

    func testFeaturePolicyReadsTheSettingsStoreLive() {
        let (settings, _) = makeSettings()
        let policy = FeaturePolicy(settings: settings)

        settings.reflowEnabled = false
        settings.reflowDirection = .leftmost
        settings.defaultLayout = .sixths
        settings.windowGap = 12

        XCTAssertFalse(policy.reflowEnabled())
        XCTAssertEqual(policy.reflowDirection(), .leftmost)
        XCTAssertEqual(policy.defaultLayout(), .sixths)
        XCTAssertEqual(policy.windowGap(), 12)
    }

    /// The defaults live in one table: a fresh store, a bare policy, and
    /// the tab's starting snapshot all agree.
    func testFeatureSettingsDefaultsAreTheOneTable() {
        let (settings, _) = makeSettings()

        XCTAssertEqual(settings.featureSettings, .defaults)
        XCTAssertEqual(FeaturePolicy().snapshot(), .defaults)
        XCTAssertTrue(FeatureSettings.defaults.titleBarDoubleClickExpand)
        XCTAssertTrue(FeatureSettings.defaults.reflowEnabled)
        XCTAssertEqual(FeatureSettings.defaults.reflowDirection, .rightmost)
        XCTAssertTrue(FeatureSettings.defaults.dragOutEnabled)
        XCTAssertTrue(FeatureSettings.defaults.edgeResizeEnabled)
        XCTAssertEqual(FeatureSettings.defaults.defaultLayout, .quarters)
        XCTAssertEqual(FeatureSettings.defaults.windowGap, 0)
    }

    func testFeatureSettingsRoundTripsThroughTheStore() {
        let (_, defaults) = makeSettings()
        var features = FeatureSettings.defaults
        features.titleBarDoubleClickExpand = false
        features.reflowEnabled = false
        features.reflowDirection = .leftmost
        features.dragOutEnabled = false
        features.edgeResizeEnabled = false
        features.defaultLayout = .sixths
        features.windowGap = 12

        AppSettings(defaults: defaults).featureSettings = features

        XCTAssertEqual(AppSettings(defaults: defaults).featureSettings, features)
    }

    /// The change plan names the immediate work and leaves the next-action
    /// switches alone.
    func testFeatureSettingsChangePlanNamesOnlyTheImmediateWork() {
        let old = FeatureSettings.defaults
        var next = old
        XCTAssertFalse(next.changePlan(from: old).armsTitleBarGesture)
        XCTAssertFalse(next.changePlan(from: old).rederivesGap)
        XCTAssertFalse(next.changePlan(from: old).adoptsDefaultLayout)

        next.titleBarDoubleClickExpand = false
        next.windowGap = 4
        next.defaultLayout = .sixths
        let plan = next.changePlan(from: old)
        XCTAssertTrue(plan.armsTitleBarGesture)
        XCTAssertTrue(plan.rederivesGap)
        XCTAssertTrue(plan.adoptsDefaultLayout)

        XCTAssertTrue(
            next.changePlan(from: nil).armsTitleBarGesture,
            "the first push always arms the tap")
    }

    func testIconVisibleByDefault() {
        let (settings, _) = makeSettings()
        XCTAssertFalse(settings.hideMenuBarIcon)
    }

    func testHideIconPersists() {
        let (_, defaults) = makeSettings()
        AppSettings(defaults: defaults).hideMenuBarIcon = true
        XCTAssertTrue(AppSettings(defaults: defaults).hideMenuBarIcon)
    }

    func testUnhidePersists() {
        let (_, defaults) = makeSettings()
        AppSettings(defaults: defaults).hideMenuBarIcon = true
        AppSettings(defaults: defaults).hideMenuBarIcon = false
        XCTAssertFalse(AppSettings(defaults: defaults).hideMenuBarIcon)
    }

    func testWelcomeShownByDefault() {
        let (settings, _) = makeSettings()
        XCTAssertFalse(settings.didDismissWelcome)
    }

    func testDismissWelcomePersists() {
        let (_, defaults) = makeSettings()
        AppSettings(defaults: defaults).didDismissWelcome = true
        XCTAssertTrue(AppSettings(defaults: defaults).didDismissWelcome)
    }

    func testWelcomeDismissalPersistsAndOnlyGatesTheFirstLaunch() {
        // The flag's own semantics: default un-dismissed, dismissal
        // persists. The reopen path (`showWelcomeAgain`) ignores the flag
        // and is pinned in WelcomeLifecycleTests, not here.
        let (_, defaults) = makeSettings()
        XCTAssertFalse(AppSettings(defaults: defaults).didDismissWelcome)
        AppSettings(defaults: defaults).didDismissWelcome = true
        XCTAssertTrue(AppSettings(defaults: defaults).didDismissWelcome)

        XCTAssertFalse(
            AppLaunchPlan.make(
                isTrusted: true, didDismissWelcome: true, hideMenuBarIcon: false
            ).showsWelcome,
            "a dismissed guide does not reopen on the next launch")
    }

    func testFeatureDefaultsPreserveTheShippedBehavior() {
        let (settings, _) = makeSettings()
        XCTAssertTrue(settings.titleBarDoubleClickExpand)
        XCTAssertTrue(settings.reflowEnabled)
        XCTAssertEqual(settings.reflowDirection, .rightmost)
        XCTAssertTrue(settings.dragOutEnabled)
        XCTAssertTrue(settings.edgeResizeEnabled)
        XCTAssertEqual(settings.defaultLayout, .quarters)
    }

    func testFeatureTogglesPersist() {
        let (_, defaults) = makeSettings()
        let settings = AppSettings(defaults: defaults)
        settings.titleBarDoubleClickExpand = false
        settings.reflowEnabled = false
        settings.dragOutEnabled = false
        settings.edgeResizeEnabled = false

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertFalse(reloaded.titleBarDoubleClickExpand)
        XCTAssertFalse(reloaded.reflowEnabled)
        XCTAssertFalse(reloaded.dragOutEnabled)
        XCTAssertFalse(reloaded.edgeResizeEnabled)
    }

    func testFeatureChoicesPersist() {
        let (_, defaults) = makeSettings()
        let settings = AppSettings(defaults: defaults)
        settings.reflowDirection = .leftmost
        settings.defaultLayout = .sixths

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.reflowDirection, .leftmost)
        XCTAssertEqual(reloaded.defaultLayout, .sixths)
    }

    func testUnknownFeatureRawValuesFallBackToTheDefaults() {
        let (_, defaults) = makeSettings()
        defaults.set("diagonal", forKey: "reflowDirection")
        defaults.set("thirds", forKey: "defaultLayout")

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.reflowDirection, .rightmost)
        XCTAssertEqual(settings.defaultLayout, .quarters)
    }

    /// The tile gap defaults to flush: an install that never visited the
    /// tab keeps the geometry it shipped with.
    func testWindowGapDefaultsToFlush() {
        let (settings, _) = makeSettings()
        XCTAssertEqual(settings.windowGap, 0)
    }

    func testWindowGapPersists() {
        let (_, defaults) = makeSettings()
        AppSettings(defaults: defaults).windowGap = 8

        XCTAssertEqual(AppSettings(defaults: defaults).windowGap, 8)
    }

    /// A stored value outside the supported range is clamped on read *and*
    /// on write, so a hand-edited plist can neither open a gap wider than
    /// any tile nor leave a negative one that would invert every rect.
    func testWindowGapClampsToTheSupportedRange() {
        let (_, defaults) = makeSettings()
        let settings = AppSettings(defaults: defaults)

        settings.windowGap = 400
        XCTAssertEqual(settings.windowGap, AppSettings.windowGapMaximum)

        settings.windowGap = -12
        XCTAssertEqual(settings.windowGap, 0)

        defaults.set(-30, forKey: "windowGap")
        XCTAssertEqual(AppSettings(defaults: defaults).windowGap, 0)
    }

    /// A gap that is not a number at all reads as no gap: the canvas
    /// derives every rect from it, and a NaN would poison the whole grid.
    func testANonNumericWindowGapReadsAsFlush() {
        let (_, defaults) = makeSettings()
        defaults.set("wide", forKey: "windowGap")

        XCTAssertEqual(AppSettings(defaults: defaults).windowGap, 0)
    }
}
