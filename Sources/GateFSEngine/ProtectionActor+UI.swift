import Foundation
import GateFSContracts
import GateFSCore
import GateFSStore
import GateFSLocal

/// State transitions pushed to menu bar clients over `ProtectionActor.events()`.
public enum EngineEvent: Sendable, Hashable {
    case changeOpened(UUID)
    case changeMerged(UUID, generation: UInt64)
    case changeClosed(UUID, state: ChangeState)
    case ruleRegistered(UUID)
    case ruleRemoved(UUID)
    case ruleHealthChanged(UUID, RuleHealth)
    case conflict(UUID, reason: String)
}

/// Line-level diff of one changed file, with metadata and a busy flag for candidates no longer on disk.
public struct FileTextDiff: Codable, Sendable, Hashable {
    public let relativePath: String
    public let kind: ChangeKind
    public let isDirectory: Bool
    public let isBinary: Bool
    public let oldSize: Int?
    public let newSize: Int?
    public let oldExecutable: Bool?
    public let newExecutable: Bool?
    /// nil for directories and binary files.
    public let diff: TextDiff?
    /// Set when the on-disk candidate no longer matches the recorded digest.
    public let busy: Bool

    public init(
        relativePath: String,
        kind: ChangeKind,
        isDirectory: Bool,
        isBinary: Bool,
        oldSize: Int?,
        newSize: Int?,
        oldExecutable: Bool?,
        newExecutable: Bool?,
        diff: TextDiff?,
        busy: Bool
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.isDirectory = isDirectory
        self.isBinary = isBinary
        self.oldSize = oldSize
        self.newSize = newSize
        self.oldExecutable = oldExecutable
        self.newExecutable = newExecutable
        self.diff = diff
        self.busy = busy
    }
}

/// Detail of one change together with its per-file text diffs.
public struct ChangeTextDiff: Codable, Sendable, Hashable {
    public let detail: ChangeDetail
    public let files: [FileTextDiff]

    public init(detail: ChangeDetail, files: [FileTextDiff]) {
        self.detail = detail
        self.files = files
    }
}

/// Everything the menu bar needs in one call.
public struct EngineSnapshot: Codable, Sendable, Hashable {
    public let status: ServiceStatus
    public let pending: [ChangeSummary]
    public let recent: [ChangeSummary]
    public let generatedAt: Date

    public init(
        status: ServiceStatus,
        pending: [ChangeSummary],
        recent: [ChangeSummary],
        generatedAt: Date
    ) {
        self.status = status
        self.pending = pending
        self.recent = recent
        self.generatedAt = generatedAt
    }
}

