import AppKit

/// The tiled Settings window: a thin shell around four tab modules.
/// Owns tab assembly, selection, rebuild, and initial-focus placement;
/// every tab's content, state, and actions live in its own module
/// (WelcomeTab, GeneralTab, FeaturesTab, ShortcutsTab).
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    enum Tab: Int {
        case welcome
        case general
        case features
        case shortcuts
    }

    private let settings: AppSettings
    private let welcomeTab: WelcomeTab
    private let generalTab: GeneralTab
    private let featuresTab: FeaturesTab
    private let shortcutsTab: ShortcutsTab
    private var tabView: NSTabView!

    /// Live Accessibility trust probe, forwarded to both teaching tabs
    /// so the permission warning tracks reality on every build.
    var isTrustedProvider: (() -> Bool)? {
        didSet {
            generalTab.isTrustedProvider = isTrustedProvider
            welcomeTab.isTrustedProvider = isTrustedProvider
            shortcutsTab.isTrustedProvider = isTrustedProvider
        }
    }
    /// Opens the Accessibility permission pane.
    var onOpenAccessibilitySettings: (() -> Void)? {
        didSet {
            generalTab.onOpenAccessibilitySettings = onOpenAccessibilitySettings
            welcomeTab.onOpenAccessibilitySettings = onOpenAccessibilitySettings
            shortcutsTab.onOpenAccessibilitySettings = onOpenAccessibilitySettings
        }
    }
    /// Called when the user toggles "Hide menu bar icon" so the delegate
    /// can remove/restore the status item immediately.
    var onHideIconChange: ((Bool) -> Void)?
    /// Called after any binding change so the delegate can re-register
    /// hotkeys and refresh the menu.
    var onHotkeysChange: (() -> Void)?
    /// Called with the snapshot the Features tab just persisted so the
    /// delegate can push the settings that must land immediately (the
    /// title-bar tap, the tile gap, and the default layout of untouched
    /// canvases). Reflow, drag-out, and edge resizing are read live at
    /// their next use.
    var onFeaturesChange: ((FeatureSettings) -> Void)?
    /// Actions whose global hotkey lost registration (owned by another
    /// app), forwarded to the Shortcuts tab so a cross-app failure
    /// surfaces beside the recorder that accepted the combo, and to
    /// Welcome so the guide never teaches a dead combo.
    var failedActionsProvider: (() -> [HotkeyAction])? {
        didSet {
            shortcutsTab.failedActionsProvider = failedActionsProvider
            welcomeTab.failedActionsProvider = failedActionsProvider
        }
    }
    /// The running hotkey service, forwarded to the Shortcuts tab. An
    /// armed recorder suspends every global registration so its local
    /// key monitor can see a combo Carbon would otherwise consume; every
    /// disarm path resumes. The delegate wires this once, beside the
    /// other hotkey providers.
    var hotkeyServiceProvider: (() -> HotkeyService?)? {
        didSet { shortcutsTab.hotkeyServiceProvider = hotkeyServiceProvider }
    }
    /// Live label of the Settings fallback hotkey (nil when disabled,
    /// unregistered, or hotkeys are not running), forwarded to General so
    /// the hide-icon confirm names the user's actual recovery combo and
    /// never promises a dead one.
    var settingsHotkeyLabelProvider: (() -> String?)? {
        didSet {
            generalTab.settingsHotkeyLabelProvider =
                settingsHotkeyLabelProvider
        }
    }

    /// The hide-icon confirm's recovery sentence, exposed so the provider
    /// forwarding is testable without presenting the modal alert.
    var hideIconRecoveryText: String { generalTab.hideIconRecoveryText }

    /// Test seam: receives each rebuilt Shortcuts view before the shell
    /// installs it in the tab item. The pre-install geometry is what the
    /// tab built for; AppKit then stretches the installed view to the tab's
    /// content rect, which would hide a stale build size.
    var onShortcutsRebuilt: ((NSView) -> Void)?

    /// Test seam: observes every raise before the window is ordered front
    /// and the app activated. Whether that raises a window behind another
    /// app cannot be observed headlessly, so a test pins the call path.
    var onRaise: (() -> Void)?

    init(
        settings: AppSettings,
        hotkeyStore: HotkeyStore = HotkeyStore(),
        defaults: UserDefaults = .standard
    ) {
        self.settings = settings
        self.welcomeTab = WelcomeTab(hotkeyStore: hotkeyStore)
        self.generalTab = GeneralTab(settings: settings)
        self.featuresTab = FeaturesTab(settings: settings)
        // The Shortcuts tab persists its collapsed sections and shortcut
        // park here. Forward the caller's suite so tests never write the
        // xctest host's standard domain.
        self.shortcutsTab = ShortcutsTab(hotkeyStore: hotkeyStore, defaults: defaults)
        super.init(window: Self.makeWindow())
        // The window reports live resizes here so a Shortcuts rebuild uses
        // the size the user actually resized to, not the build-time one.
        window?.delegate = self
        welcomeTab.onDismiss = { [weak self] in self?.dismissWelcome() }
        generalTab.onHideIconChange = { [weak self] in self?.onHideIconChange?($0) }
        generalTab.onShowGuide = { [weak self] in self?.showWelcomeAgain() }
        featuresTab.onFeatureChange = { [weak self] settings in
            self?.onFeaturesChange?(settings)
        }
        welcomeTab.onOpenAccessibilitySettings = { [weak self] in
            self?.onOpenAccessibilitySettings?()
        }
        shortcutsTab.onHotkeysChange = { [weak self] in
            // The delegate reloads the hotkey service here, recomputing
            // failedActions; refresh the guide only after that, so it
            // reads the registration result of the combo just recorded.
            self?.onHotkeysChange?()
            self?.welcomeTab.refreshShortcutInstructions()
        }
        shortcutsTab.onContentRebuilt = { [weak self] view in
            self?.replaceShortcutsView(view)
        }
        window?.contentView?.addSubview(buildTabView(frame: window?.contentView?.bounds ?? .zero))
        loadValues()
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Tiled"
        window.minSize = NSSize(width: 400, height: 300)
        window.center()
        // HIG convention: a settings window reopens where it was left.
        window.setFrameAutosaveName("TiledSettings")
        window.isReleasedWhenClosed = false
        return window
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(selecting tab: Tab = .general) {
        loadValues()
        shortcutsTab.reload()
        selectTab(tab)
        raiseSettings()
        focusInitialControl(for: tab)
    }

    /// Orders Settings front and activates the app. Selecting a tab on an
    /// already-visible window is not a raise by itself: the window can sit
    /// behind another app, so every show and guide-reopen path calls this.
    private func raiseSettings() {
        onRaise?()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activateAsFrontmost()
    }

    /// Selects by identifier: the Welcome tab shifts indices when present,
    /// so raw values are never positions.
    private func selectTab(_ tab: Tab) {
        let id: String
        switch tab {
        case .welcome: id = "welcome"
        case .general: id = "general"
        case .features: id = "features"
        case .shortcuts: id = "shortcuts"
        }
        if let item = tabView.tabViewItems.first(where: { ($0.identifier as? String) == id }) {
            tabView.selectTabViewItem(item)
        }
    }

    /// Keyboard/VoiceOver landing spot per tab: opening Settings must put
    /// focus somewhere deliberate, never wherever AppKit defaults drop it.
    /// Dismissing Welcome returns focus to General's first checkbox.
    private func focusInitialControl(for tab: Tab) {
        switch tab {
        case .welcome:
            // window-nil guard: selectTab no-ops when Welcome isn't in
            // the tab view, so never focus a detached button.
            if let button = welcomeTab.dismissButton, button.window != nil {
                window?.makeFirstResponder(button)
            }
        case .general:
            if let checkbox = generalTab.firstControl {
                window?.makeFirstResponder(checkbox)
            }
        case .features:
            if let checkbox = featuresTab.firstControl {
                window?.makeFirstResponder(checkbox)
            }
        case .shortcuts:
            if let first = shortcutsTab.firstRecorder {
                window?.makeFirstResponder(first)
            }
        }
    }

    /// Index of the Shortcuts tab item, whatever the Welcome tab shifts.
    private var shortcutsItemIndex: Int? {
        tabView.tabViewItems.firstIndex(where: { ($0.identifier as? String) == "shortcuts" })
    }

    // MARK: Layout

    private func buildTabView(frame: NSRect) -> NSTabView {
        let tabs = NSTabView(frame: frame)
        tabs.autoresizingMask = [.width, .height]
        tabView = tabs

        let general = NSTabViewItem(identifier: "general")
        general.label = "General"
        general.view = generalTab.build(size: frame.size)
        tabs.addTabViewItem(general)

        let features = NSTabViewItem(identifier: "features")
        features.label = "Features"
        features.view = featuresTab.build(size: frame.size)
        tabs.addTabViewItem(features)

        let shortcuts = NSTabViewItem(identifier: "shortcuts")
        shortcuts.label = "Shortcuts"
        shortcuts.view = shortcutsView(size: frame.size)
        tabs.addTabViewItem(shortcuts)

        // First-run tab: demonstrates one tiling instead of listing
        // seventeen combos. Removed per launch once dismissed; re-openable
        // from the menu bar menu → Tiled Guide (via a one-shot build override).
        if !settings.didDismissWelcome || forceWelcomeOnce {
            let welcome = NSTabViewItem(identifier: "welcome")
            welcome.label = "Welcome"
            welcome.view = welcomeTab.build(size: frame.size)
            tabs.insertTabViewItem(welcome, at: 0)
        }
        return tabs
    }

    /// Builds the shortcuts content, remembering the size for later
    /// collapse/bulk rebuilds (the tab rebuilds itself on toggle).
    private func shortcutsView(size: NSSize) -> NSView {
        shortcutsTab.buildSize = size
        return shortcutsTab.build(size: size, window: window)
    }

    /// Swaps the Shortcuts tab item's view after a collapse/bulk rebuild.
    private func replaceShortcutsView(_ view: NSView) {
        onShortcutsRebuilt?(view)
        guard let index = shortcutsItemIndex else { return }
        tabView.tabViewItem(at: index).view = view
    }

    /// Reopens the Welcome tab on demand (menu-bar "Tiled Guide" item,
    /// General's "Show Tiled Guide" button). Builds the tab view with Welcome present without clearing
    /// the dismissal flag, so the next launch still opens on General.
    /// When the window is hidden, the tab view is rebuilt first so the
    /// Welcome item exists before selection (selectTab is identifier-safe
    /// and no-ops on a missing tab, never a wrong tab). Every branch raises
    /// the window: "Tiled Guide" must bring Settings forward even when it
    /// is visible but behind another app.
    func showWelcomeAgain() {
        if window?.isVisible != true {
            rebuildTabView(includingWelcome: true)
            loadValues()
            shortcutsTab.reload()
            selectTab(.welcome)
            raiseSettings()
            focusInitialControl(for: .welcome)
            return
        }
        refreshWelcome()
        if tabView.tabViewItems.contains(where: { ($0.identifier as? String) == "welcome" }) {
            selectTab(.welcome)
            raiseSettings()
            focusInitialControl(for: .welcome)
            return
        }
        let frame = window?.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 440, height: 480)
        let welcome = NSTabViewItem(identifier: "welcome")
        welcome.label = "Welcome"
        welcome.view = welcomeTab.build(size: frame.size)
        tabView.insertTabViewItem(welcome, at: 0)
        selectTab(.welcome)
        raiseSettings()
        focusInitialControl(for: .welcome)
    }

    /// Rebuilds the whole tab view (used when opening Welcome onto a
    /// hidden window whose tabs were built without it). Delegates to
    /// buildTabView with a one-shot override: no duplicated tab code.
    private var forceWelcomeOnce = false

    private func rebuildTabView(includingWelcome: Bool) {
        guard let contentView = window?.contentView else { return }
        let frame = contentView.bounds
        for subview in contentView.subviews {
            subview.removeFromSuperview()
        }
        shortcutsTab.reset()
        forceWelcomeOnce = includingWelcome
        contentView.addSubview(buildTabView(frame: frame))
        forceWelcomeOnce = false
    }

    private func dismissWelcome() {
        settings.didDismissWelcome = true
        if let welcome =
            tabView.tabViewItems.first(where: { ($0.identifier as? String) == "welcome" })
        {
            tabView.removeTabViewItem(welcome)
        }
        selectTab(.general)
        // Focus leaves with the removed tab; land it on General's first
        // control instead of wherever AppKit defaults drop it.
        if let checkbox = generalTab.firstControl {
            window?.makeFirstResponder(checkbox)
        }
    }

    /// Re-reads the shared store after an external change (the delegate's
    /// hide-icon recovery) so a visible tab cannot show a stale switch.
    func reloadValues() {
        loadValues()
    }

    private func loadValues() {
        generalTab.loadValues()
        featuresTab.loadValues()
        refreshWelcome()
    }

    /// Re-reads the guide's two live facts: the bindings it teaches and
    /// the permission warning. Every show path goes through here, so a
    /// provider assigned after the tab was built can never leave either
    /// half stale. The permission refresh is silent: opening the guide is
    /// not a trust flip, and the shell announces a real flip from the
    /// selected tab only.
    private func refreshWelcome() {
        welcomeTab.refreshShortcutInstructions()
        welcomeTab.refreshPermissionState(announce: false)
    }

    /// The delegate's permission poll calls this when Accessibility
    /// trust may have flipped, so open windows re-probe immediately
    /// instead of showing a stale warning (or hiding a needed one)
    /// until the next show(). Every tab must update its row, but only the
    /// selected tab speaks: one trust flip is one sentence, not three
    /// queued copies from tabs the user cannot see.
    func permissionStateDidChange() {
        let selected = tabView.selectedTabViewItem?.identifier as? String
        welcomeTab.refreshPermissionState(announce: selected == "welcome")
        generalTab.refreshPermissionState(announce: selected == "general")
        shortcutsTab.refreshPermissionState(announce: selected == "shortcuts")
    }

    /// Tiling has started (the permission grant or a trusted launch): the
    /// first moment global hotkeys can report a registration failure. An
    /// open Settings window must re-read the failure set in the Shortcuts
    /// tab and the guide's live combos now, not only its permission rows;
    /// otherwise a combo refused at start stays unlisted until the window
    /// is reopened.
    func hotkeysDidStart() {
        permissionStateDidChange()
        // Reload recomputes the failure notice and refreshes the recorder
        // rows (including a recorder left armed while permission arrived).
        shortcutsTab.reload()
        welcomeTab.refreshShortcutInstructions()
    }

    /// Keeps the Shortcuts tab's rebuild size current during live resize
    /// (the controller is the window's delegate, set in init); without
    /// this, a collapse/bulk rebuild after resizing would use the size
    /// captured at build time.
    func windowDidResize(_ notification: Notification) {
        if let size = window?.contentView?.bounds.size {
            shortcutsTab.buildSize = size
        }
    }
}
