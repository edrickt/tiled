/// User-visible strings for the status menu and action receipts, extracted
/// from `AppDelegate` so the composition rules (pluralization, disabled
/// labels, hotkey-failure warnings) are unit-testable without building
/// AppKit menus or running alerts.
enum MenuText {
    // MARK: Menu titles

    /// Undo title names what returns: the windows the chapter displaced.
    static func undoDisplacementTitle(displacedCount: Int) -> String {
        displacedCount == 1
            ? "Restore 1 Displaced Window" : "Restore \(displacedCount) Displaced Windows"
    }

    /// Bulk-action title names the consequence: restoring every window.
    /// Singular and plural stay symmetric ("Untile 1 Window" / "Untile 3 Windows").
    static func untileAllTitle(count: Int) -> String {
        count == 1 ? "Untile 1 Window" : "Untile \(count) Windows"
    }

    /// The expand toggle's menu row; the combo is user-configurable, so
    /// the label comes from the store. `expandState` names where an
    /// expanded focused window returns: a slot, its pre-expand frame, or
    /// nothing yet.
    static func expandItemTitle(
        label: String?, expandState: ExpandToggleState
    ) -> String {
        let combo = label.map { " · \($0)" } ?? ""
        switch expandState {
        case .expands:
            return "Expand to Fill Screen\(combo)"
        case .returnsToSlot(let slot):
            return "Return to \(SlotPresentation.title(of: slot))\(combo)"
        case .returnsToPreviousFrame:
            return "Return to Previous Frame\(combo)"
        }
    }

    /// The evict row; the combo is user-configurable, so the label comes
    /// from the store. Mirrors the expand row: the shortcut stays in the
    /// title text, since a key equivalent would fire both.
    static func evictItemTitle(label: String?) -> String {
        let combo = label.map { " · \($0)" } ?? ""
        return "Evict Focused Window\(combo)"
    }

    /// Collapses N warnings into one summary row: the menu's first
    /// screenful is the everyday surface, not a troubleshooting essay.
    /// The count carries the severity; "Open Shortcuts…" carries the
    /// door; the full sentences already live in the Shortcuts tab.
    static func warningSummaryTitle(count: Int) -> String {
        count == 1
            ? "⚠ 1 shortcut problem: a combo is taken"
            : "⚠ \(count) shortcut problems: combos are taken"
    }

    /// Carbon's one event tap could not be installed: no global shortcut
    /// can fire, however its own registration answered. Naming a combo
    /// here would blame the wrong subsystem; the recovery is a relaunch,
    /// not a rebind.
    static func eventTapUnavailableWarning() -> String {
        "Global shortcuts are unavailable: the event tap could not be installed. "
            + "Quit and reopen Tiled to try again."
    }

    // MARK: Warnings

    /// A hotkey lost registration. For app actions the sentence names the
    /// action and its recovery path (`registrationRecovery`); for slots
    /// it names the general suspects instead. `label` nil means the
    /// action has no readable binding; no caller passes nil today
    /// (`failedActions` only holds actions that had a key code), but the
    /// defensive sentence keeps a future caller from rendering an empty
    /// label or the self-contradicting “Disabled is already used”.
    static func hotkeyFailureWarning(
        label: String?, title: String, recovery: String? = nil
    ) -> String {
        guard let label else {
            return "The shortcut for “\(title)” could not be registered: it has no hotkey."
        }
        if let recovery {
            return "The \(title) shortcut (\(label)) could not be registered; \(recovery)"
        }
        return "\(label) could not be registered; “\(title)” has no hotkey. "
            + "Another Tiled shortcut or a system shortcut may already use it."
    }

    // MARK: Menu rows

    /// One line of the tiled-windows list: slot, app, and live combo. The
    /// row names the slot the window holds now ("Left Half" in Quarters,
    /// "Left Third" in Sixths); the menu's display header carries the
    /// layout, and the combo comes from the shared physical key.
    static func windowLine(slot: Slot, appName: String?, label: String?) -> String {
        let name = appName ?? "window"
        if let label {
            return "\(SlotPresentation.title(of: slot)) · \(name) (\(label))"
        }
        return "\(SlotPresentation.title(of: slot)) · \(name)"
    }

