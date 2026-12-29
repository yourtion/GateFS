import Foundation
import GateFSContracts

/// The result of feeding a manifest observation or a user decision into a tracker.
public enum TrackerTransition: Sendable, Equatable {
    case clean
    /// A new change was opened.
    case opened(changeID: UUID)
    /// The candidate changed again; generation increased, deadline unchanged.
    case merged(changeID: UUID, generation: UInt64)
    /// Current tree equals the baseline again while a change was pending.
    case externallyReverted(changeID: UUID)
    /// A pending change was accepted and became the new baseline.
    case accepted(changeID: UUID)
}

/// Pure state machine that groups edits of one unit into a single pending change.
public struct UnitChangeTracker: Sendable {
    public let rule: Rule
    /// Unit path relative to the rule root; "" for file/directory rules.
    public let unit: String
    public private(set) var baseline: Manifest
    /// The latest candidate manifest; nil when clean.
    public private(set) var candidate: Manifest?
    /// The pending change id; nil when clean.
    public private(set) var changeID: UUID?
    /// 0 when clean.
    public private(set) var generation: UInt64
    public private(set) var firstSeen: Date?
    /// nil for manual / monitor, or when clean.
    public private(set) var deadline: Date?
    /// How the last change ended: accepted / reverted / externally-reverted; nil if none yet.
    public private(set) var lastOutcome: ChangeState?
    /// Diff of the last (or current) change, baseline vs candidate.
    public private(set) var lastDiff: ManifestDiff?

    public init(rule: Rule, unit: String, baseline: Manifest) {
        self.rule = rule
        self.unit = unit
        self.baseline = baseline
        self.generation = 0
    }

    public var isClean: Bool { changeID == nil }

    public var currentDiff: ManifestDiff? {
        guard let candidate else { return nil }
        return ManifestDiff.compare(baseline: baseline, candidate: candidate)
    }

    public var revision: Revision? {
        guard let changeID, let candidate else { return nil }
        return Revision(changeID: changeID, generation: generation, manifestDigest: candidate.digest)
    }

    /// Feed the current manifest of the unit, observed at `now`.
    @discardableResult
    public mutating func observe(current: Manifest, at now: Date) -> TrackerTransition {
        guard let pendingID = changeID else {
            guard current != baseline else { return .clean }
            let id = UUID()
            changeID = id
            generation = 1
            candidate = current
            firstSeen = now
            // The countdown starts at first sight and later edits never extend it.
            deadline = rule.policy.revertDelay.map { now.addingTimeInterval(TimeInterval($0)) }
            lastDiff = ManifestDiff.compare(baseline: baseline, candidate: current)
            return .opened(changeID: id)
        }

        if current == baseline {
            lastOutcome = .externallyReverted
            clearPending()
            return .externallyReverted(changeID: pendingID)
        }

        if current == candidate {
            return .clean
        }

        candidate = current
        generation += 1
        // `deadline` and `firstSeen` stay as they were; later changes do not extend the window.
        lastDiff = ManifestDiff.compare(baseline: baseline, candidate: current)
        return .merged(changeID: pendingID, generation: generation)
    }

    /// The user decided to keep the candidate they saw (`expected`). `currentDigest` is the digest of a fresh rescan done by the caller right now.
    /// - Throws `GateFSError.invalidArgument` when there is no pending change.
    /// - Throws `GateFSError.revisionConflict(expected)` when any of: change id differs, generation differs, `expected.manifestDigest != candidate.digest`, `currentDigest != candidate.digest`.
    /// On success the candidate becomes the baseline and the tracker is clean again.
    public mutating func accept(expected: Revision, currentDigest: String) throws -> TrackerTransition {
        guard let pendingID = changeID, let pendingCandidate = candidate else {
            throw GateFSError.invalidArgument("No pending change to accept")
        }
        // Validate everything before mutating so a failed acceptance leaves the tracker untouched.
        if expected.changeID != pendingID
            || expected.generation != generation
            || expected.manifestDigest != pendingCandidate.digest
            || currentDigest != pendingCandidate.digest
        {
            throw GateFSError.revisionConflict(expected)
        }
        baseline = pendingCandidate
        lastOutcome = .accepted
        clearPending()
        return .accepted(changeID: pendingID)
    }

    /// Rebuilds a pending change from persisted state after a restart. `candidate` is the manifest recorded for that change, not a fresh scan.
    /// Precondition: the tracker is clean.
    public mutating func restorePending(
        changeID: UUID,
        generation: UInt64,
        candidate: Manifest,
        firstSeen: Date,
        deadline: Date?
    ) {
        precondition(isClean, "restorePending requires a clean tracker")
        self.changeID = changeID
        self.generation = generation
        self.candidate = candidate
        self.firstSeen = firstSeen
        self.deadline = deadline
        self.lastDiff = ManifestDiff.compare(baseline: baseline, candidate: candidate)
    }

    /// The caller restored the baseline on disk (already verified). Closes the pending change.
    public mutating func markReverted() {
        lastOutcome = .reverted
        clearPending()
    }

    private mutating func clearPending() {
        changeID = nil
        candidate = nil
        generation = 0
        firstSeen = nil
        deadline = nil
    }
}
