import AppKit

/// One refresh pass's whole presentation model: the menu rows and the
/// status glyph. The halves describe different canvases by design — the
/// menu follows keyboard focus, the glyph follows the cursor — and each
/// half derives its canvas, notice, occupancy, and display name from its
/// own key alone. Equatable so the presenter can diff one value instead
/// of two drifting ones.
struct MenuBarSnapshot: Equatable {
    var menu: MenuModel.Snapshot
    var icon: StatusIcon.Snapshot
}

/// Owns the status item and its menu: the last snapshot rendered, the
/// open-menu deferral, NSMenu construction, and show/hide. The delegate
/// keeps launch, permissions, the settings/hotkey lifecycle, action
/// selectors, and receipt presentation; this type reads the controller
/// and store but never the AX gateway, so a refresh pass resolves the
/// focused key for the menu and the cursor key for the glyph, each
/// exactly once, and derives each view from its own key.
final class MenuBarPresenter: NSObject, NSMenuDelegate {
    /// What one refresh pass must do. Extracted pure because the two
    /// halves are independent, and the hazard is in the ordering: the
    /// icon follows the cursor and the menu follows focus — different
    /// canvases by design — so a cursor move can change the glyph while
    /// leaving the menu snapshot equal. The glyph must therefore drive
    /// its own redraw, never ride the menu diff. An icon change alone
    /// never justifies rebuilding the menu, and an open menu defers
    /// both: rebuilding mid-open flickers or dismisses it, and the
    /// close handler runs a fresh pass.
    struct RefreshPlan: Equatable {
        let redrawIcon: Bool
        let rebuildMenu: Bool
    }

    static func refreshPlan(
        menuChanged: Bool, iconChanged: Bool, menuOpen: Bool
    ) -> RefreshPlan {
        guard !menuOpen else { return RefreshPlan(redrawIcon: false, rebuildMenu: false) }
        return RefreshPlan(redrawIcon: iconChanged, rebuildMenu: menuChanged)
    }

    private let controller: TilingController
    private let hotkeyStore: HotkeyStore
    private let hotkeyService: () -> HotkeyService?
    /// Seeds the cursor display before a pass resolves the glyph's key.
    /// Production asks the live mouse location, because no mouse-move
    /// event may arrive (and event delivery during menu tracking is not
    /// guaranteed); tests inject a counter so every seeding path is
    /// pinned.
    private let seedCursorDisplay: () -> Void
    /// The object carrying the menu's action selectors (the AppDelegate).
    private weak var actionTarget: AnyObject?
    /// The latest receipt's overlay, bounded to the focus and generation it
    /// was presented against.
    private var notices = NoticePresentation()
    private var statusItem: NSStatusItem?
    /// The last snapshot actually rendered. The menu and icon halves are
    /// compared separately so an icon-only change never rebuilds the menu.
    private var lastSnapshot: MenuBarSnapshot?
    /// Fires when a pass observes Accessibility trust flip (either way).
    /// The delegate forwards it to Settings, whose permission rows
    /// otherwise re-probe only when the window is shown: a revoke while
    /// Settings is open would leave the window teaching live combos while
    /// the menu says the app is waiting for permission.
    var onTrustChange: ((Bool) -> Void)?
    /// The trust the last pass observed, so a flip is reported once.
    private var lastTrust: Bool?
    /// The last Accessibility trust answer, reused across passes. Asking
    /// TCC is a synchronous cross-process query, and `refresh` runs on
    /// every runloop tick of a drag-resize, where trust cannot change
    /// between two frames. The events that can change it (app activation,
    /// opening the menu, the permission poll, showing Settings) invalidate
    /// this first.
    private var cachedTrust: Bool?
    private(set) var menuOpen = false

    init(
        controller: TilingController,
        hotkeyStore: HotkeyStore,
        hotkeyService: @escaping () -> HotkeyService?,
        actionTarget: AnyObject,
        seedCursorDisplay: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.hotkeyStore = hotkeyStore
        self.hotkeyService = hotkeyService
        self.actionTarget = actionTarget
        self.seedCursorDisplay = seedCursorDisplay
            ?? { [weak controller] in controller?.noteCursorFromMouseLocation() }
    }

