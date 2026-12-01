import AppKit
import ApplicationServices
import Foundation

// AX birth probe for the birth-timing harness.
//
// Subscribes to kAXWindowCreatedNotification on a host app and, per birth,
// times every AX call it makes on the newborn window. Two modes:
//
//   read     read-only. Measures notification -> probe done and the cost of
//            each read call. Used for the baseline while dev tiled runs, so
//            it never competes with tiled's own birth write.
//   fastpath simulated write-first path: read the live frame once (position
//            + size), then immediately write the quarter target. Alternates
//            the read variant (two sequential reads vs one
//            AXUIElementCopyMultipleAttributeValues call) and the write
//            variant (position+size pair vs size-only) across births, and
//            reports notification -> write done. Run with dev tiled NOT
//            running, so the probe is the only AX client and the numbers
//            are not contended by tiled's current path.
//
// The quarter target replicates Layout.sizedUntileFrame(keepingTopOf:):
// half the visible frame on each axis, keeping the live top edge, pinned
// inside the visible frame.
//
// Usage: ax-birth-probe <host-pid> <seconds> <read|fastpath>
//
// This file is the library half: declarations and the probe body. All
// top-level (main) code lives in main.swift beside it, so the AXObserver
// C callback is a plain global function.
//
// stdout lines (flushed); all times are absolute CFAbsoluteTime so they
// compare directly with birth-host's and the poller's logs:
//   AXPROBE start pid=<pid> mode=<m> t=<abs> visibleFrameAX=<rect> quarter=<w,h>
//   AXPROBE addNotification attempt=<n> result=<raw> t=<abs>
//   AXPROBE ready t=<abs>
//   AXBIRTH mode=read n=<n> title=BIRTH-<seq> num=<n|?> first=<seq|multi>
//       tNotify=<abs> tDone=<abs> totalMs=<ms> firstReadMs=<ms>
//       readPosMs=.. readSizeMs=.. readTitleMs=.. readNumMs=.. readListMs=..
//       listCount=<n> live=<ax rect>
//   AXBIRTH mode=fast n=<n> variant=<seq+pair|seq+size|multi+pair|multi+size>
//       title=.. num=.. tNotify=.. tDone=.. totalMs=.. readMs=..
//       setPosMs=.. setSizeMs=.. writeDoneMs=.. verifyMs=..
//       live=<ax rect> target=<ax rect> after=<ax rect|unreadable>
//   AXPROBE done t=<abs> births=<n>

// MARK: - Run parameters (assigned by main.swift before the run loop)

var hostPID: pid_t = 0
var runSeconds: Double = 0
var mode = ""

// MARK: - Shared clock / formatting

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

// MARK: - Geometry (AX top-left global coordinates)

let screen = NSScreen.screens.first ?? NSScreen.main!
let screenFrame = screen.frame
let visibleFrameAppKit = screen.visibleFrame
let visibleFrameAX = CGRect(
    x: visibleFrameAppKit.minX - screenFrame.minX,
    y: screenFrame.maxY - visibleFrameAppKit.maxY,
    width: visibleFrameAppKit.width, height: visibleFrameAppKit.height)

/// Layout.sizedUntileFrame(keepingTopOf:in:), AX-coordinate form.
func sizedUntileFrame(keepingTopOf live: CGRect) -> CGRect {
    let size = CGSize(
        width: visibleFrameAX.width / 2, height: visibleFrameAX.height / 2)
    let frame = CGRect(
        x: live.minX, y: live.minY, width: size.width, height: size.height)
    guard visibleFrameAX.width > 0, visibleFrameAX.height > 0 else { return frame }
    var dx: CGFloat = 0
    if frame.maxX > visibleFrameAX.maxX { dx = visibleFrameAX.maxX - frame.maxX }
    if frame.minX + dx < visibleFrameAX.minX { dx = visibleFrameAX.minX - frame.minX }
    var dy: CGFloat = 0
    if frame.maxY > visibleFrameAX.maxY { dy = visibleFrameAX.maxY - frame.maxY }
    if frame.minY + dy < visibleFrameAX.minY { dy = visibleFrameAX.minY - frame.minY }
    return frame.offsetBy(dx: dx, dy: dy)
}

// MARK: - AX helpers

let appElement = AXUIElementCreateApplication(hostPID)

/// Private but stable window-number attribute; falls back to the title.
let windowNumberAttribute = "AXWindowNumber" as CFString