    /// One clickable equivalent per global hotkey. The row names the tile
    /// it places now, not the physical position: the layout's own section
    /// header supplies the context, and "Left Half" under "Halves" is the
    /// decision the user is making. Disabled keys show no combo.
    static func tileItemTitle(slot: Slot, label: String?) -> String {
        label.map { "\(SlotPresentation.title(of: slot)) · \($0)" }
            ?? SlotPresentation.title(of: slot)
    }

    /// The top-level switch row, named for where it lands. The combo is
    /// user-configurable, so the label comes from the store.
    static func switchLayoutItemTitle(target: LayoutKind, label: String?) -> String {
        let combo = label.map { " · \($0)" } ?? ""
        return "Switch to \(target.title)\(combo)"
    }

    // MARK: Placement receipt announcements (haptic + VoiceOver text)

    static func noFocusedWindowAnnouncement() -> String {
        "No focused window: click a window first."
    }

    /// Untile/evict on a window whose display is no longer attached. The
    /// window server has moved the window onto an attached display, but
    /// its record lives on the kept canvas; writing the floating frame
    /// there would defer forever. The row answers honestly instead of
    /// releasing a slot its window cannot leave.
    static func windowOnDisconnectedDisplayAnnouncement() -> String {
        "That window is on a disconnected display; reconnect it to untile it."
    }

    /// The manage row's "Tile Focused Window Here" when the row's window
    /// lives on a canvas other than the focused window's. Tiling there
    /// would migrate the focused window across a display or Space, which
    /// tiling never does, so the row answers with where that window is
    /// instead of quietly tiling on the focused canvas.
    static func tileHereOnAnotherCanvasAnnouncement() -> String {
        "That window is on another display/Space; tile it there."
    }

    /// The manage row's "Tile Focused Window Here" when its window no
    /// longer holds a slot: there is no slot to place the focused window
    /// into, so the click answers instead of guessing one.
    static func tileHereNoLongerTiledAnnouncement() -> String {
        "That window is no longer tiled; choose a tile from Tile Focused Window."
    }

    /// Pressing undo with an empty stack: no destruction to reverse.
    /// Names the expiry honestly instead of staying silent: the one
    /// surface whose promise is "never silently disagree" must answer
    /// its own keypress.
    static func nothingToUndoAnnouncement() -> String {
        "Nothing to undo: a later change replaced it."
    }

    static func alreadyTiledAnnouncement(slot: Slot) -> String {
        "\(SlotPresentation.title(of: slot)): already there."
    }

    /// A slot key with no slot in the canvas's current layout. Names the
    /// key's position, the layout that owns it, and the live switch combo
    /// (or the menu path when the combo is disabled or unavailable). The
    /// press changes nothing; the sentence is the whole answer.
    static func inertSlotKeyAnnouncement(
        key: SlotKey, layout: LayoutKind, switchLabel: String?
    ) -> String {
        let target = layout.other
        let recovery = switchLabel.map { "Press \($0) to switch to \(target.title)." }
            ?? "Switch to \(target.title) from the Tiled menu."
        return "“\(key.title)” has no slot in \(layout.title). "
            + "It belongs to \(target.title). \(recovery)"
    }

    /// The switch key landed on a canvas already showing `layout`.
    static func alreadyInLayoutAnnouncement(layout: LayoutKind) -> String {
        "Already in \(layout.title)."
    }

    /// The explicit switch's notice. Names the layout and, when windows
    /// were untiled, the count and the recovery path. A zero-window
    /// switch is narrated but promises no undo (there is no chapter).
    static func switchedLayoutNotice(
        layout: LayoutKind, untiled: Int, undoable: Bool
    ) -> String {
        guard untiled > 0 else { return "Switched to \(layout.title)." }
        let noun = untiled == 1 ? "1 window" : "\(untiled) windows"
        let recovery = undoable ? undoRecoveryHint : ""
        return "Switched to \(layout.title) · \(noun) untiled.\(recovery)"
    }