    /// A controller change: the receipt a later action presents is bounded
    /// to the generation after this change, and the menu and glyph refresh.
    func stateDidChange() {
        notices.stateDidChange()
        refresh()
    }

    /// Focus moved: supersede any background receipt. The menu rebuilds
    /// from a fresh snapshot when it opens, and the glyph follows the
    /// cursor, so nothing else refreshes here.
    func focusDidChange() {
        notices.clear()
    }

    /// Presents one action's receipt: the menu carries its notice even when
    /// the action touched a background canvas, then the snapshot refreshes.
    /// The delegate still owns the haptic and the one spoken sentence.
    func present(_ receipt: ActionReceipt) {
        notices.present(receipt, focusedSpace: controller.focusedTilingSpace)
        refresh()
    }

    /// The status button, when the icon is visible: the anchor for the
    /// delegate's VoiceOver announcements.
    var statusButton: NSStatusBarButton? { statusItem?.button }

    var isVisible: Bool { statusItem != nil }

    /// Toggles the menu-bar icon live when the Settings checkbox changes.
    func setIconHidden(_ hidden: Bool) {
        if hidden {
            hideIcon()
        } else {
            showIcon()
        }
    }

    func showIcon() {
        guard statusItem == nil else { return }
        // Seed the cursor display before the first draw: no mouse-move
        // event may have arrived yet, and the glyph must depict the
        // display the cursor is on from the start.
        seedCursorDisplay()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let snapshot = snapshot(
            menu: controller.focusedTilingSpace,
            icon: controller.cursorTilingSpace)
        // Installed before the first paint so every rasterization goes
        // through `draw`, the one place the glyph is rendered.
        statusItem = item
        draw(snapshot.icon)
        item.menu = makeMenu(from: snapshot.menu)
        lastSnapshot = snapshot
        lastTrust = snapshot.menu.isTrusted
        cachedTrust = snapshot.menu.isTrusted
    }

    func hideIcon() {
        guard let item = statusItem else { return }
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
    }

    /// One refresh pass: resolves the focused key for the menu and the
    /// cursor key for the glyph, each exactly once, so a display, focus,
    /// or cursor change landing between the reads can never cross the
    /// halves' canvases.
    func refresh() {
        // Seed the cursor display before resolving the glyph's key. A
        // display change (or a Dock/menu-bar move) while the menu is open
        // fires no cursor event, and the close handler's fresh pass is the
        // only chance to depict the display the pointer actually left for;
        // without the seed the glyph keeps the stale cursor key.
        seedCursorDisplay()
        let snapshot = snapshot(
            menu: controller.focusedTilingSpace,
            icon: controller.cursorTilingSpace)
        // Destructive outcomes stay in the menu (notice + undo row), not
        // on screen: a tiling outcome never pops a panel over the workspace.
        // Rebuilding the menu while it's open flickers or dismisses it;
        // the close handler picks up whatever changed meanwhile.
        //
        // Diff before building: drag-resize fires change callbacks every
        // runloop tick, and the permission poll fires once a second, but
        // the menu only cares about state, warnings, labels, and rows.
        // Building an NSMenu with submenus on every tick is pure waste.
        // Trust is not part of the menu's rendering diff (the permission
        // row is in the row list, but its sentence is not the whole story
        // for Settings), so report a flip on its own: the other surfaces
        // that show trust must be told, not left to their next show().
        // This runs even with no icon: the trust flip is the one thing a
        // hidden-icon pass still owes anyone.
        let flipped = lastTrust.map { $0 != snapshot.menu.isTrusted } ?? false
        lastTrust = snapshot.menu.isTrusted
        if flipped { onTrustChange?(snapshot.menu.isTrusted) }
        // No status item means there is no surface to draw or rebuild: the
        // statusItem-optional comparisons below (`nil == nil`) used to force
        // both halves true forever, so a hidden icon built the whole 17-item
        // NSMenu and rasterized the 22x16 glyph at drag rate, then dropped
        // both. `showIcon` remains the only builder.
        guard statusItem != nil else {
            lastSnapshot = snapshot
            return
        }
        let plan = Self.refreshPlan(
            menuChanged: lastSnapshot?.menu != snapshot.menu || statusItem?.menu == nil,
            iconChanged:
                lastSnapshot?.icon != snapshot.icon || statusItem?.button?.image == nil,
            menuOpen: menuOpen)
        if plan.redrawIcon { draw(snapshot.icon) }
        if plan.rebuildMenu { statusItem?.menu = makeMenu(from: snapshot.menu) }
        // An open menu defers both halves; the close handler runs a fresh
        // pass, so the deferred snapshot must not become the baseline.
        if !menuOpen { lastSnapshot = snapshot }
    }

