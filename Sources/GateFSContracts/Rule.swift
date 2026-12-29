import Foundation

/// A protected target chosen by the user.
public struct Rule: Codable, Sendable, Hashable {
    public let id: UUID
    /// Absolute, resolved, symlink-free path.
    public let path: String
    public let kind: TargetKind
    public let policy: Policy
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        path: String,
        kind: TargetKind,
        policy: Policy,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.path = path
        self.kind = kind
        self.policy = policy
        self.createdAt = createdAt
    }
}

/// The operational health of a rule.
public enum RuleHealth: String, Codable, Sendable, Hashable {
    case initializing
    case running
    case degraded
    case paused
    case conflict
}

/// A rule's status as reported by `gatefs status --json`.
public struct RuleStatus: Codable, Sendable, Hashable {
    public let ruleID: UUID
    public let path: String
    public let kind: TargetKind
    public let mode: String
    public let health: RuleHealth
    public let unitCount: Int
    public let pendingCount: Int
    public let lastReconcileAt: Date?
    public let reasons: [String]
    /// Seconds of the auto-revert window; nil for every other mode.
    public let revertDelay: Int?

    public init(
        ruleID: UUID,
        path: String,
        kind: TargetKind,
        mode: String,
        health: RuleHealth,
        unitCount: Int,
        pendingCount: Int,
        lastReconcileAt: Date?,
        reasons: [String],
        revertDelay: Int? = nil
    ) {
        self.ruleID = ruleID
        self.path = path
        self.kind = kind
        self.mode = mode
        self.health = health
        self.unitCount = unitCount
        self.pendingCount = pendingCount
        self.lastReconcileAt = lastReconcileAt
        self.reasons = reasons
        self.revertDelay = revertDelay
    }
}

/// The service-level status as reported by `gatefs status --json`.
public struct ServiceStatus: Codable, Sendable, Hashable {
    public let schemaVersion: Int
    public let state: String
    public let rules: [RuleStatus]
    public let pendingCount: Int

    public init(
        schemaVersion: Int = 1,
        state: String,
        rules: [RuleStatus],
        pendingCount: Int
    ) {
        self.schemaVersion = schemaVersion
        self.state = state
        self.rules = rules
        self.pendingCount = pendingCount
    }
}
