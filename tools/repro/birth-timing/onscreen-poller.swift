import CoreGraphics
import Foundation

// On-screen bounds poller for the birth-timing harness.
//
// Samples CGWindowListCopyWindowInfo(optionOnScreenOnly) as fast as the
// WindowServer answers and logs every bounds change of the target app's
// windows with CFAbsoluteTime. A window's first line is its first on-screen
// sighting; comparing that timestamp with birth-host's `afterOrder` line
// measures orderFront -> first composite, and the first line whose width
// jumps to the quarter footprint measures orderFront -> quarter.
//
// Usage: onscreen-poller <pid> <seconds> [windowNumber ...]
//
// Optional window numbers restrict the log to those windows (used by the
// untile leg); with none, every window of the pid is logged.
//
// stdout lines (flushed):
//   POLL start t=<abs> pid=<pid> restrict=<n|all>
//   POLL t=<abs> win=<num> bounds=<x,y,w,h> layer=<n> alpha=<a> first=<0|1>
//   POLL gone t=<abs> win=<num>
//   POLL end t=<abs> samples=<n> changes=<n>

let args = CommandLine.arguments
guard args.count >= 3, let pid = Int32(args[1]), let seconds = Double(args[2]) else {
    print("usage: onscreen-poller <pid> <seconds> [windowNumber ...]")
    exit(2)
}
let restrict: Set<Int> = Set(args.dropFirst(3).compactMap { Int($0) })

func now() -> Double { CFAbsoluteTimeGetCurrent() }
func fmt(_ t: Double) -> String { String(format: "%.6f", t) }
func fmtRect(_ r: CGRect) -> String {
    String(format: "%.1f,%.1f,%.1f,%.1f", r.origin.x, r.origin.y, r.width, r.height)
}

func emit(_ line: String) {
    print(line)
    fflush(stdout)
}

emit(
    "POLL start t=\(fmt(now())) pid=\(pid) restrict="
        + (restrict.isEmpty ? "all" : restrict.map(String.init).sorted().joined(separator: ",")))

let start = now()
let deadline = start + seconds
var last: [Int: String] = [:]
var ordered: [Int] = []
var samples = 0
var changes = 0

// A 100us nap between samples keeps this near the WindowServer's own
// update rate without pinning a core; the poll itself costs ~0.1-0.3ms.
let napMicros: useconds_t = 100

while now() < deadline {
    let t = now()
    let list =
        CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    samples += 1
    var seen = Set<Int>()
    for info in list {
        guard let owner = info[kCGWindowOwnerPID as String] as? Int32, owner == pid,
            let number = info[kCGWindowNumber as String] as? Int,
            !restrict.isEmpty ? restrict.contains(number) : true,
            let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
            let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else { continue }
        seen.insert(number)
        let layer = info[kCGWindowLayer as String] as? Int ?? 0
        let alpha = info[kCGWindowAlpha as String] as? Double ?? 0
        let desc = "\(fmtRect(bounds)) layer=\(layer) alpha=\(String(format: "%.2f", alpha))"
        if last[number] != desc {
            let first = last[number] == nil
            if first { ordered.append(number) }
            last[number] = desc
            changes += 1
            emit(
                "POLL t=\(fmt(t)) win=\(number) bounds=\(fmtRect(bounds)) layer=\(layer) "
                    + "alpha=\(String(format: "%.2f", alpha)) first=\(first ? 1 : 0)")
        }
    }
    for number in last.keys where !seen.contains(number) {
        emit("POLL gone t=\(fmt(t)) win=\(number)")
        last.removeValue(forKey: number)
    }
    usleep(napMicros)
}

emit("POLL end t=\(fmt(now())) samples=\(samples) changes=\(changes) windows=\(ordered)")
