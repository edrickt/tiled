import Carbon.HIToolbox
import Foundation

/// A user-configurable global hotkey: Carbon modifiers + virtual keycode.
/// `keyCode == nil` means the slot is disabled (no hotkey registered).
struct HotkeyBinding: Equatable {
    var modifiers: UInt32
    var keyCode: UInt32?

    init(modifiers: UInt32, keyCode: UInt32?) {
        self.modifiers = modifiers
        self.keyCode = keyCode
    }

    /// The persisted dictionary form shared by the store and both park
    /// namespaces. An entry outside `UInt32`'s range is corrupt: `set`
    /// never writes one, and the conversion traps. Decoding returns nil so
    /// each caller chooses its own fallback (factory default, or "no
    /// parked binding"). A negative key code is the disabled sentinel, not
    /// corrupt.
    init?(storedEntry: [String: Any]) {
        guard let modifiers = storedEntry["modifiers"] as? Int,
            let code = storedEntry["keyCode"] as? Int,
            modifiers >= 0, modifiers <= Int(UInt32.max),
            code <= Int(UInt32.max)
        else { return nil }
        self.init(
            modifiers: UInt32(modifiers), keyCode: code >= 0 ? UInt32(code) : nil)
    }

    var storedEntry: [String: Int] {
        ["modifiers": Int(modifiers), "keyCode": keyCode.map(Int.init) ?? -1]
    }

    /// The combos macOS or this app's own shell owns. They are never
    /// bindable: the recorder passes them through so they keep acting
    /// (Quit, the app switcher, Spotlight, Mission Control), and
    /// `HotkeyStore.apply` refuses them so a hand-edited or corrupt
    /// default cannot register one either. `HotkeyStore.binding(for:)`
    /// refuses them at load time too, so a store written before those
    /// guards existed (1.5.3 captured ⌘Q) falls back to its factory
    /// default instead of registering at launch. Taking ⌘Q from the
    /// whole system with one keystroke is not a tiling decision.
    ///
    /// Deliberately short: the system-wide combos a user reaches for
    /// while a recorder is armed, plus the app shell's own main-menu key
    /// equivalents, each with the action it owns.
    ///
    /// This table is physical-keycode based, so it is not layout-aware:
    /// it sanitizes stored bindings and resolves the non-printable keys
    /// (Tab, Escape, arrows). The recorder judges printable keys through
    /// `systemReservedCharacterCombos`, so a layout substitution cannot
    /// hide a reserved combo from capture.
    private static let systemReservedCombos: [(modifiers: UInt32, keyCode: UInt32)] = [
        (UInt32(cmdKey), UInt32(kVK_ANSI_Q)),  // Quit
        (UInt32(cmdKey), UInt32(kVK_ANSI_W)),  // Close Window
        (UInt32(cmdKey | shiftKey), UInt32(kVK_ANSI_Q)),  // Log Out
        (UInt32(cmdKey | optionKey | shiftKey), UInt32(kVK_ANSI_Q)),  // Log Out now
        (UInt32(cmdKey | controlKey), UInt32(kVK_ANSI_Q)),  // Lock Screen
        (UInt32(cmdKey | optionKey), UInt32(kVK_Escape)),  // Force Quit
        (UInt32(cmdKey), UInt32(kVK_Space)),  // Spotlight
        (UInt32(cmdKey | optionKey), UInt32(kVK_Space)),  // Finder search
        (UInt32(cmdKey | controlKey), UInt32(kVK_Space)),  // Character Viewer
        (UInt32(cmdKey), UInt32(kVK_Tab)),  // App switcher
        (UInt32(cmdKey | shiftKey), UInt32(kVK_Tab)),  // App switcher, backwards
        (UInt32(controlKey), UInt32(kVK_UpArrow)),  // Mission Control
        (UInt32(controlKey), UInt32(kVK_DownArrow)),  // App Exposé
        (UInt32(controlKey), UInt32(kVK_LeftArrow)),  // Space to the left
        (UInt32(controlKey), UInt32(kVK_RightArrow)),  // Space to the right
        (UInt32(cmdKey), UInt32(kVK_ANSI_Grave)),  // Cycle windows
        (UInt32(cmdKey | shiftKey), UInt32(kVK_ANSI_Grave)),  // Cycle backwards
        (UInt32(cmdKey), UInt32(kVK_ANSI_Comma)),  // Settings… (app menu)
        (UInt32(cmdKey), UInt32(kVK_ANSI_H)),  // Hide Tiled (app menu)
    ]

