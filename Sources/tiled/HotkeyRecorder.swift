import AppKit
import Carbon.HIToolbox

/// Interprets keypresses for the Shortcuts-tab recorder button.
///
/// Outcomes:
/// - `.binding`: a combo with ≥1 of ⌃⌥⇧⌘ plus a non-modifier key.
/// - `.clear`: bare ⌫/forward-delete disables that action.
/// - `.cancel`: bare ⎋ aborts the record, keeping the old binding.
/// - nil: keep recording (bare keys, lone modifiers, caps lock, repeats,
///   mouse/wheel events).
enum HotkeyRecorder {
    enum Outcome: Equatable {
        case binding(HotkeyBinding)
        case clear
        case cancel
    }

    /// Virtual keycodes that are modifiers on their own: pressing one must
    /// never complete a "⇧ + ⇧"-style binding.
    private static let modifierKeyCodes: Set<UInt16> = [
        54, 55, // ⌘ right, left
        58, 61, // ⌥ right, left
        59, 62, // ^ right, left
        56, 60, // ⇧ right, left
        63, // fn
    ]

    /// Keycodes that must pass through to the responder chain even while
    /// armed: navigation keys are never bindings (a combo needs ≥1 of
    /// ⌃⌥⇧⌘), so swallowing them would trap keyboard users mid-record.
    /// Space is deliberately not one of them: with the recorder focused
    /// AppKit would treat it as a button press, cancelling the capture and
    /// immediately re-arming through the button's action. While armed it
    /// is an ordinary non-decisive key: swallowed, keeping the recorder
    /// armed with its "Press shortcut…" cue intact. Tab and the arrows
    /// still pass through so keyboard users can leave.
    /// The monitor checks this first and returns the event unswallowed.
    static func shouldPassThrough(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              carbonFlags(from: event.modifierFlags) == 0
        else { return false }
        switch Int(event.keyCode) {
        case kVK_Tab, kVK_Return,
            kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow,
            kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown:
            return true
        default:
            return false
        }
    }

    /// Whether this keypress is a combo macOS or the app shell already
    /// owns. Reserved combos are passed through, never bound: while a
    /// recorder is armed ⌘Q must still quit and ⌘Tab must still switch
    /// apps, exactly as the app menu already promises.
    ///
    /// Printable ASCII keys are judged by the character they print, not
    /// their ANSI keycode, so the decision survives non-QWERTY layouts:
    /// on AZERTY the key that prints q is `kVK_ANSI_A`, and matching its
    /// keycode would capture ⌘A (which prints a) while letting ⌘Q
    /// through. Non-printable keys (Tab, Escape, arrows) keep the
    /// physical-keycode table. Auto-repeat is deliberately not filtered:
    /// a held reserved combo must still act (⌘` cycles windows), so every
    /// repeat passes through instead of being swallowed as a
    /// non-decisive key.
    static func isSystemReserved(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = carbonFlags(from: event.modifierFlags)
        guard modifiers != 0, !modifierKeyCodes.contains(event.keyCode) else {
            return false
        }
        if let character = printableASCIICharacter(in: event) {
            return HotkeyBinding.isSystemReserved(
                character: character, modifiers: modifiers)
        }
        return HotkeyBinding(
            modifiers: modifiers, keyCode: UInt32(event.keyCode)
        ).isSystemReserved
    }

    /// The single printable ASCII character a keypress prints, lowercased,
    /// or nil when the key has no such identity (Tab, Escape, arrows,
    /// function keys). The `0x20...0x7E` threshold is what separates a
    /// character-resolved printable key from a keycode-resolved special
    /// key. `charactersIgnoringModifiers` keeps Shift, so a shifted letter
    /// arrives uppercase and is folded here.
    static func printableASCIICharacter(in event: NSEvent) -> Character? {
        guard let text = event.charactersIgnoringModifiers?.lowercased(),
              text.count == 1,
              let character = text.first,
              character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first,
              scalar.isASCII,
              (0x20...0x7E).contains(scalar.value)
        else { return nil }
        return character
    }

    static func outcome(for event: NSEvent) -> Outcome? {
        guard event.type == .keyDown, !event.isARepeat else { return nil }
        let carbonModifiers = carbonFlags(from: event.modifierFlags)
        let keyCode = event.keyCode

        if carbonModifiers == 0 {
            switch Int(keyCode) {
            case kVK_Escape: return .cancel
            case kVK_Delete, kVK_ForwardDelete: return .clear
            default: return nil // bare keys never bind, lone modifiers neither
            }
        }
        guard !modifierKeyCodes.contains(keyCode) else { return nil }
        return .binding(HotkeyBinding(
            modifiers: carbonModifiers, keyCode: UInt32(keyCode)))
    }

    /// Maps Cocoa flags to the Carbon set RegisterEventHotKey expects.
    /// Caps lock is deliberately excluded: it is a toggle, not a held combo.
    private static func carbonFlags(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }
}