public extension ProtectionActor {
    /// A new stream of engine events; each call returns an independent stream.
    func events() -> AsyncStream<EngineEvent> {
        let id = UUID()
        return AsyncStream<EngineEvent> { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    /// Everything the menu bar needs in one call.
    func snapshot() async throws -> EngineSnapshot {
        let status = try await status()
        let pending = try await pending()
        let recent = try await history(limit: 50)
        let generatedAt = await clock.now()
        return EngineSnapshot(
            status: status,
            pending: pending,
            recent: recent,
            generatedAt: generatedAt
        )
    }

    /// Changes the policy of a non-block rule. Refuses while the rule has active changes (PRD 2.2: decide first).
    /// Switching to or from `.block` is refused with unsupported("switching to or from block is not supported; remove and re-add the rule").
    func setPolicy(ruleID: UUID, policy: Policy) async throws -> RuleStatus {
        try requireLoaded()
        guard let record = ruleRecords[ruleID] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        let oldPolicy = record.rule.policy
        if oldPolicy == policy {
            return status(for: ruleID)
        }
        if oldPolicy == .block || policy == .block {
            throw GateFSError.unsupported(
                "switching to or from block is not supported; remove and re-add the rule"
            )
        }
        if trackers[ruleID]?.values.contains(where: { !$0.isClean }) == true {
            throw GateFSError.invalidArgument("rule has pending changes; accept or revert them first")
        }
        let activeStates: [ChangeState] = [.pending, .checking, .applying, .conflict]
        if try !store.changes(ruleID: ruleID, states: activeStates).isEmpty {
            throw GateFSError.invalidArgument("rule has pending changes; accept or revert them first")
        }

        // Monitor rules keep metadata only (PRD 1.3 / 5.1). Leaving monitor needs the baseline bytes in the
        // content store, otherwise a later revert fails with "baseline object missing".
        var recaptured: [String: CapturedUnit] = [:]
        if oldPolicy == .monitor {
            for (unit, tracker) in trackers[ruleID] ?? [:] {
                let capturedUnit: CapturedUnit
                if unitExists(rule: record.rule, unit: unit) {
                    capturedUnit = try capture(rule: record.rule, unit: unit)
                } else {
                    capturedUnit = CapturedUnit(manifest: .empty, contents: [:])
                }
                guard capturedUnit.manifest.digest == tracker.baseline.digest else {
                    throw GateFSError.busy("target changed before the policy switch: \(unit)")
                }
                recaptured[unit] = capturedUnit
            }
        }

        let oldRule = record.rule
        let newRule = Rule(
            id: oldRule.id,
            path: oldRule.path,
            kind: oldRule.kind,
            policy: policy,
            createdAt: oldRule.createdAt
        )
        // Only clean trackers survive step 4, so each one is rebuilt from its existing baseline.
        var newTrackers: [String: UnitChangeTracker] = [:]
        for (unit, oldTracker) in trackers[ruleID] ?? [:] {
            newTrackers[unit] = UnitChangeTracker(
                rule: newRule,
                unit: unit,
                baseline: oldTracker.baseline
            )
        }
        let newRecord = RuleRecord(
            rule: newRule,
            rootIdentity: record.rootIdentity,
            health: record.health,
            reasons: record.reasons,
            lastReconcileAt: record.lastReconcileAt
        )
        let now = await clock.now()
        try store.withTransaction {
            for (_, capturedUnit) in recaptured {
                try store.saveManifest(capturedUnit.manifest, contents: capturedUnit.contents)
            }
            try store.saveRule(newRecord)
            try store.appendEvent(
                EventRecord(
                    time: now,
                    ruleID: ruleID,
                    unit: nil,
                    kind: "policy-changed",
                    result: "ok",
                    detail: "\(oldPolicy.modeString) -> \(policy.modeString)"
                )
            )
        }
        ruleRecords[ruleID] = newRecord
        trackers[ruleID] = newTrackers
        emit(.ruleHealthChanged(ruleID, newRecord.health))
        return status(for: ruleID)
    }

    /// Line-level diff of every file in a change. Baseline bytes come from the content store; candidate bytes come from the store when
    /// archived there, otherwise from disk after checking the digest against the recorded candidate manifest.
    func textDiff(changeID: UUID) async throws -> ChangeTextDiff {
        let detail = try await detail(changeID: changeID)
        guard let record = try store.change(id: changeID) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        guard let rule = ruleRecords[record.ruleID]?.rule else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        let baseline = try storedManifest(record.beforeDigest)
        let candidate = try storedManifest(record.afterDigest)
        let unitRoot = revertUnitRoot(rule: rule, unit: record.unit, baseline: baseline)
        let reader = StableReader()

        var files: [FileTextDiff] = []
        files.reserveCapacity(detail.changes.count)
        for change in detail.changes {
            if change.isDirectory {
                files.append(
                    FileTextDiff(
                        relativePath: change.relativePath,
                        kind: change.kind,
                        isDirectory: true,
                        isBinary: false,
                        oldSize: nil,
                        newSize: nil,
                        oldExecutable: nil,
                        newExecutable: nil,
                        diff: nil,
                        busy: false
                    )
                )
                continue
            }

            let oldEntry = baseline.entry(at: change.relativePath)
            let newEntry = candidate.entry(at: change.relativePath)

            var oldData: Data?
            if let oldEntry, oldEntry.kind == .file {
                oldData = try store.content.get(oldEntry.digest)
            }

            var newData: Data?
            var busy = false
            if let newEntry, newEntry.kind == .file {
                if let archived = try store.content.get(newEntry.digest) {
                    newData = archived
                } else if rule.policy != .monitor {
                    // Candidate bytes are not archived while the change is pending; read from disk only if
                    // it still hashes to the recorded candidate so the diff never shows unreviewed content.
                    let path = uiJoin(unitRoot, change.relativePath)
                    if let content = try? reader.readFile(atPath: path),
                       Digesting.sha256Hex(content.data) == newEntry.digest
                    {
                        newData = content.data
                    } else {
                        busy = true
                    }
                }
            }

            var isBinary = false
            var diff: TextDiff?
            if !busy {
                let missingOld = oldEntry?.kind == .file && oldData == nil
                let missingNew = newEntry?.kind == .file && newData == nil
                if !missingOld && !missingNew {
                    let oldText = oldData.flatMap { String(data: $0, encoding: .utf8) }
                    let newText = newData.flatMap { String(data: $0, encoding: .utf8) }
                    let containsNul = (oldData?.contains(0) ?? false) || (newData?.contains(0) ?? false)
                    if containsNul || (oldData != nil && oldText == nil) || (newData != nil && newText == nil) {
                        isBinary = true
                    } else {
                        diff = TextDiff.make(
                            old: uiRedactText(oldText ?? ""),
                            new: uiRedactText(newText ?? "")
                        )
                    }
                }
            }

            files.append(
                FileTextDiff(
                    relativePath: change.relativePath,
                    kind: change.kind,
                    isDirectory: false,
                    isBinary: isBinary,
                    oldSize: oldEntry?.size,
                    newSize: newEntry?.size,
                    oldExecutable: oldEntry?.executable,
                    newExecutable: newEntry?.executable,
                    diff: diff,
                    busy: busy
                )
            )
        }
        return ChangeTextDiff(detail: detail, files: files)
    }
}

// Internal hooks shared with ProtectionActor.swift and ProtectionActor+Events.swift.

extension ProtectionActor {
    /// Fans an event out to every live stream.
    func emit(_ event: EngineEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    /// Drops a stream whose continuation terminated; safe to call for an id already removed by stopWatching().
    func removeContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }
}

private func uiJoin(_ base: String, _ name: String) -> String {
    base.hasSuffix("/") ? base + name : base + "/" + name
}

/// Redacts secrets per line while preserving the original line structure for TextDiff.make.
private func uiRedactText(_ text: String) -> String {
    guard !text.isEmpty else { return text }
    let lines = text.unicodeScalars
        .split(separator: "\n" as Unicode.Scalar, omittingEmptySubsequences: false)
        .map { Redaction.redact(String($0)) }
    return lines.joined(separator: "\n")
}
