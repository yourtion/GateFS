import Foundation
import GateFSContracts

/// Persisted rule row: the rule plus its last observed root identity and health.
public struct RuleRecord: Codable, Sendable, Hashable {
    public let rule: Rule
    /// "<dev>:<ino>" of the rule root.
    public let rootIdentity: String
    public var health: RuleHealth
    public var reasons: [String]
    public var lastReconcileAt: Date?

    public init(
        rule: Rule,
        rootIdentity: String,
        health: RuleHealth,
        reasons: [String] = [],
        lastReconcileAt: Date? = nil
    ) {
        self.rule = rule
        self.rootIdentity = rootIdentity
        self.health = health
        self.reasons = reasons
        self.lastReconcileAt = lastReconcileAt
    }
}

/// One independently tracked unit under a rule.
public struct UnitRecord: Codable, Sendable, Hashable {
    public let ruleID: UUID
    /// "" for whole-target rules.
    public let relativePath: String
    /// Manifest digest of the approved baseline.
    public var baselineDigest: String
    public var generation: UInt64

    public init(
        ruleID: UUID,
        relativePath: String,
        baselineDigest: String,
        generation: UInt64 = 0
    ) {
        self.ruleID = ruleID
        self.relativePath = relativePath
        self.baselineDigest = baselineDigest
        self.generation = generation
    }
}

/// One detected change for a unit, from first observation through resolution.
public struct ChangeRecord: Codable, Sendable, Hashable {
    public let id: UUID
    public let ruleID: UUID
    public let unit: String
    /// Baseline digest at the time the change opened.
    public let beforeDigest: String
    /// Current candidate manifest digest.
    public var afterDigest: String
    public var generation: UInt64
    public let firstSeen: Date
    public var deadline: Date?
    public var state: ChangeState
    public var reason: String?

    public init(
        id: UUID = UUID(),
        ruleID: UUID,
        unit: String,
        beforeDigest: String,
        afterDigest: String,
        generation: UInt64,
        firstSeen: Date,
        deadline: Date? = nil,
        state: ChangeState,
        reason: String? = nil
    ) {
        self.id = id
        self.ruleID = ruleID
        self.unit = unit
        self.beforeDigest = beforeDigest
        self.afterDigest = afterDigest
        self.generation = generation
        self.firstSeen = firstSeen
        self.deadline = deadline
        self.state = state
        self.reason = reason
    }

    public var revision: Revision {
        Revision(changeID: id, generation: generation, manifestDigest: afterDigest)
    }
}

/// One persisted restore/apply operation, written before disk writes for crash replay.
public struct OperationRecord: Codable, Sendable, Hashable {
    public let id: UUID
    public let changeID: UUID
    /// e.g. "revert".
    public let action: String
    /// JSON payload whose shape is defined by the caller.
    public let plan: Data
    public var progress: Int
    /// nil while in progress.
    public var result: String?
    public let startedAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        changeID: UUID,
        action: String,
        plan: Data,
        progress: Int = 0,
        result: String? = nil,
        startedAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.changeID = changeID
        self.action = action
        self.plan = plan
        self.progress = progress
        self.result = result
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }
}

/// One lock entry recorded per file, independent of in-memory state.
public struct LockRecord: Codable, Sendable, Hashable {
    public let ruleID: UUID
    /// Path relative to the rule root.
    public let path: String
    /// "<dev>:<ino>" of the locked object.
    public let identity: String
    public var originalFlags: UInt32
    public var appliedMask: UInt32
    /// planned | applied | failed | released
    public var phase: String

    public init(
        ruleID: UUID,
        path: String,
        identity: String,
        originalFlags: UInt32,
        appliedMask: UInt32,
        phase: String
    ) {
        self.ruleID = ruleID
        self.path = path
        self.identity = identity
        self.originalFlags = originalFlags
        self.appliedMask = appliedMask
        self.phase = phase
    }
}

/// One diagnostic event. Contains no file contents.
public struct EventRecord: Codable, Sendable, Hashable {
    /// 0 before insertion; appendEvent returns the record with the assigned id.
    public let id: Int64
    public let time: Date
    public let ruleID: UUID?
    public let unit: String?
    /// e.g. "change-opened", "reverted", "accepted", "external-reverted".
    public let kind: String
    /// "ok" or an error code string.
    public let result: String
    public let detail: String?

    public init(
        id: Int64 = 0,
        time: Date,
        ruleID: UUID?,
        unit: String?,
        kind: String,
        result: String,
        detail: String? = nil
    ) {
        self.id = id
        self.time = time
        self.ruleID = ruleID
        self.unit = unit
        self.kind = kind
        self.result = result
        self.detail = detail
    }
}
