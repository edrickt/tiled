import AppKit
import Foundation

// Birth host for the birth-timing harness.
//
// Creates `WINDOW_COUNT` plain NSWindows on a timer at a known frame and
// logs the moment each one is ordered front with CFAbsoluteTime (the same
// wall clock the poller and the AX probe log, so the three logs line up).
//
// Env (all optional):
//   WINDOW_COUNT       number of windows (default 10)
//   WINDOW_DELAY       seconds before the first birth (default 3.0)
//   WINDOW_INTERVAL    seconds between births (default 1.2)
//   WINDOW_W           frame width  (default 700)
//   WINDOW_H           frame height (default 532)
//   WINDOW_X           AppKit frame origin x (default 300)
//   WINDOW_Y           AppKit frame origin y (default 300)
//   WINDOW_STAGGER_X   extra x per birth sequence (default 0); keeps a
//   WINDOW_STAGGER_Y   later window's frame away from an earlier one's so
//                      the churn pre-filter cannot mistake them
//
// stderr lines (every one flushed):
//   HOST pid=<pid> t=<abs> screenFrame=<x,y,w,h> visibleFrameAX=<ax rect> scale=<n>
//   HOST birth seq=<n> beforeOrder t=<abs> axFrame=<ax rect> appkitFrame=<rect>
//   HOST birth seq=<n> afterOrder  t=<abs> num=<windowNumber> axFrame=<ax rect>
//   HOST birthsDone t=<abs>
//
// Frames are logged twice: `appkitFrame` in AppKit bottom-left coordinates
// and `axFrame` converted to the Accessibility / CGWindow top-left global
// space, so the poller's bounds compare directly. The quarter size is
// `GridLayout().rect(for: .topLeft, in: visibleFrame).size` = half the
// visible frame on each axis, and the harness needs the AX visible frame
// for the same conversion.

let app = NSApplication.shared
app.setActivationPolicy(.regular)
NSWindow.allowsAutomaticWindowTabbing = false

func now() -> Double { CFAbsoluteTimeGetCurrent() }
func fmt(_ t: Double) -> String { String(format: "%.6f", t) }
func fmtRect(_ r: CGRect) -> String {
    String(format: "%.1f,%.1f,%.1f,%.1f", r.origin.x, r.origin.y, r.width, r.height)
}

let env = ProcessInfo.processInfo.environment
func envInt(_ key: String, _ fallback: Int) -> Int {
    Int(env[key] ?? "") ?? fallback
}
func envDouble(_ key: String, _ fallback: Double) -> Double {
    Double(env[key] ?? "") ?? fallback
}

let count = envInt("WINDOW_COUNT", 10)
let delay = envDouble("WINDOW_DELAY", 3.0)
let interval = envDouble("WINDOW_INTERVAL", 1.2)
let width = envDouble("WINDOW_W", 700)
let height = envDouble("WINDOW_H", 532)
let originX = envDouble("WINDOW_X", 300)
let originY = envDouble("WINDOW_Y", 300)
let staggerX = envDouble("WINDOW_STAGGER_X", 0)
let staggerY = envDouble("WINDOW_STAGGER_Y", 0)

let screen = NSScreen.screens.first ?? NSScreen.main!
let screenFrame = screen.frame
let visibleFrame = screen.visibleFrame

/// The visible frame in Accessibility top-left global coordinates.
func axVisibleFrame() -> CGRect {
    CGRect(
        x: visibleFrame.minX - screenFrame.minX,
        y: screenFrame.maxY - visibleFrame.maxY,
        width: visibleFrame.width, height: visibleFrame.height)
}

/// An AppKit bottom-left window frame converted to AX top-left coordinates.
func axRect(fromAppKit r: NSRect) -> CGRect {
    CGRect(
        x: r.minX - screenFrame.minX,
        y: screenFrame.maxY - r.maxY,
        width: r.width, height: r.height)
}

func emit(_ line: String) {
    FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
}

var windows: [NSWindow] = []

func birth(seq: Int) {
    let rect = NSRect(
        x: originX + staggerX * Double(seq - 1),
        y: originY + staggerY * Double(seq - 1),
        width: width, height: height)
    let window = NSWindow(
        contentRect: rect,
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)
    window.title = "BIRTH-\(seq)"
    window.isRestorable = false
    // The default contentRect gives a frame larger than the requested
    // content; set the frame explicitly so the logged 700x532 is the real
    // on-screen window size.
    window.setFrame(rect, display: false)
    emit(
        "HOST birth seq=\(seq) beforeOrder t=\(fmt(now())) axFrame=\(fmtRect(axRect(fromAppKit: window.frame))) appkitFrame=\(fmtRect(window.frame))"
    )
    window.makeKeyAndOrderFront(nil)
    let after = now()
    emit(
        "HOST birth seq=\(seq) afterOrder t=\(fmt(after)) num=\(window.windowNumber) axFrame=\(fmtRect(axRect(fromAppKit: window.frame)))"
    )
    windows.append(window)
}

emit(
    "HOST pid=\(ProcessInfo.processInfo.processIdentifier) t=\(fmt(now())) "
        + "screenFrame=\(fmtRect(screenFrame)) visibleFrameAX=\(fmtRect(axVisibleFrame())) "
        + "scale=\(String(format: "%.1f", screen.backingScaleFactor))")
emit("HOST ready t=\(fmt(now()))")

for i in 0..<count {
    let seq = i + 1
    DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(i) * interval) {
        birth(seq: seq)
        if seq == count {
            emit("HOST birthsDone t=\(fmt(now()))")
        }
    }
}

app.run()