    /// The explicit switch's spoken sentence. It names the untiled count
    /// too: those windows left the screen, and the user needs to hear how
    /// many. Never names a combo the user may not have.
    static func switchedLayoutAnnouncement(layout: LayoutKind, untiled: Int) -> String {
        guard untiled > 0 else { return "Switched to \(layout.title)." }
        let noun = untiled == 1 ? "1 window" : "\(untiled) windows"
        return "Switched to \(layout.title); \(noun) untiled."
    }

    /// The recovery path every notice offers. It names no combo: Undo is
    /// remappable, and a stale literal teaches a key that may do nothing.
    static let undoRecoveryHint = " Undo from the Tiled menu."

    /// Undo's chapter notice. The layout is named when the chapter put it
    /// back, because a switch chapter's whole point is that the previous
    /// layout returned with its windows.
    static func undoDisplacementNotice(
        restored: Int, layoutRestored: LayoutKind?
    ) -> String {
        let windows: String
        switch restored {
        case 0: windows = ""
        case 1: windows = "1 window restored."
        default: windows = "\(restored) windows restored."
        }
        guard let layoutRestored else {
            return windows.isEmpty
                ? "Undid displacement." : "Undid displacement · \(windows)"
        }
        let layout = "back to \(layoutRestored.title)"
        return windows.isEmpty
            ? "Undid displacement · \(layout)."
            : "Undid displacement · \(layout) · \(windows)"
    }

    static func refusedAnnouncement(windowName: String?) -> String {
        "\(windowName ?? "That window") couldn't be tiled: the app refused to resize it."
    }

    /// A reflow survivor could not take the freed cells: its grow write
    /// reported success and the app never moved it. The canvas put the
    /// occupancy back to the slot the window visibly holds, and the freed
    /// cells stay empty. The sentence says what the user lost without
    /// blaming a refusal the app never gave.
    static func growthIgnoredAnnouncement(windowName: String?) -> String {
        "\(windowName ?? "That window") couldn't take the freed space: the app ignored the resize."
    }

    /// A moved window's write reported success and the app never moved
    /// it. A move is not a first placement: the plan keeps the window
    /// tiled, so the sentence narrates the disagreement instead of
    /// claiming a fresh tile landed.
    static func moveIgnoredAnnouncement(windowName: String) -> String {
        "\(windowName) couldn't move: the app ignored the resize."
    }

    static func moveIgnoredAnnouncement(count: Int) -> String {
        count == 1
            ? "That window couldn't move: the app ignored the resize."
            : "\(count) windows couldn't move: their apps ignored the resize."
    }

    /// A ⌥⇧⏎ expand write was refused. Mirrors `refusedAnnouncement` but
    /// names the expand, not a tiling.
    static func expandRefusedAnnouncement(windowName: String?) -> String {
        "\(windowName ?? "That window") couldn't be expanded: the app refused to resize it."
    }

    /// Expanding was refused because the window's frame could not be
    /// read, so there is no geometry to return to on collapse. Nothing
    /// was written and no app refused: the sentence must not blame one.
    static func expandNoFrameAnnouncement() -> String {
        "Couldn't read that window's frame, so it wasn't expanded."
    }

    /// A slot request was refused because the window's live frame could not
    /// be read: no pre-tile frame means no way back when it is untiled. The
    /// app did nothing wrong, so the sentence blames the unreadable frame,
    /// never the app.
    static func tileNoFrameAnnouncement() -> String {
        "Couldn't read that window's frame, so it wasn't tiled."
    }

