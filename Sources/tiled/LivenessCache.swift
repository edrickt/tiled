import Foundation

/// Caches only successful `.alive` liveness answers, for a short lifetime.
///
/// An action can probe the same window more than once (the prune and the
/// action's own resolution); repeating the synchronous Accessibility read
/// costs another main-thread round trip for an answer that cannot have
/// changed meaningfully in the same turn. A dead or unknowable answer is
/// never cached: the confirmation rules need every later reading, and a
/// cached maybe could keep a gone window's slot forever.
struct LivenessCache {
    let lifetime: TimeInterval
    private var aliveAt: [WindowHandle: Date] = [:]

    init(lifetime: TimeInterval) {
        self.lifetime = lifetime
    }

    func isAlive(_ handle: WindowHandle, at now: Date) -> Bool {
        guard let stamp = aliveAt[handle] else { return false }
        return now.timeIntervalSince(stamp) < lifetime
    }

    mutating func record(
        _ verdict: Liveness, for handle: WindowHandle, at now: Date
    ) {
        switch verdict {
        case .alive:
            aliveAt[handle] = now
        case .dead, .unknown:
            aliveAt[handle] = nil
        }
    }

    mutating func forget(_ handle: WindowHandle) {
        aliveAt[handle] = nil
    }

    /// Test seam: how many windows currently hold a cached alive answer.
    var cachedCount: Int { aliveAt.count }
}
