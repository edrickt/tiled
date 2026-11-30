import AppKit
import Carbon.HIToolbox
import XCTest
@testable import tiled

/// Phase 3, slice A: the Shortcuts-tab recorder turns a keypress into an
/// outcome. Pure function over synthesized NSEvents; no UI needed.
final class HotkeyRecorderTests: XCTestCase {
    private func keyDown(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
        characters: String = "", isARepeat: Bool = false
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: isARepeat, keyCode: keyCode)!
    }

    // MARK: Cancel / clear

    func testBareEscapeCancels() {
        XCTAssertEqual(
            HotkeyRecorder.outcome(for: keyDown(keyCode: UInt16(kVK_Escape))), .cancel)
    }

    func testEscapeWithModifiersIsABinding() {
        // ⌥⎋ is a legitimate combo, not a cancel.
        XCTAssertEqual(
            HotkeyRecorder.outcome(
                for: keyDown(keyCode: UInt16(kVK_Escape), modifiers: [.option])),
            .binding(HotkeyBinding(
                modifiers: UInt32(optionKey), keyCode: UInt32(kVK_Escape))))
    }

    func testBackspaceClears() {
        XCTAssertEqual(
            HotkeyRecorder.outcome(for: keyDown(keyCode: UInt16(kVK_Delete))), .clear)
    }

    func testForwardDeleteClears() {
        XCTAssertEqual(
            HotkeyRecorder.outcome(for: keyDown(keyCode: UInt16(kVK_ForwardDelete))), .clear)
    }

    func testDeleteWithModifiersIsABinding() {
        XCTAssertEqual(
            HotkeyRecorder.outcome(
                for: keyDown(keyCode: UInt16(kVK_Delete), modifiers: [.control])),
            .binding(HotkeyBinding(
                modifiers: UInt32(controlKey), keyCode: UInt32(kVK_Delete))))
    }

    // MARK: System-reserved combos (TS-03)

    /// Every reserved combo is passed through, including the app shell's
    /// own ⌘, (Settings) and ⌘H (Hide Tiled) menu equivalents. Printable
    /// keys carry the character the key prints; Tab, Escape, and the
    /// arrows have no printable identity and resolve by keycode.
    func testSystemStandardCombosAreReserved() {
        let combos: [(keyCode: UInt16, modifiers: NSEvent.ModifierFlags,
                      characters: String, name: String)] = [
            (UInt16(kVK_ANSI_Q), [.command], "q", "⌘Q"),
            (UInt16(kVK_ANSI_W), [.command], "w", "⌘W"),
            (UInt16(kVK_ANSI_Q), [.command, .shift], "q", "⇧⌘Q"),
            (UInt16(kVK_ANSI_Q), [.command, .control], "q", "⌃⌘Q"),
            (UInt16(kVK_ANSI_Q), [.command, .option, .shift], "q", "⌥⇧⌘Q"),
            (UInt16(kVK_Space), [.command], " ", "⌘Space"),
            (UInt16(kVK_Tab), [.command], "", "⌘Tab"),
            (UInt16(kVK_Tab), [.command, .shift], "", "⇧⌘Tab"),
            (UInt16(kVK_UpArrow), [.control], "", "⌃↑"),
            (UInt16(kVK_Escape), [.command, .option], "", "⌥⌘⎋"),
            (UInt16(kVK_ANSI_Grave), [.command], "`", "⌘`"),
            (UInt16(kVK_ANSI_Grave), [.command, .shift], "~", "⇧⌘`"),
            (UInt16(kVK_ANSI_Grave), [.command, .shift], "`", "⇧⌘` (unshifted spelling)"),
            (UInt16(kVK_ANSI_Comma), [.command], ",", "⌘,"),
            (UInt16(kVK_ANSI_H), [.command], "h", "⌘H"),
        ]
        for (keyCode, modifiers, characters, name) in combos {
            XCTAssertTrue(
                HotkeyRecorder.isSystemReserved(
                    keyDown(
                        keyCode: keyCode, modifiers: modifiers,
                        characters: characters)),
                "\(name) belongs to macOS or the app shell")
        }
    }

    /// Reserved detection follows the character the key prints, not its
    /// ANSI keycode. On AZERTY the key labelled Q is `kVK_ANSI_A` and the
    /// key labelled A is `kVK_ANSI_Q`; a keycode comparison would capture
    /// ⌘A there and let ⌘Q through.
    func testReservedDetectionFollowsThePrintedCharacterNotTheKeyCode() {
        XCTAssertTrue(
            HotkeyRecorder.isSystemReserved(
                keyDown(
                    keyCode: UInt16(kVK_ANSI_A), modifiers: [.command],
                    characters: "q")),
            "the AZERTY key that prints q is ⌘Q and must pass through")
        XCTAssertFalse(
            HotkeyRecorder.isSystemReserved(
                keyDown(
                    keyCode: UInt16(kVK_ANSI_Q), modifiers: [.command],
                    characters: "a")),
            "the AZERTY key that prints a is ⌘A and stays bindable")
        XCTAssertFalse(
            HotkeyRecorder.isSystemReserved(
                keyDown(
                    keyCode: UInt16(kVK_ANSI_Comma), modifiers: [.command],
                    characters: "m")),
            "a printable key never falls back to its ANSI keycode")
    }

    /// Real Tab events carry "\t" as their characters; a control character
    /// has no printable identity, so ⌘Tab still resolves by keycode and
    /// passes through.
    func testControlCharactersKeepTheKeycodePath() {
        let tab = keyDown(
            keyCode: UInt16(kVK_Tab), modifiers: [.command], characters: "\t")
        XCTAssertNil(
            HotkeyRecorder.printableASCIICharacter(in: tab),
            "\t is not a printable character")
        XCTAssertTrue(
            HotkeyRecorder.isSystemReserved(tab),
            "⌘Tab must never be captured just because Tab has characters")
    }

    /// Auto-repeat of a reserved combo is still reserved: the router must
    /// return it rather than swallow it as a non-decisive key, so a held
    /// ⌘` keeps cycling windows. `outcome` still rejects the repeat.
    func testReservedAutoRepeatIsStillReserved() {
        let repeated = keyDown(
            keyCode: UInt16(kVK_ANSI_Grave), modifiers: [.command],
            characters: "`", isARepeat: true)
        XCTAssertTrue(
            HotkeyRecorder.isSystemReserved(repeated),
            "a held reserved combo keeps acting while the recorder is armed")
        XCTAssertNil(
            HotkeyRecorder.outcome(for: repeated),
            "the repeat is never a capture")
    }

    /// The character table is the layout-aware half of the reservation:
    /// every entry is reserved under exactly its modifier set, and the
    /// lookup folds case because `charactersIgnoringModifiers` keeps Shift.
    func testEveryCharacterReservationMatchesItsExactModifierSet() {
        XCTAssertFalse(HotkeyBinding.systemReservedCharacterCombos.isEmpty)
        for (modifiers, character) in HotkeyBinding.systemReservedCharacterCombos {
            XCTAssertTrue(
                HotkeyBinding.isSystemReserved(
                    character: character, modifiers: modifiers),
                "\(character) with modifiers \(modifiers) is reserved")
            XCTAssertFalse(
                HotkeyBinding.isSystemReserved(character: character, modifiers: 0),
                "\(character) alone is not reserved")
        }
        XCTAssertTrue(
            HotkeyBinding.isSystemReserved(
                character: "Q", modifiers: UInt32(cmdKey)),
            "a shifted letter folds to its reserved lowercase character")
    }

    func testPrintableASCIICharacterFoldsCaseAndRejectsControlCharacters() {
        XCTAssertEqual(
            HotkeyRecorder.printableASCIICharacter(
                in: keyDown(keyCode: UInt16(kVK_ANSI_Q), characters: "Q")),
            "q")
        XCTAssertEqual(
            HotkeyRecorder.printableASCIICharacter(
                in: keyDown(keyCode: UInt16(kVK_Space), characters: " ")),
            " ")
        XCTAssertNil(
            HotkeyRecorder.printableASCIICharacter(
                in: keyDown(keyCode: UInt16(kVK_Escape), characters: "\u{1b}")))
    }

    func testATilingComboIsNotReserved() {
        XCTAssertFalse(
            HotkeyRecorder.isSystemReserved(
                keyDown(keyCode: UInt16(kVK_ANSI_U), modifiers: [.option, .shift])),
            "the default slot combo stays bindable")
        XCTAssertFalse(
            HotkeyRecorder.isSystemReserved(
                keyDown(
                    keyCode: UInt16(kVK_ANSI_Q), modifiers: [.option, .shift],
                    characters: "q")),
            "only the exact system combos are reserved, not their key")
    }

    // MARK: Valid combos

    func testOptionShiftUProducesBinding() {
        XCTAssertEqual(
            HotkeyRecorder.outcome(
                for: keyDown(
                    keyCode: UInt16(kVK_ANSI_U), modifiers: [.option, .shift])),
            .binding(HotkeyBinding(
                modifiers: UInt32(optionKey | shiftKey), keyCode: UInt32(kVK_ANSI_U))))
    }

    func testAllFourModifiersMapToCarbon() {
        let result = HotkeyRecorder.outcome(
            for: keyDown(
                keyCode: UInt16(kVK_ANSI_F),
                modifiers: [.control, .option, .shift, .command]))
        XCTAssertEqual(
            result,
            .binding(HotkeyBinding(
                modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey),
                keyCode: UInt32(kVK_ANSI_F))))
    }

    func testFunctionKeyCombo() {
        XCTAssertEqual(
            HotkeyRecorder.outcome(
                for: keyDown(keyCode: UInt16(kVK_F5), modifiers: [.control])),
            .binding(HotkeyBinding(
                modifiers: UInt32(controlKey), keyCode: UInt32(kVK_F5))))
    }

    // MARK: Ignored (keep recording)

    func testPlainKeyWithoutModifiersIsIgnored() {
        XCTAssertNil(HotkeyRecorder.outcome(
            for: keyDown(keyCode: UInt16(kVK_ANSI_U), characters: "u")))
    }

    func testModifierKeyAloneIsIgnored() {
        // Pressing ⇧ by itself must not complete a "⇧ + ⇧" binding.
        XCTAssertNil(HotkeyRecorder.outcome(
            for: keyDown(keyCode: 56, modifiers: [.shift])))
    }

    func testCapsLockDoesNotCountAsAModifier() {
        XCTAssertNil(HotkeyRecorder.outcome(
            for: keyDown(keyCode: UInt16(kVK_ANSI_U), modifiers: [.capsLock])))
    }

    func testNonKeyDownEventsAreIgnored() {
        let keyUp = NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [.shift],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_U))!
        XCTAssertNil(HotkeyRecorder.outcome(for: keyUp))
    }

    func testAutoRepeatIsIgnored() {
        // Holding a valid combo must not retrigger the recorder.
        XCTAssertNil(HotkeyRecorder.outcome(for: keyDown(
            keyCode: UInt16(kVK_ANSI_U), modifiers: [.option, .shift], isARepeat: true)))
    }

    // MARK: Pass-through (keyboard accessibility while armed)

    func testBareNavigationKeysPassThroughWhileArmed() {
        let codes = [
            kVK_Tab, kVK_Return,
            kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow,
            kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
        ]
        for code in codes {
            XCTAssertTrue(
                HotkeyRecorder.shouldPassThrough(keyDown(keyCode: UInt16(code))),
                "bare keyCode \(code) must reach the responder chain")
        }
    }

    func testBareSpaceDoesNotPassThroughWhileArmed() {
        // Passing Space through let AppKit press the focused recorder
        // button: the capture cancelled silently, then the same keypress
        // re-armed the recorder. While armed, Space is swallowed instead.
        XCTAssertFalse(HotkeyRecorder.shouldPassThrough(
            keyDown(keyCode: UInt16(kVK_Space))))
    }

    func testModifiedNavigationKeysDoNotPassThrough() {
        // ⌥Tab is a potential binding, not navigation.
        XCTAssertFalse(HotkeyRecorder.shouldPassThrough(
            keyDown(keyCode: UInt16(kVK_Tab), modifiers: [.option])))
    }

    func testBareNonNavigationKeysDoNotPassThrough() {
        XCTAssertFalse(HotkeyRecorder.shouldPassThrough(
            keyDown(keyCode: UInt16(kVK_ANSI_U))))
    }

    func testNonKeyDownEventsNeverPassThrough() {
        let keyUp = NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: UInt16(kVK_Tab))!
        XCTAssertFalse(HotkeyRecorder.shouldPassThrough(keyUp))
    }
}