    /// A canvas shows one full-size window at a time, so the new expansion
    /// waits on the window already covering the layout. Its app refused to
    /// return it to its tile, which leaves the rule unenforceable: nothing
    /// was expanded, and the sentence names the window that would not move.
    static func expandBlockedAnnouncement(windowName: String?) -> String {
        "\(windowName ?? "The full-size window") couldn't return to its tile, so nothing was expanded."
    }

    /// Pressing evict on an untiled window: nothing holds a slot, so the
    /// key answers instead of staying silent: the hotkey path never
    /// no-ops quietly.
    static func nothingToEvictAnnouncement() -> String {
        "That window isn't tiled: nothing to evict."
    }

    /// A write was deferred because its canvas is on a Mission Control
    /// Space the user cannot see. Not a refusal: the intent stands and
    /// reconciles when the Space returns, so the wording promises that
    /// rather than blaming the app.
    static func deferredOffSpaceAnnouncement() -> String {
        "That Space isn't visible yet: the change will apply when you return to it."
    }

    // MARK: Action receipt announcements (one sentence per action)

    /// Evict succeeded: the focused window released its slot.
    static func evictedAnnouncement() -> String {
        "Focused window evicted."
    }

    /// Untile All succeeded on the focused canvas.
    static func untileAllAnnouncement() -> String {
        "All tiled windows restored."
    }

    /// Untile All found no tiled window on the canvas it acts on.
    static func nothingToUntileAnnouncement() -> String {
        "No tiled windows on this canvas."
    }

    /// One window's untile row succeeded; `nil` names the anonymous
    /// fallback rather than an empty sentence.
    static func untileWindowAnnouncement(windowName: String?) -> String {
        "\(windowName ?? "Window") untiled."
    }

    /// One window's untile row found no slot to release.
    static func nothingToUntileWindowAnnouncement() -> String {
        "That window isn't tiled: nothing to untile."
    }

    /// Undo restored the chapter's displaced windows.
    static func undoAnnouncement() -> String {
        "Displaced windows restored."
    }

    /// Undo put the chapter's layout back but no window came with it: the
    /// chapter's windows all closed first. The sentence must not claim
    /// windows were restored.
    static func undoLayoutAnnouncement(layout: LayoutKind) -> String {
        "Layout back to \(layout.title)."
    }

    /// A splitter reset parked the old fractions and re-tiled everyone.
    static func splittersResetAnnouncement() -> String {
        "Splitters reset to even splits."
    }

    /// The parked splitter fractions came back.
    static func splittersRestoredAnnouncement() -> String {
        "Splitters restored to their pre-reset positions."
    }

    /// A splitter action found nothing to change. Unreachable through the
    /// one action today, but the receipt builder always names an outcome.
    static func splittersNothingToDoAnnouncement() -> String {
        "No splitter changes to make."
    }

    /// A sentence about a canvas other than the focused one: the display
    /// name tells the user which display the row describes; the focused
    /// display (or a single display) adds no name because it would
    /// distinguish nothing.
    static func displayQualified(_ error: String, displayName: String?) -> String {
        guard let displayName else { return error }
        return "\(displayName): \(error)"
    }

    /// A background display's canvas refused an untile. The display name
    /// tells the user which display the menu row acted on; the focused
    /// display (or a single display) adds no name because it would
    /// distinguish nothing.
    static func untileWindowRefusalAnnouncement(
        displayName: String?, error: String
    ) -> String {
        displayQualified(error, displayName: displayName)
    }

    // MARK: Restore failures

    /// A window's pre-tile frame could not be restored. Names the window
    /// when there is exactly one, so the reader knows which app refused;
    /// the plural states the count instead of listing names.
    static func restoreFailureMessage(_ failures: [String]) -> String {
        if failures.count == 1 {
            return "Couldn't restore “\(failures[0])”: it may still be sitting in its old tile."
        }
        return "Couldn't restore \(failures.count) windows: they may still be sitting in their old tiles."
    }

    /// Undo found nothing restorable: the chapter's windows all closed
    /// before it ran, so there is no window left to write.
    static let restoreDisplacedWindowsFailure = "Couldn't restore the displaced windows."
}
