import Foundation

/// Opens once, read from any thread. The feed loop asks it whether the
/// streaming session is ready before forwarding audio to it.
final class StreamGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return opened
    }

    func open() {
        lock.lock(); opened = true; lock.unlock()
    }
}

/// The timings written to usage.jsonl for the "start at once" work.
enum DictationTiming {
    /// Key-down to the first buffer of audio, in ms. Nil when either end is
    /// missing (no audio ever arrived, or a window-button dictation).
    static func startMs(keyDownAt: Date?, firstBufferAt: Date?) -> Int? {
        guard let keyDownAt, let firstBufferAt else { return nil }
        return max(0, Int((firstBufferAt.timeIntervalSince(keyDownAt) * 1000).rounded()))
    }
}
