import Synchronization

/// One-shot failure injection for tests and the lab (PRD 8.1 T11). Cleared as soon as it is taken.
public struct FaultSpec: Codable, Sendable, Hashable {
    /// When set, the next performRevert fails before writing anything with storageFailure(this message), then clears.
    public var failNextRevert: String?
    /// When set, the process exits with code 97 right after the Nth (1-based) step of the next restore completes.
    public var crashAfterStep: Int?

    public init(failNextRevert: String? = nil, crashAfterStep: Int? = nil) {
        self.failNextRevert = failNextRevert
        self.crashAfterStep = crashAfterStep
    }
}

/// Test and lab hook. The production engine holds a default instance that never fires.
public final class FaultInjector: Sendable {
    private let spec: Mutex<FaultSpec>

    public init(_ spec: FaultSpec = FaultSpec()) {
        self.spec = Mutex(spec)
    }

    public func set(_ spec: FaultSpec) {
        self.spec.withLock { $0 = spec }
    }

    public func get() -> FaultSpec {
        spec.withLock { $0 }
    }

    /// Clears and returns the current spec.
    func take() -> FaultSpec {
        spec.withLock { current in
            let taken = current
            current = FaultSpec()
            return taken
        }
    }
}


public extension ProtectionActor {
    /// Replaces the one-shot fault injection spec (tests and the lab only).
    func setFaults(_ spec: FaultSpec) {
        faults.set(spec)
    }

    /// Returns the current fault injection spec.
    func currentFaults() -> FaultSpec {
        faults.get()
    }
}
