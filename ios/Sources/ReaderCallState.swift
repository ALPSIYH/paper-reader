/// Records the source of an interruption independently of the playback intent.
struct ReaderInterruptionPolicy {
    private(set) var waiting = false
    private(set) var sawCall = false
    mutating func begin(activeCall: Bool) { waiting = true; sawCall = activeCall }
    mutating func callChanged(active: Bool) { if waiting && active { sawCall = true } }
    mutating func end(systemAllows: Bool) -> Bool {
        defer { waiting = false; sawCall = false }
        return waiting && sawCall && systemAllows
    }
}

#if os(iOS)
import CallKit

/// The audio session's resume recommendation alone does not identify a phone call.
/// Observe calls so another media app ending never resumes this reader by itself.
@MainActor final class ReaderCallState: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private var policy = ReaderInterruptionPolicy()
    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
    }
    func begin() {
        policy.begin(activeCall: observer.calls.contains { !$0.hasEnded })
    }
    func end() -> Bool {
        return policy.end(systemAllows: true)
    }
    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let active = !call.hasEnded
        Task { @MainActor [weak self] in
            self?.policy.callChanged(active: active)
        }
    }
}
#endif
