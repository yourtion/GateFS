import Foundation

/// Wall clock used for persisted deadlines. Implementations must make `sleep(until:)` resume no earlier than `deadline` on their own notion of time.
public protocol EngineClock: Sendable {
    func now() async -> Date
    /// Throws `CancellationError` if the task is cancelled.
    func sleep(until deadline: Date) async throws
}