struct TimedRead {
    var value: CFTypeRef?
    var error: AXError
    var ms: Double
}

func readAttribute(_ element: AXUIElement, _ attribute: CFString) -> TimedRead {
    var value: CFTypeRef?
    let t0 = now()
    let error = AXUIElementCopyAttributeValue(element, attribute, &value)
    return TimedRead(value: error == .success ? value : nil, error: error, ms: (now() - t0) * 1000)
}

func parsePoint(_ value: CFTypeRef?) -> CGPoint? {
    guard let value else { return nil }
    var point = CGPoint()
    guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
    return point
}

func parseSize(_ value: CFTypeRef?) -> CGSize? {
    guard let value else { return nil }
    var size = CGSize()
    guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
    return size
}

func readElementFrameSequential(_ element: AXUIElement) -> (
    frame: CGRect?, posMs: Double, sizeMs: Double, posError: AXError, sizeError: AXError
) {
    let position = readAttribute(element, kAXPositionAttribute as CFString)
    let size = readAttribute(element, kAXSizeAttribute as CFString)
    var frame: CGRect?
    if let point = parsePoint(position.value), let dimensions = parseSize(size.value) {
        frame = CGRect(origin: point, size: dimensions)
    }
    return (frame, position.ms, size.ms, position.error, size.error)
}

/// One `AXUIElementCopyMultipleAttributeValues` round trip for position+size.
func readElementFrameMultiple(_ element: AXUIElement) -> (
    frame: CGRect?, ms: Double, error: AXError
) {
    let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
    var values: CFArray?
    let t0 = now()
    let error = AXUIElementCopyMultipleAttributeValues(
        element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
    let ms = (now() - t0) * 1000
    guard error == .success, let values, let array = values as? [CFTypeRef], array.count == 2
    else { return (nil, ms, error) }
    guard let point = parsePoint(array[0]), let size = parseSize(array[1]) else {
        return (nil, ms, error)
    }
    return (CGRect(origin: point, size: size), ms, error)
}

func readWindowNumber(_ element: AXUIElement) -> (number: Int?, ms: Double, error: AXError) {
    let read = readAttribute(element, windowNumberAttribute)
    if let number = read.value as? Int { return (number, read.ms, read.error) }
    if let number = (read.value as? NSNumber)?.intValue { return (number, read.ms, read.error) }
    return (nil, read.ms, read.error)
}

func setAttribute(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> (
    error: AXError, ms: Double
) {
    let t0 = now()
    let error = AXUIElementSetAttributeValue(element, attribute, value)
    return (error, (now() - t0) * 1000)
}

func axPoint(_ point: CGPoint) -> CFTypeRef? {
    var value = point
    return AXValueCreate(.cgPoint, &value)
}

func axSize(_ size: CGSize) -> CFTypeRef? {
    var value = size
    return AXValueCreate(.cgSize, &value)
}

// MARK: - Probe state

var birthCount = 0
var seenTitles = Set<String>()
var observer: AXObserver?

func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
        return nil
    }
    return value as? String
}

/// The newest window the app lists, for the (unexpected) case where the
/// notification delivers the app element instead of the newborn window.
func newestListedWindow() -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
        == .success, let windows = value as? [AXUIElement]
    else { return nil }
    return windows.last
}