    /// The cursor moved to another display: redraw only the glyph, which
    /// follows the cursor. The menu follows focus and stays as it is.
    /// An open menu defers, exactly like `refresh`, and `menuDidClose`
    /// catches up.
    func refreshCursorDisplay() {
        guard !menuOpen, statusItem != nil else { return }
        let snapshot = snapshot(
            menu: controller.focusedTilingSpace,
            icon: controller.cursorTilingSpace)
        guard lastSnapshot?.icon != snapshot.icon
            || statusItem?.button?.image == nil
        else { return }
        draw(snapshot.icon)
        lastSnapshot?.icon = snapshot.icon
    }

    /// Builds one presentation snapshot from two already-resolved canvas
    /// keys. Both are direct parameters, not resolvers the caller might
    /// call twice: the menu half derives its canvas, notice, occupancy,
    /// and display name from `focus` alone, the icon half from `cursor`
    /// alone, so a focus or cursor move landing mid-pass can never pair
    /// one canvas's rows with another canvas's glyph.
    func snapshot(menu focus: TilingSpaceKey, icon cursor: TilingSpaceKey) -> MenuBarSnapshot {
        let hotkeys = hotkeyService()
        let reads = MenuReads(
            space: focus,
            controller: controller,
            isTrusted: currentTrust(),
            failedActions: hotkeys?.failedActions ?? [],
            eventTapUnavailable: hotkeys.map { !$0.isEventTapAvailable } ?? false,
            binding: { self.hotkeyStore.binding(for: $0) })
        return MenuBarSnapshot(
            menu: MenuModel.Snapshot(
                reads: reads,
                notice: notices.overlay(
                    canvasNotice: reads.canvas.notice,
                    focusedSpace: focus)),
            icon: Self.iconSnapshot(
                space: cursor,
                canvas: { self.controller.canvas(for: $0) },
                displayName: { self.controller.displayName(for: $0) }))
    }

    /// Builds one icon pass from an already-resolved canvas key. The key is
    /// a direct parameter, not a resolver the caller might call twice, and
    /// both the occupancy map and the spoken display name derive from that
    /// one key, so a cursor move landing mid-pass can never pair one
    /// canvas's glyph with another canvas's name.
    static func iconSnapshot(
        space: TilingSpaceKey,
        canvas: (TilingSpaceKey) -> TilingSpace,
        displayName: (TilingSpaceKey) -> String?
    ) -> StatusIcon.Snapshot {
        let focused = canvas(space)
        return StatusIcon.snapshot(
            layout: focused.state.layout,
            occupants: focused.state.occupants,
            displayName: displayName(space))
    }

    private func draw(_ icon: StatusIcon.Snapshot) {
        iconDraws += 1
        statusItem?.button?.image = StatusIconRenderer.image(for: icon)
    }

    private func makeMenu(from snapshot: MenuModel.Snapshot) -> NSMenu {
        menuBuilds += 1
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        populate(menu, from: snapshot)
        lastBuiltMenu = menu
        return menu
    }

