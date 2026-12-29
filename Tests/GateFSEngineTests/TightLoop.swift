import Foundation
import Synchronization

/// A tight, non-yielding loop on a thread of its own.
///
/// Swift's cooperative pool has one thread per core and never pre-empts, so a loop without an
/// `await` parks a pool thread until it ends. Two concurrent "keep writing until the deadline"
/// loops, the tests driving them and the ProtectionActor they exercise exceeded a 3-core hosted
/// runner's pool, and both tests timed out waiting for the actor. A dedicated thread keeps such a
/// loop off the pool without slowing it down: an interval would let the restore win the race these
/// tests are about.
final class TightLoop {
    /// Reference type so the thread's closure and the owner share the flags (Mutex is not copyable).
    private final class Flags: Sendable {
        let shouldStop = Mutex(false)
        let hasFinished = Mutex(false)
    }

    private let flags: Flags
    private let thread: Thread

    init(_ body: @escaping @Sendable () -> Void) {
        let flags = Flags()
        self.flags = flags
        thread = Thread {
            while !flags.shouldStop.withLock({ $0 }) {
                body()
            }
            flags.hasFinished.withLock { $0 = true }
        }
        thread.name = "gatefs-test-tight-loop"
        thread.qualityOfService = .userInitiated
    }

    func start() {
        thread.start()
    }

    /// Signals the loop to stop and waits until the thread has actually exited.
    func cancel() {
        flags.shouldStop.withLock { $0 = true }
        while !flags.hasFinished.withLock({ $0 }) {
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
}
