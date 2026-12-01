import AppKit
import ApplicationServices
import Foundation

// Top-level code for the AX birth probe. The declarations live in
// core.swift; this file parses the arguments, sets up the observer and runs
// the loop.

let args = CommandLine.arguments
guard args.count >= 4, let pid = pid_t(args[1]), let seconds = Double(args[2]),
    ["read", "fastpath"].contains(args[3])
else {
    print("usage: ax-birth-probe <host-pid> <seconds> <read|fastpath>")
    exit(2)
}
hostPID = pid
runSeconds = seconds
mode = args[3]
AXUIElementSetMessagingTimeout(appElement, 1.0)

// MARK: - Observer setup (retry: AXObserverAddNotification can return
// -25204 cannotComplete right after an app launches)

emit(
    "AXPROBE start pid=\(hostPID) mode=\(mode) t=\(fmt(now())) "
        + "visibleFrameAX=\(fmtRect(visibleFrameAX)) "
        + "quarter=\(String(format: "%.1f,%.1f", visibleFrameAX.width / 2, visibleFrameAX.height / 2)) "
        + "trusted=\(AXIsProcessTrusted())")

let created = AXObserverCreate(hostPID, birthCallback, &observer)
guard created == .success, let observer else {
    emit("AXPROBE fatal observerCreate=\(created.rawValue)")
    exit(1)
}
CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)

var added = AXObserverAddNotification(
    observer, appElement, kAXWindowCreatedNotification as CFString, nil)
var attempt = 1
while added != .success && attempt < 50 {
    emit("AXPROBE addNotification attempt=\(attempt) result=\(added.rawValue) t=\(fmt(now()))")
    usleep(100_000)
    added = AXObserverAddNotification(
        observer, appElement, kAXWindowCreatedNotification as CFString, nil)
    attempt += 1
}
if added != .success {
    emit("AXPROBE fatal addNotification result=\(added.rawValue) attempts=\(attempt)")
    exit(1)
}
emit("AXPROBE addNotification attempt=\(attempt) result=0 t=\(fmt(now()))")
emit("AXPROBE ready t=\(fmt(now()))")

// Stop the run loop after `runSeconds` even if fewer births arrive.
DispatchQueue.main.asyncAfter(deadline: .now() + runSeconds) {
    emit("AXPROBE done t=\(fmt(now())) births=\(birthCount)")
    exit(0)
}
CFRunLoopRun()
