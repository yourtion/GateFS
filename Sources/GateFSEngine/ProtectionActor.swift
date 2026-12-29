import Foundation
import GateFSContracts
import GateFSCore
import GateFSStore
import GateFSLocal

/// The single writer. Serializes every command through actor isolation and keeps the in-memory trackers in step with the store.
public actor ProtectionActor {
    // Internal rather than private: the event/deadline hooks live in ProtectionActor+Events.swift.
    var ruleRecords: [UUID: RuleRecord] = [:]
    var unitRecords: [UUID: [String: UnitRecord]] = [:]
    var trackers: [UUID: [String: UnitChangeTracker]] = [:]
    var loaded = false
    let store: StateStore
    let scanner: GateFSLocal.Scanner
    let clock: any EngineClock
    private let stateDirectory: String
    private let lock: StateDirectoryLock

    var watcher: FSEventWatcher?
    var eventTask: Task<Void, Never>?
    var debounceTasks: [UUID: Task<Void, Never>] = [:]
    var deadlineTasks: [UUID: [String: Task<Void, Never>]] = [:]
    var patrolTask: Task<Void, Never>?
    let executor: RestoreExecutor
    let quietPeriod: Duration
    let patrolInterval: Duration

    private static let activeStates: [ChangeState] = [.pending, .checking, .applying, .conflict]

    /// Opens (locking) the state directory and creates the store. Does not load state; call `load()` or use `open(...)`.
    public init(
        stateDirectory: String,
        scanner: GateFSLocal.Scanner = GateFSLocal.Scanner(),
        clock: any EngineClock,
        quietPeriod: Duration = .milliseconds(300),
        patrolInterval: Duration = .seconds(60)
    ) throws {
        self.stateDirectory = stateDirectory
        self.scanner = scanner
        self.clock = clock
        self.executor = RestoreExecutor()
        self.quietPeriod = quietPeriod
        self.patrolInterval = patrolInterval
        let directoryLock = try StateDirectoryLock(path: stateDirectory)
        self.lock = directoryLock
        self.store = try StateStore(directory: URL(fileURLWithPath: stateDirectory))
    }

    /// init + load().
    public static func open(
        stateDirectory: String,
        scanner: GateFSLocal.Scanner = GateFSLocal.Scanner(),
        clock: any EngineClock,
        quietPeriod: Duration = .milliseconds(300),
        patrolInterval: Duration = .seconds(60)
    ) async throws -> ProtectionActor {
        let actor = try ProtectionActor(
            stateDirectory: stateDirectory,
            scanner: scanner,
            clock: clock,
            quietPeriod: quietPeriod,
            patrolInterval: patrolInterval
        )
        try await actor.load()
        return actor
    }

    /// Loads rules, units, baselines and active changes from the store. Must be called once before any other method; others throw GateFSError.serviceUnavailable("engine not loaded") before that.
    public func load() async throws {
        let rules = try store.rules()
        for var record in rules {
            ruleRecords[record.rule.id] = record
            let units = try store.units(ruleID: record.rule.id)
            var unitMap: [String: UnitRecord] = [:]
            for unit in units {
                unitMap[unit.relativePath] = unit
            }
            unitRecords[record.rule.id] = unitMap

            let active = try store.changes(ruleID: record.rule.id, states: Self.activeStates)
            var trackerMap: [String: UnitChangeTracker] = [:]
            var recordChanged = false

            for unit in units {
                guard let baseline = try store.manifest(digest: unit.baselineDigest) else {
                    record.health = .degraded
                    let reason = "baseline manifest missing: \(unit.relativePath)"
                    if !record.reasons.contains(reason) {
                        record.reasons.append(reason)
                    }
                    recordChanged = true
                    continue
                }
                var tracker = UnitChangeTracker(
                    rule: record.rule,
                    unit: unit.relativePath,
                    baseline: baseline
                )
                if let change = active.first(where: { $0.unit == unit.relativePath }),
                   let candidate = try store.manifest(digest: change.afterDigest) {
                    tracker.restorePending(
                        changeID: change.id,
                        generation: change.generation,
                        candidate: candidate,
                        firstSeen: change.firstSeen,
                        deadline: change.deadline
                    )
                }
                trackerMap[unit.relativePath] = tracker
            }

            for change in active where unitMap[change.unit] == nil {
                record.health = .degraded
                let reason = "active change without unit: \(change.unit)"
                if !record.reasons.contains(reason) {
                    record.reasons.append(reason)
                }
                recordChanged = true
            }
            trackers[record.rule.id] = trackerMap

            if recordChanged {
                try store.saveRule(record)
                ruleRecords[record.rule.id] = record
            }
        }
        loaded = true
        // Rebuild timers for pending changes whose deadline is still in the future; expired ones are left alone.
        let now = await clock.now()
        for (ruleID, trackerMap) in trackers {
            for (unit, tracker) in trackerMap {
                guard !tracker.isClean,
                      let changeID = tracker.changeID,
                      let deadline = tracker.deadline,
                      deadline > now
                else { continue }
                scheduleDeadline(ruleID: ruleID, unit: unit, changeID: changeID, deadline: deadline)
            }
        }
    }

    /// Adds a rule (PRD 2.2: preflight → show → confirm → baseline → re-verify). The caller has already confirmed the path.
    public func register(path: String, kind: TargetKind, policy: Policy) async throws -> RuleStatus {
        try requireLoaded()
        let preflight = try Preflight.inspect(path: path, kind: kind, stateDirectory: stateDirectory)

        if policy == .block {
            throw GateFSError.unsupported("block policy is not available yet")
        }
        let canonicalPath = preflight.canonicalPath
        if try store.rule(atPath: canonicalPath) != nil {
            throw GateFSError.invalidArgument("path already managed: \(canonicalPath)")
        }
        for existing in try store.rules() {
            if Self.overlaps(existing.rule.path, canonicalPath) {
                throw GateFSError.invalidArgument("overlaps existing rule: \(existing.rule.path)")
            }
        }

        let now = await clock.now()
        let rule = Rule(id: UUID(), path: canonicalPath, kind: kind, policy: policy, createdAt: now)
        var warnings: [String] = []
        var unitPaths: [String]
        switch kind {
        case .skillsRoot:
            let children = try scanner.children(of: canonicalPath)
            var names: [String] = []
            for child in children {
                switch child.type {
                case .directory, .file:
                    names.append(child.name)
                case .symlink:
                    warnings.append("skipped symbolic link child: \(child.name)")
                case .other:
                    warnings.append("skipped special file child: \(child.name)")
                }
            }
            unitPaths = names.sorted()
        case .directory, .file:
            unitPaths = [""]
        }

        var captured: [String: CapturedUnit] = [:]
        try store.withTransaction {
            // Insert the rule row first: units.rule_id has a foreign key and SQLite checks it per statement,
            // even inside one transaction. A rollback on any later failure removes the rule as well.
            let record = RuleRecord(
                rule: rule,
                rootIdentity: preflight.identity.description,
                health: .running,
                reasons: warnings,
                lastReconcileAt: now
            )
            try store.saveRule(record)
            for rel in unitPaths {
                let unit = try capture(rule: rule, unit: rel)
                captured[rel] = unit
                try store.saveManifest(unit.manifest, contents: unit.contents)
                try store.saveUnit(
                    UnitRecord(
                        ruleID: rule.id,
                        relativePath: rel,
                        baselineDigest: unit.manifest.digest,
                        generation: 0
                    )
                )
            }
            // Re-verify after the baseline is written; a mismatch rolls the transaction back.
            for rel in unitPaths {
                guard let capturedUnit = captured[rel] else {
                    throw GateFSError.storageFailure("missing capture for unit \(rel)")
                }
                let again = try scanOnly(rule: rule, unit: rel)
                if again.digest != capturedUnit.manifest.digest {
                    throw GateFSError.busy("target changed during registration: \(rel)")
                }
            }
            try store.appendEvent(
                EventRecord(
                    time: now,
                    ruleID: rule.id,
                    unit: nil,
                    kind: "rule-registered",
                    result: "ok"
                )
            )
        }

        var unitMap: [String: UnitRecord] = [:]
        var trackerMap: [String: UnitChangeTracker] = [:]
        for rel in unitPaths {
            guard let unit = captured[rel] else {
                throw GateFSError.storageFailure("missing capture for unit \(rel)")
            }
            unitMap[rel] = UnitRecord(
                ruleID: rule.id,
                relativePath: rel,
                baselineDigest: unit.manifest.digest,
                generation: 0
            )
            trackerMap[rel] = UnitChangeTracker(rule: rule, unit: rel, baseline: unit.manifest)
        }
        ruleRecords[rule.id] = RuleRecord(
            rule: rule,
            rootIdentity: preflight.identity.description,
            health: .running,
            reasons: warnings,
            lastReconcileAt: now
        )
        unitRecords[rule.id] = unitMap
        trackers[rule.id] = trackerMap
        await refreshWatcherIfNeeded()
        return status(for: rule.id)
    }

    /// Rescans every unit of one rule and updates change records.
    public func reconcile(_ id: UUID) async throws {
        try requireLoaded()
        guard var record = ruleRecords[id] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        let now = await clock.now()

        // Root identity drift means the rule no longer refers to the object it was created on.
        guard let rootAttributes = try? PathInspector.attributes(atPath: record.rule.path),
              rootAttributes.identity.description == record.rootIdentity
        else {
            record.health = .degraded
            record.reasons = ["root replaced or missing"]
            try store.saveRule(record)
            ruleRecords[id] = record
            return
        }

        var planned = Set<String>()
        switch record.rule.kind {
        case .skillsRoot:
            let children: [DirectoryChild]
            do {
                children = try scanner.children(of: record.rule.path)
            } catch {
                record.health = .degraded
                record.reasons = ["root replaced or missing"]
                try store.saveRule(record)
                ruleRecords[id] = record
                return
            }
            for child in children where child.type == .directory || child.type == .file {
                planned.insert(child.name)
            }
            if let existingUnits = unitRecords[id] {
                planned.formUnion(existingUnits.keys)
            }
        case .directory, .file:
            planned.insert("")
        }

        for rel in planned.sorted() {
            let exists = unitExists(rule: record.rule, unit: rel)
            let current: Manifest
            if exists {
                do {
                    current = try scanOnly(rule: record.rule, unit: rel)
                } catch let error as GateFSError {
                    try store.appendEvent(
                        EventRecord(
                            time: now,
                            ruleID: id,
                            unit: rel,
                            kind: "unit-unreadable",
                            result: error.code
                        )
                    )
                    Self.appendReason(Self.message(of: error), to: &record.reasons)
                    continue
                }
            } else {
                current = .empty
            }

            var tracker: UnitChangeTracker
            if let existing = trackers[id]?[rel] {
                tracker = existing
            } else {
                let baseline: Manifest
                if let baselineDigest = unitRecords[id]?[rel]?.baselineDigest {
                    baseline = try storedManifest(baselineDigest)
                } else {
                    baseline = .empty
                }
                tracker = UnitChangeTracker(rule: record.rule, unit: rel, baseline: baseline)
            }

            let transition = tracker.observe(current: current, at: now)
            switch transition {
            case .opened(let changeID):
                var newUnitRecord: UnitRecord?
                try store.withTransaction {
                    if unitRecords[id]?[rel] == nil {
                        let unitRecord = UnitRecord(
                            ruleID: id,
                            relativePath: rel,
                            baselineDigest: tracker.baseline.digest,
                            generation: 0
                        )
                        try store.saveUnit(unitRecord)
                        newUnitRecord = unitRecord
                    }
                    try store.saveManifest(current)
                    try store.saveChange(
                        ChangeRecord(
                            id: changeID,
                            ruleID: id,
                            unit: rel,
                            beforeDigest: tracker.baseline.digest,
                            afterDigest: current.digest,
                            generation: 1,
                            firstSeen: now,
                            deadline: tracker.deadline,
                            state: .pending,
                            reason: nil
                        )
                    )
                    try store.appendEvent(
                        EventRecord(
                            time: now,
                            ruleID: id,
                            unit: rel,
                            kind: "change-opened",
                            result: "ok"
                        )
                    )
                }
                if let newUnitRecord {
                    unitRecords[id, default: [:]][rel] = newUnitRecord
                }
                scheduleDeadline(ruleID: id, unit: rel, changeID: changeID, deadline: tracker.deadline)
            case .merged(let changeID, _):
                guard var changeRecord = try store.change(id: changeID) else {
                    throw GateFSError.storageFailure("active change record missing")
                }
                changeRecord.afterDigest = current.digest
                changeRecord.generation = tracker.generation
                try store.withTransaction {
                    try store.saveManifest(current)
                    try store.saveChange(changeRecord)
                    try store.appendEvent(
                        EventRecord(
                            time: now,
                            ruleID: id,
                            unit: rel,
                            kind: "change-merged",
                            result: "ok"
                        )
                    )
                }
            case .externallyReverted(let changeID):
                guard var changeRecord = try store.change(id: changeID) else {
                    throw GateFSError.storageFailure("active change record missing")
                }
                changeRecord.state = .externallyReverted
                changeRecord.reason = "external revert"
                try store.withTransaction {
                    try store.saveChange(changeRecord)
                    try store.appendEvent(
                        EventRecord(
                            time: now,
                            ruleID: id,
                            unit: rel,
                            kind: "external-reverted",
                            result: "ok"
                        )
                    )
                }
                cancelDeadline(ruleID: id, unit: rel)
            case .clean, .accepted:
                break
            }
            trackers[id, default: [:]][rel] = tracker
        }

        record.lastReconcileAt = now
        try store.saveRule(record)
        ruleRecords[id] = record
    }

    public func reconcileAll() async throws {
        try requireLoaded()
        let ids = Array(ruleRecords.keys)
        for id in ids {
            try await reconcile(id)
        }
    }

    /// Active changes (pending / checking / applying / conflict), oldest first.
    public func pending() async throws -> [ChangeSummary] {
        try requireLoaded()
        let records = try store.changes(ruleID: nil, states: Self.activeStates)
        var summaries: [ChangeSummary] = []
        for changeRecord in records {
            guard let rule = ruleRecords[changeRecord.ruleID]?.rule else { continue }
            summaries.append(try summary(for: changeRecord, rule: rule).summary)
        }
        summaries.sort { $0.firstSeen < $1.firstSeen }
        return summaries
    }

    public func detail(changeID: UUID) async throws -> ChangeDetail {
        try requireLoaded()
        guard let changeRecord = try store.change(id: changeID) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        guard let rule = ruleRecords[changeRecord.ruleID]?.rule else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        let built = try summary(for: changeRecord, rule: rule)
        return ChangeDetail(
            summary: built.summary,
            changes: built.diff.changes,
            unitPath: unitRoot(rule: rule, rel: changeRecord.unit)
        )
    }

    public func status() async throws -> ServiceStatus {
        try requireLoaded()
        let rules = ruleRecords.values
            .sorted { $0.rule.createdAt < $1.rule.createdAt }
            .map { record in
                RuleStatus(
                    ruleID: record.rule.id,
                    path: record.rule.path,
                    kind: record.rule.kind,
                    mode: record.rule.policy.modeString,
                    health: record.health,
                    unitCount: unitRecords[record.rule.id]?.count ?? 0,
                    pendingCount: trackers[record.rule.id]?.values.filter { !$0.isClean }.count ?? 0,
                    lastReconcileAt: record.lastReconcileAt,
                    reasons: record.reasons
                )
            }
        let pendingCount = try await pending().count
        return ServiceStatus(state: "running", rules: rules, pendingCount: pendingCount)
    }

    /// Refuses with GateFSError.invalidArgument while the rule has any active change.
    public func remove(ruleID: UUID) async throws {
        try requireLoaded()
        guard ruleRecords[ruleID] != nil else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        if trackers[ruleID]?.values.contains(where: { !$0.isClean }) == true {
            throw GateFSError.invalidArgument("rule has pending changes; accept or revert them first")
        }
        var knownUnits = Set<String>()
        if let map = unitRecords[ruleID] { knownUnits.formUnion(map.keys) }
        if let map = trackers[ruleID] { knownUnits.formUnion(map.keys) }
        for unit in knownUnits {
            cancelDeadline(ruleID: ruleID, unit: unit)
        }
        cancelDebounce(ruleID: ruleID)
        try store.withTransaction {
            try store.deleteRule(id: ruleID)
        }
        ruleRecords.removeValue(forKey: ruleID)
        unitRecords.removeValue(forKey: ruleID)
        trackers.removeValue(forKey: ruleID)
    }

    /// Advances a ManualClock; with any other clock throws GateFSError.unsupported("clock is not adjustable").
    public func advanceClock(bySeconds seconds: Int) async throws {
        try requireLoaded()
        guard let manual = clock as? ManualClock else {
            throw GateFSError.unsupported("clock is not adjustable")
        }
        await manual.advance(bySeconds: seconds)
    }

    // MARK: - Private

    func requireLoaded() throws {
        guard loaded else {
            throw GateFSError.serviceUnavailable("engine not loaded")
        }
    }

    private static func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: "/")
        let right = rhs.split(separator: "/")
        let shared = min(left.count, right.count)
        return left.prefix(shared).elementsEqual(right.prefix(shared))
    }

    private func unitRoot(rule: Rule, rel: String) -> String {
        rel.isEmpty ? rule.path : rule.path + "/" + rel
    }

    func isFileUnit(rule: Rule, rel: String) -> Bool {
        if rule.kind == .file { return true }
        // A loose child file under a skills root is a file unit of its own (PRD 2.1).
        let root = unitRoot(rule: rule, rel: rel)
        return (try? PathInspector.attributes(atPath: root))?.type == .file
    }

    func capture(rule: Rule, unit rel: String) throws -> CapturedUnit {
        let root = unitRoot(rule: rule, rel: rel)
        if isFileUnit(rule: rule, rel: rel) {
            return try scanner.captureFile(root)
        }
        return try scanner.captureDirectory(root: root)
    }

    func scanOnly(rule: Rule, unit rel: String) throws -> Manifest {
        let root = unitRoot(rule: rule, rel: rel)
        if isFileUnit(rule: rule, rel: rel) {
            return try scanner.scanFile(root)
        }
        return try scanner.scanDirectory(root: root)
    }

    func unitExists(rule: Rule, unit rel: String) -> Bool {
        (try? PathInspector.attributes(atPath: unitRoot(rule: rule, rel: rel))) != nil
    }

    private func status(for id: UUID) -> RuleStatus {
        guard let record = ruleRecords[id] else {
            // Callers only ask for ids they just inserted; keep a well-formed fallback without force unwrapping.
            return RuleStatus(
                ruleID: id,
                path: "",
                kind: .directory,
                mode: "",
                health: .initializing,
                unitCount: 0,
                pendingCount: 0,
                lastReconcileAt: nil,
                reasons: []
            )
        }
        return RuleStatus(
            ruleID: record.rule.id,
            path: record.rule.path,
            kind: record.rule.kind,
            mode: record.rule.policy.modeString,
            health: record.health,
            unitCount: unitRecords[record.rule.id]?.count ?? 0,
            pendingCount: trackers[record.rule.id]?.values.filter { !$0.isClean }.count ?? 0,
            lastReconcileAt: record.lastReconcileAt,
            reasons: record.reasons
        )
    }

    func summary(
        for changeRecord: ChangeRecord,
        rule: Rule
    ) throws -> (summary: ChangeSummary, diff: ManifestDiff) {
        // A missing row means an empty manifest (nothing was ever stored for it); a read failure must surface
        // instead of being mistaken for "nothing existed", which would report every file as added.
        let baseline = try storedManifest(changeRecord.beforeDigest)
        let candidate = try storedManifest(changeRecord.afterDigest)
        let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)
        let summary = ChangeSummary(
            id: changeRecord.id,
            ruleID: changeRecord.ruleID,
            unit: changeRecord.unit,
            mode: rule.policy.modeString,
            state: changeRecord.state,
            generation: changeRecord.generation,
            added: diff.added,
            modified: diff.modified,
            removed: diff.removed,
            deadline: changeRecord.deadline,
            firstSeen: changeRecord.firstSeen,
            reason: changeRecord.reason,
            source: nil,
            candidateDigest: changeRecord.afterDigest
        )
        return (summary, diff)
    }

    static func message(of error: GateFSError) -> String {
        switch error {
        case .invalidArgument(let message),
             .unsupported(let message),
             .serviceUnavailable(let message),
             .unauthorized(let message),
             .storageFailure(let message),
             .ioFailure(let message),
             .busy(let message),
             .timedOut(let message):
            return message
        case .revisionConflict(let revision):
            return "revision conflict \(revision.changeID)"
        }
    }

    /// nil from the store means the digest was never stored (an empty manifest); any storage error propagates.
    func storedManifest(_ digest: String) throws -> Manifest {
        try store.manifest(digest: digest) ?? .empty
    }

    private static func appendReason(_ reason: String, to reasons: inout [String]) {
        if !reasons.contains(reason) {
            reasons.append(reason)
        }
    }
}
