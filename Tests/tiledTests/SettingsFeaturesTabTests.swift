import AppKit
import XCTest

@testable import tiled

/// The Features tab's contract: every switch reflects and writes the shared
/// settings store, the dependent direction control follows the reflow box,
/// the tile-gap stepper reads back what it wrote, and the shell selects the
/// tab by identifier and forwards the change.
final class SettingsFeaturesTabTests: XCTestCase {
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "SettingsFeaturesTabTests-\(UUID().uuidString)"
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: suiteName)!
    }

    private func makeTab() -> (FeaturesTab, AppSettings) {
        let settings = AppSettings(defaults: makeDefaults())
        return (FeaturesTab(settings: settings), settings)
    }

    private func find<T: NSView>(
        _ type: T.Type, identifier: String, in view: NSView
    ) -> T? {
        if let hit = view as? T, hit.identifier?.rawValue == identifier {
            return hit
        }
        for subview in view.subviews {
            if let hit = find(type, identifier: identifier, in: subview) {
                return hit
            }
        }
        return nil
    }

    private func sendAction(of control: NSControl) {
        guard let action = control.action else {
            XCTFail("control has no action")
            return
        }
        NSApp.sendAction(action, to: control.target, from: control)
    }

    /// Every label string in the tab, flattened: the gap row's value
    /// reading is a plain label with no identifier of its own.
    private func allLabels(in view: NSView) -> [String] {
        var found: [String] = []
        if let field = view as? NSTextField, !field.isEditable {
            found.append(field.stringValue)
        }
        for subview in view.subviews { found += allLabels(in: subview) }
        return found
    }

    func testDefaultsShowEveryFeatureOnQuartersAndAGapOfZero() throws {
        let (tab, _) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))

        let titleBar = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-titleBarDoubleClick", in: view))
        let dragOut = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-dragOut", in: view))
        let edgeResize = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-edgeResize", in: view))
        let reflow = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-reflow", in: view))
        let direction = try XCTUnwrap(
            find(NSPopUpButton.self, identifier: "feature-reflowDirection", in: view))
        let layout = try XCTUnwrap(
            find(NSPopUpButton.self, identifier: "feature-defaultLayout", in: view))
        let gap = try XCTUnwrap(
            find(NSStepper.self, identifier: "feature-windowGap", in: view))

        XCTAssertEqual(titleBar.state, .on)
        XCTAssertEqual(dragOut.state, .on)
        XCTAssertEqual(edgeResize.state, .on)
        XCTAssertEqual(reflow.state, .on)
        XCTAssertEqual(direction.indexOfSelectedItem, 0)
        XCTAssertEqual(direction.selectedItem?.title, "Rightmost")
        XCTAssertTrue(direction.isEnabled)
        XCTAssertEqual(layout.indexOfSelectedItem, 0)
        XCTAssertEqual(layout.selectedItem?.title, "Quarters")
        XCTAssertEqual(gap.doubleValue, 0, "a fresh install tiles flush")
        XCTAssertEqual(gap.minValue, 0)
        XCTAssertEqual(gap.maxValue, Double(AppSettings.windowGapMaximum))
        XCTAssertTrue(tab.firstControl === titleBar)
    }

    /// The stepper writes the gap, reads its own value back, and reports a
    /// single change so the delegate can re-derive the tiles on screen.
    func testTheGapStepperWritesTheSettingAndReadsTheValueBack() throws {
        let (tab, settings) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))
        let gap = try XCTUnwrap(
            find(NSStepper.self, identifier: "feature-windowGap", in: view))
        var emitted: [FeatureSettings] = []
        tab.onFeatureChange = { emitted.append($0) }

        gap.doubleValue = 12
        sendAction(of: gap)

        XCTAssertEqual(settings.windowGap, 12)
        XCTAssertEqual(gap.doubleValue, 12)
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(
            emitted.first?.windowGap, 12,
            "the emitted snapshot carries the value the engine will read")
        XCTAssertTrue(
            allLabels(in: view).contains("12 pt"),
            "the row reads the gap beside the stepper")
    }

    /// Stepping past the supported range cannot store a value the engine
    /// would clamp away behind the field's back.
    func testTheGapStepperCannotExceedTheSupportedRange() throws {
        let (tab, settings) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))
        let gap = try XCTUnwrap(
            find(NSStepper.self, identifier: "feature-windowGap", in: view))

        gap.doubleValue = AppSettings.windowGapMaximum + 10
        sendAction(of: gap)

        XCTAssertEqual(settings.windowGap, AppSettings.windowGapMaximum)
        XCTAssertEqual(gap.doubleValue, Double(AppSettings.windowGapMaximum))
    }

    func testToggleWritesTheSettingAndFiresOnce() throws {
        let (tab, settings) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))
        let titleBar = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-titleBarDoubleClick", in: view))
        var changes = 0
        tab.onFeatureChange = { _ in changes += 1 }

        titleBar.performClick(nil)

        XCTAssertEqual(titleBar.state, .off)
        XCTAssertFalse(settings.titleBarDoubleClickExpand)
        XCTAssertEqual(changes, 1)
    }

    func testReflowOffDisablesTheDirectionPopupAndKeepsItsValue() throws {
        let (tab, settings) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))
        let reflow = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-reflow", in: view))
        let direction = try XCTUnwrap(
            find(NSPopUpButton.self, identifier: "feature-reflowDirection", in: view))

        direction.selectItem(at: 1)
        sendAction(of: direction)
        XCTAssertEqual(settings.reflowDirection, .leftmost)

        reflow.performClick(nil)

        XCTAssertFalse(settings.reflowEnabled)
        XCTAssertFalse(direction.isEnabled)
        XCTAssertEqual(direction.indexOfSelectedItem, 1, "the chosen side is retained")

        reflow.performClick(nil)
        XCTAssertTrue(direction.isEnabled)
        XCTAssertEqual(settings.reflowDirection, .leftmost)
    }

    func testLayoutPopupWritesTheChosenLayout() throws {
        let (tab, settings) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))
        let layout = try XCTUnwrap(
            find(NSPopUpButton.self, identifier: "feature-defaultLayout", in: view))
        var changes = 0
        tab.onFeatureChange = { _ in changes += 1 }

        layout.selectItem(at: 1)
        sendAction(of: layout)

        XCTAssertEqual(settings.defaultLayout, .sixths)
        XCTAssertEqual(changes, 1)
    }

    func testLoadValuesReflectsExternalChanges() throws {
        let (tab, settings) = makeTab()
        let view = tab.build(size: NSSize(width: 440, height: 480))
        settings.reflowEnabled = false
        settings.reflowDirection = .leftmost
        settings.defaultLayout = .sixths
        settings.windowGap = 6

        tab.loadValues()

        let reflow = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-reflow", in: view))
        let direction = try XCTUnwrap(
            find(NSPopUpButton.self, identifier: "feature-reflowDirection", in: view))
        let layout = try XCTUnwrap(
            find(NSPopUpButton.self, identifier: "feature-defaultLayout", in: view))
        let gap = try XCTUnwrap(
            find(NSStepper.self, identifier: "feature-windowGap", in: view))
        XCTAssertEqual(reflow.state, .off)
        XCTAssertFalse(direction.isEnabled)
        XCTAssertEqual(direction.indexOfSelectedItem, 1)
        XCTAssertEqual(layout.indexOfSelectedItem, 1)
        XCTAssertEqual(gap.doubleValue, 6)
        XCTAssertTrue(
            allLabels(in: view).contains("6 pt"),
            "the reading follows a value another surface changed")
    }

    func testShellSelectsFeaturesAndForwardsTheChange() throws {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        let controller = SettingsWindowController(
            settings: settings,
            hotkeyStore: HotkeyStore(defaults: defaults),
            defaults: defaults)
        defer { controller.close() }
        var changes = 0
        var emitted: FeatureSettings?
        controller.onFeaturesChange = { features in
            changes += 1
            emitted = features
        }
        controller.show(selecting: .features)

        let content = try XCTUnwrap(controller.window?.contentView)
        let titleBar = try XCTUnwrap(
            find(NSButton.self, identifier: "feature-titleBarDoubleClick", in: content))
        titleBar.performClick(nil)

        XCTAssertEqual(changes, 1)
        XCTAssertFalse(settings.titleBarDoubleClickExpand)
        XCTAssertEqual(
            emitted?.titleBarDoubleClickExpand, false,
            "the shell forwards the snapshot the tab emitted")
        let tabs = try XCTUnwrap(find(NSTabView.self, in: content))
        XCTAssertEqual(
            tabs.selectedTabViewItem?.identifier as? String, "features")
    }

    private func find(_ type: NSTabView.Type, in view: NSView) -> NSTabView? {
        if let tabs = view as? NSTabView { return tabs }
        for subview in view.subviews {
            if let hit = find(type, in: subview) { return hit }
        }
        return nil
    }
}
