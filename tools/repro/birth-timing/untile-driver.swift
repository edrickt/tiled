import AppKit
import ApplicationServices
import Foundation

// Untile leg driver for the birth-timing harness.
//
// Focuses one host window, tiles it with the global ⌥⇧U hotkey (keyCode 32),
// then evicts it with ⌥⇧⌫ (keyCode 51, delete/backspace). The on-screen
// poller runs alongside and records every bounds change; this driver only
// logs the absolute times of its clicks and key posts so the poller's
// transitions can be attributed. The eviction is the untile path
// (`restore` -> `sizedUntileFrame(keepingTopOf: preTileFrame)`), so the
// poller answers whether the window goes from its tile frame to the
// quarter in one on-screen change or through an intermediate frame.
//
// Usage: untile-driver <host-pid> <windowNumber> <title>
//
// stdout lines (flushed), all times absolute CFAbsoluteTime:
//   DRIVER start t=.. pid=.. num=.. title=..
//   DRIVER resolved t=.. matches=.. frame=<ax rect>
//   DRIVER click t=.. at=<x,y>
//   DRIVER focus t=.. matches=<0|1> focusedFrame=<ax rect>
//   DRIVER tileKey t=..
//   DRIVER tiled t=.. frame=<ax rect>
//   DRIVER untileKey t=..
//   DRIVER done t=.. frame=<ax rect>

let args = CommandLine.arguments
guard args.count >= 4, let hostPID = pid_t(args[1]), let wantedNumber = Int(args[2]) else {
    print("usage: untile-driver <host-pid> <windowNumber> <title>")
    exit(2)
}
let wantedTitle = args[3]

func now() -> Double { CFAbsoluteTimeGetCurrent() }
func fmt(_ t: Double) -> String { String(format: "%.6f", t) }
func fmtRect(_ r: CGRect?) -> String {
    guard let r else { return "unreadable" }
    return String(format: "%.1f,%.1f,%.1f,%.1f", r.origin.x, r.origin.y, r.width, r.height)
}
func emit(_ line: String) {
    print(line)
    fflush(stdout)
}

func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
        return nil
    }
    return value as? String
}

func elementFrame(_ element: AXUIElement) -> CGRect? {
    var positionRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard
        AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef)
            == .success,
        AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
        let positionRef, let sizeRef
    else { return nil }
    var point = CGPoint()
    var size = CGSize()
    guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &point),
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
    else { return nil }
    return CGRect(origin: point, size: size)
}

let appElement = AXUIElementCreateApplication(hostPID)
AXUIElementSetMessagingTimeout(appElement, 1.0)

// MARK: - Resolve the requested host window

var appWindows: [AXUIElement] = []
var windowsRef: CFTypeRef?
if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
    == .success
{
    appWindows = windowsRef as? [AXUIElement] ?? []
}

var target: AXUIElement?
for window in appWindows {
    var numberRef: CFTypeRef?
    var number: Int?
    if AXUIElementCopyAttributeValue(window, "AXWindowNumber" as CFString, &numberRef) == .success {
        number = (numberRef as? Int) ?? (numberRef as? NSNumber)?.intValue
    }
    let title = stringAttribute(window, kAXTitleAttribute as CFString)
    if number == wantedNumber || (number == nil && title == wantedTitle) {
        target = window
        break
    }
}
guard let target else {
    emit("DRIVER fatal window-not-found num=\(wantedNumber) windows=\(appWindows.count)")
    exit(1)
}

let resolvedFrame = elementFrame(target)
emit(
    "DRIVER start t=\(fmt(now())) pid=\(hostPID) num=\(wantedNumber) title=\(wantedTitle) "
        + "resolved=\(resolvedFrame != nil) frame=\(fmtRect(resolvedFrame))")
guard let startFrame = resolvedFrame else {
    emit("DRIVER fatal unreadable-frame")
    exit(1)
}

// MARK: - Hotkey / click helpers

func post(_ event: CGEvent?) {
    event?.post(tap: .cghidEventTap)
}

func click(at point: CGPoint) {
    let source = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(
        mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point,
        mouseButton: .left)
    {
        post(down)
    }
    usleep(30_000)
    if let up = CGEvent(
        mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point,
        mouseButton: .left)
    {
        post(up)
    }
}

func hotkey(_ keyCode: CGKeyCode) {
    let source = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) {
        down.flags = [.maskAlternate, .maskShift]
        post(down)
    }
    usleep(40_000)
    if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
        up.flags = [.maskAlternate, .maskShift]
        post(up)
    }
}

func setElementFrame(_ element: AXUIElement, _ frame: CGRect) {
    var origin = frame.origin
    var size = frame.size
    if let position = AXValueCreate(.cgPoint, &origin) {
        AXUIElementSetAttributeValue(
            element, kAXPositionAttribute as CFString, position)
    }
    if let dimensions = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(
            element, kAXSizeAttribute as CFString, dimensions)
    }
}

/// The host app's focused window element, for the focus check.
func focusedWindow() -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value)
        == .success
    else { return nil }
    return (value as! AXUIElement)
}

