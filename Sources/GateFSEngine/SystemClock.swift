import Foundation
import GateFSContracts

/// Wall clock for production: `Date()` for persisted deadlines, monotonic `Task.sleep` for the wait itself.
public struct SystemClock: EngineClock {
    public init() {}

    public func now() async -> Date {
        Date()
    }

    /// Sleeps until `deadline` using Task.sleep(for:) (ContinuousClock); returns immediately if already past.
    public func sleep(until deadline: Date) async throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return }
        try await Task.sleep(for: .seconds(remaining), clock: ContinuousClock())
    }
}