    /// Printable-character reservations: the same combos as
    /// `systemReservedCombos`, keyed by what the key prints instead of its
    /// physical ANSI code. The recorder consults this table for single
    /// printable ASCII characters and never falls back to the keycode for
    /// them: on AZERTY the key that prints q is `kVK_ANSI_A`, so a keycode
    /// comparison would capture ⌘A (which prints a there) while letting
    /// ⌘Q through. `charactersIgnoringModifiers` keeps Shift, so the
    /// shifted punctuation entry accepts both spellings (⇧⌘` arrives as
    /// "~" on a US layout and as "`" where the layout has no shifted
    /// glyph).
    static let systemReservedCharacterCombos: [(modifiers: UInt32, character: Character)] = [
        (UInt32(cmdKey), "q"),  // Quit
        (UInt32(cmdKey), "w"),  // Close Window
        (UInt32(cmdKey | shiftKey), "q"),  // Log Out
        (UInt32(cmdKey | optionKey | shiftKey), "q"),  // Log Out now
        (UInt32(cmdKey | controlKey), "q"),  // Lock Screen
        (UInt32(cmdKey), " "),  // Spotlight
        (UInt32(cmdKey | optionKey), " "),  // Finder search
        (UInt32(cmdKey | controlKey), " "),  // Character Viewer
        (UInt32(cmdKey), "`"),  // Cycle windows
        (UInt32(cmdKey | shiftKey), "`"),  // Cycle backwards, unshifted spelling
        (UInt32(cmdKey | shiftKey), "~"),  // Cycle backwards (⇧⌘` prints ~)
        (UInt32(cmdKey), ","),  // Settings… (app menu)
        (UInt32(cmdKey), "h"),  // Hide Tiled (app menu)
    ]

    /// Whether the printed `character` with `modifiers` is one of
    /// `systemReservedCharacterCombos`. The recorder's layout-aware half;
    /// callers pass a single printable ASCII character, and the comparison
    /// folds case because `charactersIgnoringModifiers` keeps Shift.
    static func isSystemReserved(character: Character, modifiers: UInt32) -> Bool {
        let text = character.lowercased()
        guard text.count == 1, let lowercased = text.first else { return false }
        return systemReservedCharacterCombos.contains {
            $0.modifiers == modifiers && $0.character == lowercased
        }
    }

    /// Whether macOS or the app shell already owns this combo by physical
    /// keycode. This is the load-time guard for legacy or hand-edited
    /// stored bindings, not the recorder's layout-aware check: a legacy
    /// store can hold ⌘Q, but on AZERTY that combo's keycode is
    /// `kVK_ANSI_A`, so the recorder resolves printable keys by character
    /// instead. A disabled binding owns nothing, so it is never reserved.
    var isSystemReserved: Bool {
        guard let keyCode else { return false }
        return Self.systemReservedCombos.contains {
            $0.modifiers == modifiers && $0.keyCode == keyCode
        }
    }

    /// Whether this binding may be registered as a global hotkey. Disabled
    /// is valid. An enabled binding needs at least one of ⌃⌥⌘: a lone
    /// shift is ordinary uppercase typing, and a modifierless key is never
    /// a global shortcut. Reserved system/app-shell combos are excluded.
    /// This is the one predicate every load, record, and park path uses.
    var isRegisterable: Bool {
        guard keyCode != nil else { return true }
        guard modifiers & UInt32(controlKey | optionKey | cmdKey) != 0 else {
            return false
        }
        return !isSystemReserved
    }

    /// Display label, e.g. "⌥⇧U" or "⌃⌥⇧⌘F5". nil when disabled.
    /// Modifiers always render in ⌃⌥⇧⌘ order.
    var label: String? {
        guard let keyCode else { return nil }
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        text += Self.keyLabel(for: keyCode)
        return text
    }