func handleBirth(element: AXUIElement) {
    let tNotify = now()
    birthCount += 1
    let n = birthCount

    // Deliveries normally carry the newborn window element; a delivery of
    // the app element itself falls back to the newest listed window. No
    // AX read is spent deciding this: the frame read belongs to the timed
    // path below and the first read of a fresh window is the expensive one.
    var target = element
    var via = "window"
    if CFEqual(element, appElement), let listed = newestListedWindow() {
        target = listed
        via = "applist"
    }

    if mode == "read" {
        let firstVariant = n % 2 == 1 ? "seq" : "multi"
        var frame: CGRect?
        var firstReadMs = 0.0
        var readPosMs = -1.0
        var readSizeMs = -1.0
        if firstVariant == "seq" {
            let read = readElementFrameSequential(target)
            frame = read.frame
            readPosMs = read.posMs
            readSizeMs = read.sizeMs
            firstReadMs = read.posMs + read.sizeMs
        } else {
            let read = readElementFrameMultiple(target)
            frame = read.frame
            firstReadMs = read.ms
        }
        // Later reads: the app has answered once, so these price the warm
        // path the old birth path paid on every delivery.
        let titleRead = readAttribute(target, kAXTitleAttribute as CFString)
        let title = (titleRead.value as? String) ?? "?"
        let numRead = readAttribute(target, windowNumberAttribute)
        let numberText = (numRead.value as? NSNumber).map { String($0.intValue) } ?? "?"
        let listRead = readAttribute(appElement, kAXWindowsAttribute as CFString)
        let listCount = (listRead.value as? [AXUIElement])?.count ?? -1
        let tDone = now()
        emit(
            "AXBIRTH mode=read n=\(n) pid=\(hostPID) title=\(title) "
                + "num=\(numberText) via=\(via) first=\(firstVariant) "
                + "tNotify=\(fmt(tNotify)) tDone=\(fmt(tDone)) totalMs=\(String(format: "%.2f", (tDone - tNotify) * 1000)) "
                + "firstReadMs=\(String(format: "%.2f", firstReadMs)) "
                + "readPosMs=\(String(format: "%.2f", readPosMs)) "
                + "readSizeMs=\(String(format: "%.2f", readSizeMs)) "
                + "readTitleMs=\(String(format: "%.2f", titleRead.ms)) "
                + "readNumMs=\(String(format: "%.2f", numRead.ms)) "
                + "readListMs=\(String(format: "%.2f", listRead.ms)) "
                + "listCount=\(listCount) live=\(fmtRect(frame))")
        return
    }

    // fastpath: read the live frame once, then write the quarter target.
    let variants = ["seq+pair", "seq+size", "multi+pair", "multi+size"]
    let variant = variants[(n - 1) % variants.count]
    let useSequential = variant.hasPrefix("seq")
    let writePair = variant.hasSuffix("pair")

    var readMs = 0.0
    var readPosMs = -1.0
    var readSizeMs = -1.0
    var frame: CGRect?
    if useSequential {
        let read = readElementFrameSequential(target)
        readPosMs = read.posMs
        readSizeMs = read.sizeMs
        readMs = read.posMs + read.sizeMs
        frame = read.frame
    } else {
        let read = readElementFrameMultiple(target)
        readMs = read.ms
        frame = read.frame
    }

    // No readable frame: no write, the design refuses to guess. The title
    // read after this is diagnostic only.
    var setPosMs = -1.0
    var setSizeMs = -1.0
    var targetFrame: CGRect?
    var tDone = now()
    if let live = frame {
        targetFrame = sizedUntileFrame(keepingTopOf: live)
        if writePair, let targetFrame, let value = axPoint(targetFrame.origin) {
            setPosMs = setAttribute(target, kAXPositionAttribute as CFString, value).ms
        }
        if let targetFrame, let value = axSize(targetFrame.size) {
            setSizeMs = setAttribute(target, kAXSizeAttribute as CFString, value).ms
        }
        tDone = now()
    }

    let titleRead = readAttribute(target, kAXTitleAttribute as CFString)
    let title = (titleRead.value as? String) ?? "?"
    let numRead = readAttribute(target, windowNumberAttribute)
    let numberText = (numRead.value as? NSNumber).map { String($0.intValue) } ?? "?"
    let verify = readElementFrameMultiple(target)
    emit(
        "AXBIRTH mode=fast n=\(n) pid=\(hostPID) variant=\(variant) title=\(title) "
            + "num=\(numberText) via=\(via) "
            + "tNotify=\(fmt(tNotify)) tDone=\(fmt(tDone)) totalMs=\(String(format: "%.2f", (tDone - tNotify) * 1000)) "
            + "readMs=\(String(format: "%.2f", readMs)) "
            + "readPosMs=\(String(format: "%.2f", readPosMs)) "
            + "readSizeMs=\(String(format: "%.2f", readSizeMs)) "
            + "setPosMs=\(String(format: "%.2f", setPosMs)) "
            + "setSizeMs=\(String(format: "%.2f", setSizeMs)) "
            + "writeDoneMs=\(String(format: "%.2f", (tDone - tNotify) * 1000)) "
            + "verifyMs=\(String(format: "%.2f", verify.ms)) "
            + "live=\(fmtRect(frame)) target=\(fmtRect(targetFrame)) after=\(fmtRect(verify.frame))")
}


func birthCallback(
    _ observer: AXObserver, _ element: AXUIElement,
    _ notification: CFString, _ context: UnsafeMutableRawPointer?
) {
    guard (notification as String) == kAXWindowCreatedNotification as String else { return }
    handleBirth(element: element)
}