    /// Fills an existing menu from a snapshot. Shared by the build path
    /// (a fresh NSMenu) and the open path (an in-place update), so the two
    /// can never render different rows.
    private func populate(_ menu: NSMenu, from snapshot: MenuModel.Snapshot) {
        menu.removeAllItems()
        for model in MenuModel.items(snapshot: snapshot) {
            menu.addItem(makeItem(model))
        }
    }

    /// Maps one model item onto NSMenuItem: selectors, represented
    /// objects, key equivalents, and submenus, recursively.
    private func makeItem(_ model: MenuModel.Item) -> NSMenuItem {
        if model.isSeparator { return .separator() }
        let item = NSMenuItem(
            title: model.title, action: nil, keyEquivalent: model.keyEquivalent)
        item.isEnabled = model.isEnabled
        if let action = model.action {
            let wiring = AppDelegate.menuWiring(for: action)
            item.action = wiring.selector
            if let represented = wiring.representedObject {
                item.representedObject = represented
            }
            if wiring.targetsSelf {
                item.target = actionTarget
            }
        }
        if let children = model.children {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for child in children {
                submenu.addItem(makeItem(child))
            }
            item.submenu = submenu
        }
        return item
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        // Opening the menu is one of the few moments trust can have
        // flipped since the last pass (the user may have just granted or
        // revoked it), and the menu's own row states it.
        trustMayHaveChanged()
    }

    /// Marks the cached Accessibility answer stale: the caller observed an
    /// event that can flip trust. The next pass re-queries TCC; every other
    /// pass reuses the answer.
    func trustMayHaveChanged() {
        cachedTrust = nil
    }

    /// Test seams: how many NSMenus this presenter has built, how many
    /// glyphs it has rasterized, and the last menu built. A hidden icon
    /// must build and draw neither. The menu is held because a headless
    /// process's status item need not retain it.
    private(set) var menuBuilds = 0
    private(set) var iconDraws = 0
    private(set) var lastBuiltMenu: NSMenu?

    /// The current trust answer, queried at most once per invalidated
    /// pass.
    private func currentTrust() -> Bool {
        if let cachedTrust { return cachedTrust }
        let fresh = controller.isTrusted
        cachedTrust = fresh
        return fresh
    }

    /// Refreshes the rows in place as the menu opens.
    ///
    /// Focus moves with no tiling action at all (click another window,
    /// swipe another Space), and the rows' enabled state, undo title, and
    /// status line all read the focused window; the glyph reads the
    /// cursor's canvas. Nothing else fires on that transition, so the
    /// open is the last point where the menu can still be made to
    /// describe the window the user is looking at. Replacing
    /// `statusItem.menu` here would be too late — AppKit has already
    /// retained the menu it is about to show — so the same menu is
    /// emptied and refilled, which is what this delegate call is for
    /// (menuWillOpen explicitly must not restructure).
    ///
    /// Deliberately not gated on `menuOpen`: AppKit does not document
    /// whether this runs before or after menuWillOpen, and the update must
    /// not depend on that order.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        // The rows state the permission row, so this pass must read the
        // live answer rather than a flag cached during a drag.
        trustMayHaveChanged()
        // Event delivery during menu tracking is not guaranteed to reach
        // the monitors, so seed the cursor display from the live mouse
        // location before resolving the glyph's key.
        seedCursorDisplay()
        // One pair of canvas keys for the whole pass, exactly as
        // `refresh`: resolving each once and handing it to its own half
        // is what keeps the menu and the glyph from describing crossed
        // canvases when a display, focus, or cursor change lands mid-pass.
        let snapshot = snapshot(
            menu: controller.focusedTilingSpace,
            icon: controller.cursorTilingSpace)
        populate(menu, from: snapshot.menu)
        if lastSnapshot?.icon != snapshot.icon || statusItem?.button?.image == nil {
            draw(snapshot.icon)
        }
        lastSnapshot = snapshot
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        refresh()
    }
}