/// The system-wide focused application's pid. The click and the raise are
/// only trusted when this names the host: otherwise the ⌥⇧U press would
/// tile whatever app is frontmost, which is not the window under test.
func focusedAppPID() -> pid_t? {
    let system = AXUIElementCreateSystemWide()
    var value: CFTypeRef?
    guard
        AXUIElementCopyAttributeValue(
            system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
        let value
    else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success else { return nil }
    return pid
}

/// Raises the target window and makes the host app frontmost through AX,
/// the one activation route that does not depend on z-order or a click
/// landing on the right window.
func focusWindowThroughAX(_ window: AXUIElement) {
    NSRunningApplication(processIdentifier: hostPID)?.activate(options: [.activateIgnoringOtherApps])
    AXUIElementSetAttributeValue(
        appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
}

// MARK: - Optional pre-resize
//
// A birth is sized to the quarter immediately, so a host window would
// already be quarter-sized when tiled. Resize it to the app-opened shape
// first (env UNTILE_PRE_RESIZE, default 1) so the tile write has to change
// both position and size, like a real app window being tiled; the evict
// restore then writes both back.

let preResize = (ProcessInfo.processInfo.environment["UNTILE_PRE_RESIZE"] ?? "1") != "0"
let preWidth = Double(ProcessInfo.processInfo.environment["UNTILE_PRE_W"] ?? "700") ?? 700
let preHeight = Double(ProcessInfo.processInfo.environment["UNTILE_PRE_H"] ?? "532") ?? 532
var windowFrame = startFrame
if preResize {
    let resized = CGRect(
        x: startFrame.minX, y: startFrame.minY, width: preWidth, height: preHeight)
    setElementFrame(target, resized)
    usleep(300_000)
    windowFrame = elementFrame(target) ?? resized
    emit(
        "DRIVER preResize t=\(fmt(now())) frame=\(fmtRect(windowFrame)) "
            + "wanted=\(fmtRect(resized))")
}

// MARK: - Focus the window (AX raise + frontmost, then click its centre)

focusWindowThroughAX(target)
usleep(300_000)
let clickPoint = CGPoint(
    x: windowFrame.midX, y: windowFrame.midY + 40)  // below the title bar
emit(
    "DRIVER frontmost t=\(fmt(now())) host=\(hostPID) "
        + "frontmostPID=\(focusedAppPID().map(String.init) ?? "?")")
emit("DRIVER click t=\(fmt(now())) at=\(String(format: "%.1f,%.1f", clickPoint.x, clickPoint.y))")
click(at: clickPoint)
usleep(400_000)

func windowMatchesTarget() -> Bool {
    guard let focused = focusedWindow() else { return false }
    if CFEqual(focused, target) { return true }
    guard let frame = elementFrame(focused), let start = elementFrame(target) else {
        return false
    }
    return abs(frame.minX - start.minX) < 2 && abs(frame.minY - start.minY) < 2
        && abs(frame.width - start.width) < 2 && abs(frame.height - start.height) < 2
}

var frontPID = focusedAppPID()
var focusedMatches = windowMatchesTarget()
if !focusedMatches || frontPID != hostPID {
    // One more activation: the first can land while another app is still
    // resolving activation.
    focusWindowThroughAX(target)
    usleep(400_000)
    click(at: clickPoint)
    usleep(400_000)
    frontPID = focusedAppPID()
    focusedMatches = windowMatchesTarget()
}
emit(
    "DRIVER focus t=\(fmt(now())) matches=\(focusedMatches ? 1 : 0) "
        + "frontmostPID=\(frontPID.map(String.init) ?? "?") "
        + "focusedFrame=\(fmtRect(focusedWindow().flatMap(elementFrame)))")
guard frontPID == hostPID, focusedMatches else {
    // Never post the hotkeys at the wrong app: that would tile (and then
    // evict) somebody else's window. The runner records the missing leg.
    emit(
        "DRIVER abort t=\(fmt(now())) reason=not-frontmost "
            + "host=\(hostPID) frontmost=\(frontPID.map(String.init) ?? "?") matches=\(focusedMatches ? 1 : 0)")
    exit(4)
}

// MARK: - Tile with ⌥⇧U (keyCode 32 = kVK_ANSI_U)

emit("DRIVER tileKey t=\(fmt(now()))")
hotkey(32)
usleep(900_000)
emit("DRIVER tiled t=\(fmt(now())) frame=\(fmtRect(elementFrame(target)))")

// Tiled-host birth phase: keep the window tiled and exit, so a later birth
// happens in an app that already owns a managed (tiled) window.
let skipUntile = (ProcessInfo.processInfo.environment["UNTILE_SKIP_UNTILE"] ?? "0") == "1"
if skipUntile {
    emit("DRIVER keepTiled t=\(fmt(now())) frame=\(fmtRect(elementFrame(target)))")
    exit(0)
}

// Settle, then evict with ⌥⇧⌫ (keyCode 51 = kVK_Delete).

usleep(200_000)
emit("DRIVER untileKey t=\(fmt(now()))")
hotkey(51)
usleep(1_000_000)
emit("DRIVER done t=\(fmt(now())) frame=\(fmtRect(elementFrame(target)))")
