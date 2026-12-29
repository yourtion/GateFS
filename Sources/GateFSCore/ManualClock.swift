import Foundation
import GateFSContracts

/// A clock the test or lab driver advances by hand. `sleep(until:)` suspends until `advance` moves time past the deadline.
public actor ManualClock: EngineClock {
    private var current: Date
    private var sleepers: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var sleeperDeadlines: [UUID: Date] = [:]

    public init(start: Date) {
        self.current = start
    }

    public func now() async -> Date {
        current
    }

    public func sleep(until deadline: Date) async throws {
        if deadline <= current {
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                addSleeper(id: id, deadline: deadline, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelSleeper(id: id) }
        }
    }

    /// Moves the clock forward by whole seconds and resumes every sleeper whose deadline has passed. Negative or zero increments are ignored.
    public func advance(bySeconds seconds: Int) async {
        guard seconds > 0 else { return }
        await advance(to: current.addingTimeInterval(TimeInterval(seconds)))
    }

    /// Moves the clock to `date` if it is later; resumes sleepers.
    public func advance(to date: Date) async {
        guard date > current else { return }
        current = date
        resumeExpiredSleepers()
    }

    /// Number of sleepers currently parked.
    public var parkedSleepers: Int {
        sleepers.count
    }

    private func addSleeper(
        id: UUID,
        deadline: Date,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        sleepers[id] = continuation
        sleeperDeadlines[id] = deadline
    }

    private func cancelSleeper(id: UUID) {
        sleeperDeadlines.removeValue(forKey: id)
        sleepers.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func resumeExpiredSleepers() {
        let expired = sleeperDeadlines
            .filter { $0.value <= current }
            .map(\.key)
        for id in expired {
            sleeperDeadlines.removeValue(forKey: id)
            sleepers.removeValue(forKey: id)?.resume()
        }
    }
}