    /// Human-readable keycap for a virtual keycode. Letters render uppercase
    /// (matching the existing ⌥⇧U style); unknown codes fall back to hex so
    /// a binding never renders blank.
    static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: "A"
        case kVK_ANSI_B: "B"
        case kVK_ANSI_C: "C"
        case kVK_ANSI_D: "D"
        case kVK_ANSI_E: "E"
        case kVK_ANSI_F: "F"
        case kVK_ANSI_G: "G"
        case kVK_ANSI_H: "H"
        case kVK_ANSI_I: "I"
        case kVK_ANSI_J: "J"
        case kVK_ANSI_K: "K"
        case kVK_ANSI_L: "L"
        case kVK_ANSI_M: "M"
        case kVK_ANSI_N: "N"
        case kVK_ANSI_O: "O"
        case kVK_ANSI_P: "P"
        case kVK_ANSI_Q: "Q"
        case kVK_ANSI_R: "R"
        case kVK_ANSI_S: "S"
        case kVK_ANSI_T: "T"
        case kVK_ANSI_U: "U"
        case kVK_ANSI_V: "V"
        case kVK_ANSI_W: "W"
        case kVK_ANSI_X: "X"
        case kVK_ANSI_Y: "Y"
        case kVK_ANSI_Z: "Z"
        case kVK_ANSI_0: "0"
        case kVK_ANSI_1: "1"
        case kVK_ANSI_2: "2"
        case kVK_ANSI_3: "3"
        case kVK_ANSI_4: "4"
        case kVK_ANSI_5: "5"
        case kVK_ANSI_6: "6"
        case kVK_ANSI_7: "7"
        case kVK_ANSI_8: "8"
        case kVK_ANSI_9: "9"
        case kVK_ANSI_Minus: "-"
        case kVK_ANSI_Equal: "="
        case kVK_ANSI_LeftBracket: "["
        case kVK_ANSI_RightBracket: "]"
        case kVK_ANSI_Backslash: "\\"
        case kVK_ANSI_Semicolon: ";"
        case kVK_ANSI_Quote: "'"
        case kVK_ANSI_Comma: ","
        case kVK_ANSI_Period: "."
        case kVK_ANSI_Slash: "/"
        case kVK_ANSI_Grave: "`"
        case kVK_Space: "Space"
        case kVK_Tab: "Tab"
        case kVK_Return: "⏎"
        case kVK_Escape: "⎋"
        case kVK_Delete: "⌫"
        case kVK_ForwardDelete: "⌦"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_UpArrow: "↑"
        case kVK_DownArrow: "↓"
        case kVK_F1: "F1"
        case kVK_F2: "F2"
        case kVK_F3: "F3"
        case kVK_F4: "F4"
        case kVK_F5: "F5"
        case kVK_F6: "F6"
        case kVK_F7: "F7"
        case kVK_F8: "F8"
        case kVK_F9: "F9"
        case kVK_F10: "F10"
        case kVK_F11: "F11"
        case kVK_F12: "F12"
        case kVK_F13: "F13"
        case kVK_F14: "F14"
        case kVK_F15: "F15"
        case kVK_F16: "F16"
        case kVK_F17: "F17"
        case kVK_F18: "F18"
        case kVK_F19: "F19"
        case kVK_F20: "F20"
        default: String(format: "0x%02X", keyCode)
        }
    }
}

/// Display names and menu groupings for slots. Lives beside the hotkey
/// model because nearly every consumer is hotkey UI (menu, Settings rows,
/// announcements); the one exception is the controller's two status
/// lines, which read through this too so wording changes in one place.
/// `Slot` itself keeps only geometry (cells, layout, overlap).
enum SlotPresentation {
    static func title(of slot: Slot) -> String {
        switch slot {
        case .topLeft: "Top Left"
        case .topRight: "Top Right"
        case .bottomLeft: "Bottom Left"
        case .bottomRight: "Bottom Right"
        case .leftHalf: "Left Half"
        case .rightHalf: "Right Half"
        case .sixthTopLeft: "Top Left Sixth"
        case .sixthTopMiddle: "Top Middle Sixth"
        case .sixthTopRight: "Top Right Sixth"
        case .sixthBottomLeft: "Bottom Left Sixth"
        case .sixthBottomMiddle: "Bottom Middle Sixth"
        case .sixthBottomRight: "Bottom Right Sixth"
        case .sixthLeft: "Left Third"
        case .sixthMiddle: "Middle Third"
        case .sixthRight: "Right Third"
        case .sixthsLeftTwoThirds: "Left Two-Thirds"
        case .sixthsRightTwoThirds: "Right Two-Thirds"
        }
    }

    /// Quarters submenu groupings: 6 flat items under one header push the
    /// chunking limit, so the menu splits them the same way sixths are
    /// chunked: quads first, then the two halves.
    static var quartersQuads: [Slot] {
        [.topLeft, .topRight, .bottomLeft, .bottomRight]
    }

    static var quartersHalves: [Slot] {
        [.leftHalf, .rightHalf]
    }

    /// Sixths submenu groupings: 11 flat items exceed working memory at
    /// the moment of action, so the menu chunks them under disabled
    /// sub-headers mirroring these groups.
    static var sixthsCorners: [Slot] {
        [.sixthTopLeft, .sixthTopMiddle, .sixthTopRight,
         .sixthBottomLeft, .sixthBottomMiddle, .sixthBottomRight]
    }

    static var sixthsThirds: [Slot] {
        [.sixthLeft, .sixthMiddle, .sixthRight]
    }

    static var sixthsTwoThirds: [Slot] {
        Slot.allCases.filter(\.isTwoThirds)
    }
}

