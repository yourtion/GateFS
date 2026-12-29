import Foundation

/// The lifecycle state of a pending or resolved change.
public enum ChangeState: String, Codable, Sendable, Hashable {
    case pending, checking, applying, conflict, accepted, reverted
    case externallyReverted = "externally-reverted"
}

/// The public, CLI-friendly description of a change for one unit.
public struct ChangeSummary: Codable, Sendable, Hashable {
    /// Change id.
    public let id: UUID
    public let ruleID: UUID
    /// Unit path relative to the rule root; "" when the rule is a single file or directory.
    public let unit: String
    /// "block" | "monitor" | "manual" | "auto-revert"
    public let mode: String
    public let state: ChangeState
    public let generation: UInt64
    public let added: Int
    public let modified: Int
    public let removed: Int
    /// nil for manual / monitor.
    public let deadline: Date?
    public let firstSeen: Date
    /// Optional human-readable reason (conflict cause, busy, …).
    public let reason: String?
    /// Optional; process attribution is a future enhancement, so always nil for now.
    public let source: String?
    /// Digest of the candidate manifest; combined with id and generation to form `revision`.
    public let candidateDigest: String

    public init(
        id: UUID,
        ruleID: UUID,
        unit: String,
        mode: String,
        state: ChangeState,
        generation: UInt64,
        added: Int,
        modified: Int,
        removed: Int,
        deadline: Date?,
        firstSeen: Date,
        reason: String? = nil,
        source: String? = nil,
        candidateDigest: String
    ) {
        self.id = id
        self.ruleID = ruleID
        self.unit = unit
        self.mode = mode
        self.state = state
        self.generation = generation
        self.added = added
        self.modified = modified
        self.removed = removed
        self.deadline = deadline
        self.firstSeen = firstSeen
        self.reason = reason
        self.source = source
        self.candidateDigest = candidateDigest
    }

    public var revision: Revision {
        Revision(changeID: id, generation: generation, manifestDigest: candidateDigest)
    }
}