/// Persists per-action hotkey bindings in UserDefaults. Missing entries —
/// and stored entries for a combo macOS or the app shell owns — fall back
/// to the factory defaults (the eleven slot keys' shared ⌥⇧ set plus the
/// app actions' original combos), so a fresh install behaves exactly like
/// the build where the app actions were hardcoded and a store written
/// before reserved combos were refused can never register one.
final class HotkeyStore {
    /// What `apply` decided.
    enum ApplyResult: Equatable {
        case applied
        /// The combo is already bound by the named actions. Conflicts are
        /// mutual: a slot claiming ⌥⇧R and Reset Splitters claiming ⌥⇧U
        /// are the same refusal, so there is no separate "taken" case.
        case duplicate(actions: [HotkeyAction])
        /// The combo belongs to macOS or the app shell (⌘Q, ⌘Tab,
        /// Spotlight, Mission Control): no Tiled action may take it.
        case reserved
        /// The combo is not a registerable global shortcut: an enabled
        /// binding needs at least one of ⌃⌥⌘. Shift alone is typing.
        case unusable
    }
    private let defaults: UserDefaults
    private static let prefix = "hotkey."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The factory default for an action: the slot layouts' modifiers +
    /// key, or the app actions' original combos.
    static func defaultBinding(for action: HotkeyAction) -> HotkeyBinding {
        action.defaultBinding
    }

    /// The factory default for a slot key: the shared ⌥⇧ binding.
    static func defaultBinding(for key: SlotKey) -> HotkeyBinding {
        key.defaultBinding
    }

    /// The action's live binding: the stored override, or the factory
    /// default when the entry is missing, undecodable, or system-reserved.
    /// The reserved check is load-time sanitization, not only an `apply`
    /// gate: a 1.5.3 store could hold ⌘Q (recorded before reserved combos
    /// were refused), and launch must register the default, never the
    /// reserved entry.
    func binding(for action: HotkeyAction) -> HotkeyBinding {
        guard let dict = defaults.dictionary(forKey: Self.key(for: action)),
            let binding = HotkeyBinding(storedEntry: dict),
            binding.isRegisterable
        else { return Self.defaultBinding(for: action) }
        return binding
    }

    func binding(for key: SlotKey) -> HotkeyBinding {
        binding(for: HotkeyAction.slotKey(key))
    }

    /// The display label to advertise for `action`, or nil when the action
    /// is disabled or its registration failed. One rule for every surface
    /// that promises a live recovery shortcut, so a disabled or failed
    /// action can never be named as one.
    func registeredLabel(
        for action: HotkeyAction, failedActions: [HotkeyAction]
    ) -> String? {
        guard !failedActions.contains(action) else { return nil }
        return binding(for: action).label
    }

    func set(_ binding: HotkeyBinding, for action: HotkeyAction) {
        defaults.set(binding.storedEntry, forKey: Self.key(for: action))
    }

    func set(_ binding: HotkeyBinding, for key: SlotKey) {
        set(binding, for: HotkeyAction.slotKey(key))
    }

    /// Drops every override; all actions return to factory defaults.
    func resetAll() {
        for action in HotkeyAction.allCases {
            defaults.removeObject(forKey: Self.key(for: action))
        }
    }

    /// Deletes the retired quarter hotkey overrides. The shared keys persist
    /// under the sixths storage names, so only the six old quarter names
    /// are removed; running it again finds nothing and is a no-op.
    func removeRetiredSlotBindings() {
        for storageKey in SlotKey.retiredQuarterStorageKeys {
            defaults.removeObject(forKey: Self.prefix + storageKey)
        }
    }

    /// Stores `candidate` for `action` unless any other action — slot or
    /// app action — already uses it. Rejected candidates leave the store
    /// untouched so the caller can shake and keep the old binding.
    /// Disabled bindings never collide.
    @discardableResult
    func apply(_ candidate: HotkeyBinding, for action: HotkeyAction) -> ApplyResult {
        guard candidate.isRegisterable else {
            return candidate.isSystemReserved ? .reserved : .unusable
        }
        let clashes = duplicates(of: candidate, ignoring: action)
        guard clashes.isEmpty else { return .duplicate(actions: clashes) }
        set(candidate, for: action)
        return .applied
    }

    /// Convenience for slot-key call sites: same gate, same refusal.
    @discardableResult
    func apply(_ candidate: HotkeyBinding, for key: SlotKey) -> ApplyResult {
        apply(candidate, for: HotkeyAction.slotKey(key))
    }

    /// Actions (other than `ignored`) whose stored binding equals
    /// `candidate`. Disabled bindings never collide with anything.
    func duplicates(
        of candidate: HotkeyBinding, ignoring ignored: HotkeyAction
    ) -> [HotkeyAction] {
        HotkeyAction.owners(of: candidate, ignoring: ignored) {
            binding(for: $0) == candidate
        }
    }

    private static func key(for action: HotkeyAction) -> String {
        prefix + action.storageKey
    }
}
