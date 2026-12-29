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
    /// Internal so tests can inject `failingPath`; production uses the default instance.
    var lockManager = LockManager()
    private let stateDirectory: String
    private let lock: StateDirectoryLock

    var watcher: FSEventWatcher?
    var eventTask: Task<Void, Never>?
    var debounceTasks: [UUID: Task<Void, Never>] = [:]
    /// Real-clock instant a rule's path first went dirty while its debounce kept being pushed out; after
    /// `maxDebounceWait` the next event reconciles at once (PRD 3.1: under continuous writes, reconcile at
    /// least every 2 seconds).
    var debounceDirtySince: [UUID: ContinuousClock.Instant] = [:]
    var deadlineTasks: [UUID: [String: Task<Void, Never>]] = [:]
    /// Generation of each armed deadline's candidate; a deadline only reverts while it still matches (PRD 3.1).
    var deadlineGenerations: [UUID: [String: UInt64]] = [:]
    /// Units paused after repeated automatic reverts (PRD 5.4); persisted as a rule reason.
    var pausedUnits: [UUID: Set<String>] = [:]
    /// Live UI event streams keyed by stream id; managed by ProtectionActor+UI.swift.
    var eventContinuations: [UUID: AsyncStream<EngineEvent>.Continuation] = [:]
    var patrolTask: Task<Void, Never>?
    /// True between `startWatching()` and `stopWatching()`; a register while armed with no rules creates the watcher.
    var watchingRequested = false
    let executor: RestoreExecutor
    let quietPeriod: Duration
    let maxDebounceWait: Duration
    let patrolInterval: Duration
    let faults: FaultInjector

    private static let activeStates: [ChangeState] = [.pending, .checking, .applying, .conflict]

    /// Opens (locking) the state directory and creates the store. Does not load state; call `load()` or use `open(...)`.
    public init(
        stateDirectory: String,
        scanner: GateFSLocal.Scanner = GateFSLocal.Scanner(),
        clock: any EngineClock,
        quietPeriod: Duration = .milliseconds(300),
        maxDebounceWait: Duration = .seconds(2),
        patrolInterval: Duration = .seconds(60),
        faults: FaultInjector = FaultInjector()
    ) throws {
        self.stateDirectory = stateDirectory
        self.scanner = scanner
        self.clock = clock
        self.executor = RestoreExecutor()
        self.quietPeriod = quietPeriod
        self.maxDebounceWait = maxDebounceWait
        self.patrolInterval = patrolInterval
        self.faults = faults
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
        maxDebounceWait: Duration = .seconds(2),
        patrolInterval: Duration = .seconds(60),
        faults: FaultInjector = FaultInjector()
    ) async throws -> ProtectionActor {
        let actor = try ProtectionActor(
            stateDirectory: stateDirectory,
            scanner: scanner,
            clock: clock,
            quietPeriod: quietPeriod,
            maxDebounceWait: maxDebounceWait,
            patrolInterval: patrolInterval,
            faults: faults
        )
        try await actor.load()
        return actor
    }

    /// Loads state from the store following PRD 6.1: rules and active changes, unfinished restore operations,
    /// resume restorable reverts, reconcile, rebuild timers. Must be called once before any other method;
    /// others throw GateFSError.serviceUnavailable("engine not loaded") before that.
    public func load() async throws {
        // 1. Rules, units, baselines and active changes.
        let rules = try store.rules()
        for var record in rules {
            ruleRecords[record.rule.id] = record
            for reason in record.reasons {
                if let unit = Self.pausedUnit(fromReason: reason) {
                    pausedUnits[record.rule.id, default: []].insert(unit)
                }
            }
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

        // 1b. Block rules: verify persisted locks, resume an interrupted apply, or surface a rolled-back lock.
        try await loadBlockRules()

        // 2. Unfinished restore operations (PRD 6.1 step 2): record the real outcome, resume only when the
        //    tree still equals the expected old value, otherwise surface a conflict.
        var resumable: [UUID] = []
        var resumeFromByChange: [UUID: Int] = [:]
        for var op in try store.unfinishedOperations() {
            guard let change = try store.change(id: op.changeID),
                  let rule = ruleRecords[change.ruleID]?.rule,
                  let tracker = trackers[change.ruleID]?[change.unit]
            else {
                op.result = "interrupted"
                op.updatedAt = await clock.now()
                try store.saveOperation(op)
                continue
            }
            guard let plan = try? JSONCodec.decoder.decode(RestorePlan.self, from: op.plan),
                  let current = try? rescanUnit(rule: rule, unit: change.unit)
            else {
                op = try await markInterrupted(change, operation: op)
                continue
            }
            let baseline = try storedManifest(plan.baselineDigest)
            if current.digest == baseline.digest {
                let now = await clock.now()
                op.result = "applied"
                op.progress = plan.steps.count
                op.updatedAt = now
                var completed = change
                completed.state = .reverted
                completed.reason = "completed after restart"
                try store.withTransaction {
                    try store.saveOperation(op)
                    try store.saveChange(completed)
                    try store.appendEvent(
                        EventRecord(
                            time: now,
                            ruleID: change.ruleID,
                            unit: change.unit,
                            kind: "reverted",
                            result: "ok",
                            detail: "recovered"
                        )
                    )
                }
                var closedTracker = tracker
                closedTracker.markReverted()
                trackers[change.ruleID, default: [:]][change.unit] = closedTracker
                cancelDeadline(ruleID: change.ruleID, unit: change.unit)
            } else if current.digest == plan.candidateDigest {
                resumable.append(change.id)
            } else if op.progress > 0,
                      op.progress < plan.steps.count,
                      completedPrefix(
                          plan: plan,
                          rule: rule,
                          unit: change.unit,
                          baseline: baseline,
                          stepCount: op.progress
                      )
            {
                // Part of the plan ran before the crash: replay from the verified prefix.
                resumable.append(change.id)
                resumeFromByChange[change.id] = op.progress
            } else {
                op = try await markInterrupted(change, operation: op)
            }
        }

        // 3. Mark loaded so reconcileAll and the helpers below are usable.
        loaded = true

        // 4. Continue restorable reverts before the reconcile below, which would otherwise read the
        //    half-restored tree as a new candidate and record a false merge.
        for changeID in resumable {
            guard let change = try? store.change(id: changeID) else { continue }
            _ = try? await performRevert(
                ruleID: change.ruleID,
                unit: change.unit,
                changeID: changeID,
                trigger: "resumed after restart",
                resumeFrom: resumeFromByChange[changeID] ?? 0
            )
            let now = await clock.now()
            // The abandoned operation is superseded by the new one performRevert just recorded.
            for var stale in (try? store.operations(changeID: changeID)) ?? [] where stale.result == nil {
                stale.result = "interrupted"
                stale.updatedAt = now
                try? store.saveOperation(stale)
            }
        }

        // 5. Compare persisted baselines with the current tree. A candidate that only changed while offline
        //    cannot be reverted at an already-passed deadline; it becomes a conflict for the user to re-check.
        let reconcileNow = await clock.now()
        let generationsBefore = pendingGenerations()
        try await reconcileAll()
        try await conflictExpiredChanges(
            generationsBefore: generationsBefore,
            now: reconcileNow,
            reason: "deadline passed while offline and the candidate changed; re-check to decide"
        )

        // 6. Rebuild every timer, expired or not: an expired sleep returns at once and handleDeadline decides
        //    between restoring and conflicting. Conflicted changes stay parked until re-check.
        for (ruleID, trackerMap) in trackers {
            for (unit, tracker) in trackerMap {
                guard !tracker.isClean,
                      let changeID = tracker.changeID,
                      let deadline = tracker.deadline,
                      let stored = try? store.change(id: changeID),
                      stored.state != .conflict
                else { continue }
                scheduleDeadline(ruleID: ruleID, unit: unit, changeID: changeID, deadline: deadline)
            }
        }
    }

    /// Adds a rule (PRD 2.2: preflight → show → confirm → baseline → re-verify). The caller has already confirmed the path.
    public func register(path: String, kind: TargetKind, policy: Policy) async throws -> RuleStatus {
        try requireLoaded()
        let preflight = try Preflight.inspect(path: path, kind: kind, stateDirectory: stateDirectory)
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

        if policy == .block {
            return try await registerBlock(
                rule: rule,
                preflight: preflight,
                unitPaths: unitPaths,
                warnings: warnings,
                now: now
            )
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
                let unit: CapturedUnit
                if policy == .monitor {
                    // Monitor stores metadata only: no content objects (PRD 1.3 / 5.1).
                    let manifest = try scanOnly(rule: rule, unit: rel)
                    unit = CapturedUnit(manifest: manifest, contents: [:])
                    captured[rel] = unit
                    try store.saveManifest(manifest)
                } else {
                    unit = try capture(rule: rule, unit: rel)
                    captured[rel] = unit
                    try store.saveManifest(unit.manifest, contents: unit.contents)
                }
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
        if watchingRequested && watcher == nil {
            try await startWatching()
        } else {
            await refreshWatcherIfNeeded()
        }
        emit(.ruleRegistered(rule.id))
        return status(for: rule.id)
    }

    // MARK: - Block policy

    /// Registers a block rule: plan the lock set, persist baseline metadata plus lock records, apply, verify.
    /// On a partial failure everything applied by this call is rolled back and the rule stays registered as degraded.
    private func registerBlock(
        rule: Rule,
        preflight: PreflightResult,
        unitPaths: [String],
        warnings: [String],
        now: Date
    ) async throws -> RuleStatus {
        let plan = try lockManager.plan(ruleID: rule.id, root: preflight.canonicalPath, kind: rule.kind)
        let knownLimitations = LockManager.knownLimitations
        var manifests: [String: Manifest] = [:]

        try store.withTransaction {
            let record = RuleRecord(
                rule: rule,
                rootIdentity: preflight.identity.description,
                health: .initializing,
                reasons: knownLimitations,
                lastReconcileAt: now
            )
            try store.saveRule(record)
            for rel in unitPaths {
                // Block rules store metadata only: no content objects (PRD 1.3 / 5.1).
                let manifest = try scanOnly(rule: rule, unit: rel)
                manifests[rel] = manifest
                try store.saveManifest(manifest)
                try store.saveUnit(
                    UnitRecord(
                        ruleID: rule.id,
                        relativePath: rel,
                        baselineDigest: manifest.digest,
                        generation: 0
                    )
                )
            }
            for entry in plan.entries {
                try store.saveLock(
                    LockRecord(
                        ruleID: rule.id,
                        path: entry.relativePath,
                        identity: entry.identity.description,
                        originalFlags: entry.originalFlags,
                        appliedMask: entry.appliedMask,
                        phase: "planned"
                    )
                )
            }
        }

        var outcome: LockApplyOutcome
        do {
            outcome = try lockManager.apply(plan) { entry, applied in
                try? self.store.saveLock(
                    LockRecord(
                        ruleID: rule.id,
                        path: entry.relativePath,
                        identity: entry.identity.description,
                        originalFlags: entry.originalFlags,
                        appliedMask: entry.appliedMask,
                        phase: applied ? "applied" : "planned"
                    )
                )
            }
        } catch let error as GateFSError {
            guard let first = plan.entries.first else { throw error }
            outcome = LockApplyOutcome(
                applied: [],
                failed: (entry: first, error: error),
                rolledBack: [],
                rollbackFailures: []
            )
        }

        if outcome.failed != nil {
            let reason = Self.lockFailureReason(outcome)
            let degraded = RuleRecord(
                rule: rule,
                rootIdentity: preflight.identity.description,
                health: .degraded,
                reasons: knownLimitations + [reason],
                lastReconcileAt: now
            )
            populateBlockMemory(rule: rule, record: degraded, unitPaths: unitPaths, manifests: manifests)
            try markLockRecordsFailed(ruleID: rule.id, outcome: outcome, now: now)
            try store.saveRule(degraded)
            if watchingRequested && watcher == nil {
                try? await startWatching()
            } else {
                await refreshWatcherIfNeeded()
            }
            throw GateFSError.ioFailure(reason)
        }

        let running = RuleRecord(
            rule: rule,
            rootIdentity: preflight.identity.description,
            health: .running,
            reasons: knownLimitations,
            lastReconcileAt: now
        )
        try store.withTransaction {
            try store.saveRule(running)
            try store.appendEvent(
                EventRecord(
                    time: now,
                    ruleID: rule.id,
                    unit: nil,
                    kind: "rule-locked",
                    result: "ok"
                )
            )
        }
        populateBlockMemory(rule: rule, record: running, unitPaths: unitPaths, manifests: manifests)
        if watchingRequested && watcher == nil {
            try await startWatching()
        } else {
            await refreshWatcherIfNeeded()
        }
        emit(.ruleRegistered(rule.id))
        return status(for: rule.id)
    }

    /// Rebuilds block rule state on startup: verify intact locks, resume an interrupted apply, or surface a
    /// previous rollback. Never silently re-locks objects that were recorded as rolled back.
    private func loadBlockRules() async throws {
        let now = await clock.now()
        let blockIDs = ruleRecords.values
            .filter { $0.rule.policy == .block }
            .map(\.rule.id)
        for id in blockIDs {
            guard var record = ruleRecords[id] else { continue }
            let locks = try store.locks(ruleID: id)
            if locks.isEmpty { continue }

            if locks.allSatisfy({ $0.phase == "applied" }) {
                let plan = try lockPlan(for: record)
                let drifts = lockManager.verify(plan)
                if !drifts.isEmpty {
                    var reasons = LockManager.knownLimitations
                    for drift in drifts {
                        Self.appendReason(Self.lockLostReason(drift), to: &reasons)
                    }
                    record.health = .degraded
                    record.reasons = reasons
                    try store.saveRule(record)
                    ruleRecords[id] = record
                }
                continue
            }

            if locks.contains(where: { $0.phase == "planned" }) {
                let plan = try lockPlan(for: record)
                var outcome: LockApplyOutcome
                do {
                    outcome = try lockManager.apply(plan) { entry, applied in
                        try? self.store.saveLock(
                            LockRecord(
                                ruleID: id,
                                path: entry.relativePath,
                                identity: entry.identity.description,
                                originalFlags: entry.originalFlags,
                                appliedMask: entry.appliedMask,
                                phase: applied ? "applied" : "planned"
                            )
                        )
                    }
                } catch let error as GateFSError {
                    guard let first = plan.entries.first else { throw error }
                    outcome = LockApplyOutcome(
                        applied: [],
                        failed: (entry: first, error: error),
                        rolledBack: [],
                        rollbackFailures: []
                    )
                }
                if outcome.failed != nil {
                    _ = try degradeForLockFailure(ruleID: id, outcome: outcome, now: now)
                } else {
                    for var stored in try store.locks(ruleID: id) where stored.phase != "applied" {
                        stored.phase = "applied"
                        try store.saveLock(stored)
                    }
                    record.health = .running
                    record.reasons = LockManager.knownLimitations
                    try store.saveRule(record)
                    ruleRecords[id] = record
                }
                continue
            }

            var reasons = LockManager.knownLimitations
            for reason in record.reasons
            where !LockManager.knownLimitations.contains(reason) {
                Self.appendReason(reason, to: &reasons)
            }
            Self.appendReason(Self.blockRolledBackReason, to: &reasons)
            record.health = .degraded
            record.reasons = reasons
            try store.saveRule(record)
            ruleRecords[id] = record
        }
    }

    /// Block rules only verify their locks; they never scan for changes or produce change records.
    private func reconcileBlock(ruleID: UUID, record: RuleRecord, now: Date) throws {
        var record = record
        let previousHealth = record.health
        let plan = try lockPlan(for: record)
        let drifts = lockManager.verify(plan)
        if drifts.isEmpty {
            let otherReasons = record.reasons.filter {
                !$0.hasPrefix(Self.lockLostPrefix) && !LockManager.knownLimitations.contains($0)
            }
            record.reasons = LockManager.knownLimitations + otherReasons
            if otherReasons.isEmpty {
                record.health = .running
            }
        } else {
            var reasons = LockManager.knownLimitations
            for drift in drifts {
                Self.appendReason(Self.lockLostReason(drift), to: &reasons)
            }
            record.health = .degraded
            record.reasons = reasons
            try store.appendEvent(
                EventRecord(
                    time: now,
                    ruleID: ruleID,
                    unit: nil,
                    kind: "lock-drift",
                    result: "ok",
                    detail: reasons.dropFirst(LockManager.knownLimitations.count).joined(separator: "; ")
                )
            )
        }
        record.lastReconcileAt = now
        try store.saveRule(record)
        ruleRecords[ruleID] = record
        if record.health != previousHealth {
            emit(.ruleHealthChanged(ruleID, record.health))
        }
    }

    /// Test seam for injecting a failing chflags path (Swift does not allow mutating actor state from outside).
    func setLockManagerFailingPath(_ path: String?) {
        lockManager.failingPath = path
    }

    /// Rebuilds a lock plan from persisted lock records; skips malformed identities.
    func lockPlan(for record: RuleRecord) throws -> LockPlan {
        let records = try store.locks(ruleID: record.rule.id)
        // Released entries no longer carry GateFS's bit. Keeping them would make verify() report a
        // drift for a lock GateFS itself removed, and a second release() would count them again.
        let entries = records.compactMap { stored -> LockEntry? in
            guard stored.phase != "released", let identity = ObjectIdentity(string: stored.identity) else {
                return nil
            }
            let absolute = stored.path.isEmpty
                ? record.rule.path
                : record.rule.path + "/" + stored.path
            return LockEntry(
                path: absolute,
                relativePath: stored.path,
                identity: identity,
                originalFlags: stored.originalFlags,
                appliedMask: stored.appliedMask
            )
        }
        return LockPlan(ruleID: record.rule.id, entries: entries)
    }

    private func populateBlockMemory(
        rule: Rule,
        record: RuleRecord,
        unitPaths: [String],
        manifests: [String: Manifest]
    ) {
        var unitMap: [String: UnitRecord] = [:]
        var trackerMap: [String: UnitChangeTracker] = [:]
        for rel in unitPaths {
            guard let manifest = manifests[rel] else { continue }
            unitMap[rel] = UnitRecord(
                ruleID: rule.id,
                relativePath: rel,
                baselineDigest: manifest.digest,
                generation: 0
            )
            trackerMap[rel] = UnitChangeTracker(rule: rule, unit: rel, baseline: manifest)
        }
        ruleRecords[rule.id] = record
        unitRecords[rule.id] = unitMap
        trackers[rule.id] = trackerMap
    }

    private static let blockRolledBackReason = "lock was rolled back; remove and re-add the rule to retry"
    private static let lockLostPrefix = "lock lost at "

    private static func lockLostReason(_ drift: LockDrift) -> String {
        "\(lockLostPrefix)\(drift.entry.relativePath): \(drift.kind.rawValue)"
    }

    private static func lockFailureReason(_ outcome: LockApplyOutcome) -> String {
        guard let failure = outcome.failed else { return "" }
        let label = failure.entry.relativePath.isEmpty ? failure.entry.path : failure.entry.relativePath
        return "lock failed at \(label): \(message(of: failure.error)); rolled back"
    }

    /// Updates every lock record of the rule after a failed apply and records the rule-lock-failed event.
    private func markLockRecordsFailed(ruleID: UUID, outcome: LockApplyOutcome, now: Date) throws {
        guard let failure = outcome.failed else { return }
        let rolledBackPaths = Set(outcome.rolledBack.map(\.relativePath))
        let rollbackFailurePaths = Set(outcome.rollbackFailures.map(\.relativePath))
        let records = try store.locks(ruleID: ruleID)
        let reason = Self.lockFailureReason(outcome)
        try store.withTransaction {
            for var stored in records {
                if rolledBackPaths.contains(stored.path) {
                    stored.phase = "released"
                } else if rollbackFailurePaths.contains(stored.path)
                    || stored.path == failure.entry.relativePath
                    || stored.phase == "planned"
                {
                    stored.phase = "failed"
                }
                try store.saveLock(stored)
            }
            try store.appendEvent(
                EventRecord(
                    time: now,
                    ruleID: ruleID,
                    unit: nil,
                    kind: "rule-lock-failed",
                    result: failure.error.code,
                    detail: reason
                )
            )
        }
    }

    /// Degrades a rule whose lock apply failed during load; returns the reason text.
    private func degradeForLockFailure(
        ruleID: UUID,
        outcome: LockApplyOutcome,
        now: Date
    ) throws -> String {
        let reason = Self.lockFailureReason(outcome)
        try markLockRecordsFailed(ruleID: ruleID, outcome: outcome, now: now)
        if var record = ruleRecords[ruleID] {
            record.health = .degraded
            record.reasons = LockManager.knownLimitations + [reason]
            try store.saveRule(record)
            ruleRecords[ruleID] = record
        }
        return reason
    }

    /// Rescans every unit of one rule and updates change records.
    public func reconcile(_ id: UUID) async throws {
        try requireLoaded()
        guard var record = ruleRecords[id] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        let now = await clock.now()

        if record.rule.policy == .block {
            try reconcileBlock(ruleID: id, record: record, now: now)
            return
        }

        let previousHealth = record.health

        // Root identity drift means the rule no longer refers to the object it was created on.
        guard let rootAttributes = try? PathInspector.attributes(atPath: record.rule.path),
              rootAttributes.identity.description == record.rootIdentity
        else {
            record.health = .degraded
            record.reasons = ["root replaced or missing"]
            try store.saveRule(record)
            ruleRecords[id] = record
            if record.health != previousHealth {
                emit(.ruleHealthChanged(id, record.health))
            }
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
                if record.health != previousHealth {
                    emit(.ruleHealthChanged(id, record.health))
                }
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

        if record.rule.policy == .monitor {
            try await reconcileMonitor(ruleID: id, planned: planned.sorted(), now: now)
            return
        }

        var openedChanges: [OpenedChange] = []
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
            // Publish the tracker before scheduling so the deadline records the post-observe generation.
            trackers[id, default: [:]][rel] = tracker
            switch transition {
            case .opened(let changeID):
                let paused = pausedUnits[id]?.contains(rel) == true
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
                            state: paused ? .conflict : .pending,
                            reason: paused ? Self.pauseConflictReason : nil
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
                    if paused {
                        try store.appendEvent(
                            EventRecord(
                                time: now,
                                ruleID: id,
                                unit: rel,
                                kind: "conflict",
                                result: Self.pauseConflictReason
                            )
                        )
                    }
                }
                if let newUnitRecord {
                    unitRecords[id, default: [:]][rel] = newUnitRecord
                }
                if paused {
                    cancelDeadline(ruleID: id, unit: rel)
                } else {
                    let diff = ManifestDiff.compare(baseline: tracker.baseline, candidate: current)
                    openedChanges.append(
                        OpenedChange(
                            unit: rel,
                            changeID: changeID,
                            deadline: tracker.deadline,
                            baseline: tracker.baseline,
                            candidate: current,
                            diff: diff
                        )
                    )
                }
                emit(.changeOpened(changeID))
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
                // Track the candidate the armed deadline will revert; the timer itself is untouched. A change
                // first observed at or after the deadline is not covered by the armed window and must conflict.
                if tracker.deadline.map({ $0 > now }) ?? true {
                    deadlineGenerations[id, default: [:]][rel] = tracker.generation
                }
                emit(.changeMerged(changeID, generation: tracker.generation))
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
                emit(.changeClosed(changeID, state: .externallyReverted))
            case .clean, .accepted:
                break
            }
        }

        // PRD 2.1 / T09: a file removed from one unit and added to another with the same digest looks like a
        // move. Do not delete the only copy: park both changes as conflicts for the user to review.
        if openedChanges.count > 1 {
            var conflicted = Set<UUID>()
            for removedChange in openedChanges where removedChange.diff.removed > 0 {
                let removedDigests = Self.fileDigests(
                    in: removedChange.baseline,
                    diff: removedChange.diff,
                    kind: .removed
                )
                for addedChange in openedChanges
                where addedChange.unit != removedChange.unit && addedChange.diff.added > 0 {
                    let addedDigests = Self.fileDigests(
                        in: addedChange.candidate,
                        diff: addedChange.diff,
                        kind: .added
                    )
                    guard !removedDigests.isDisjoint(with: addedDigests) else { continue }
                    if !conflicted.contains(removedChange.changeID),
                       let stored = try store.change(id: removedChange.changeID) {
                        try await markConflict(
                            stored,
                            reason: "possible cross-unit move with \(addedChange.unit); re-check to decide"
                        )
                        conflicted.insert(removedChange.changeID)
                    }
                    if !conflicted.contains(addedChange.changeID),
                       let stored = try store.change(id: addedChange.changeID) {
                        try await markConflict(
                            stored,
                            reason: "possible cross-unit move with \(removedChange.unit); re-check to decide"
                        )
                        conflicted.insert(addedChange.changeID)
                    }
                }
            }
            for opened in openedChanges where conflicted.contains(opened.changeID) {
                cancelDeadline(ruleID: id, unit: opened.unit)
            }
        }
        for opened in openedChanges {
            if let stored = try? store.change(id: opened.changeID), stored.state == .conflict {
                continue
            }
            scheduleDeadline(ruleID: id, unit: opened.unit, changeID: opened.changeID, deadline: opened.deadline)
        }

        record.lastReconcileAt = now
        try store.saveRule(record)
        ruleRecords[id] = record
        if record.health != previousHealth {
            emit(.ruleHealthChanged(id, record.health))
        }
    }

    /// One unit change opened during a reconcile pass, used for cross-unit move detection.
    struct OpenedChange {
        let unit: String
        let changeID: UUID
        let deadline: Date?
        let baseline: Manifest
        let candidate: Manifest
        let diff: ManifestDiff
    }

    public func reconcileAll() async throws {
        try requireLoaded()
        let ids = Array(ruleRecords.keys)
        for id in ids {
            try await reconcile(id)
        }
    }

    /// PRD 5.4 state chart: Conflict -> Pending after the user looked at the tree again. Re-scans; if the tree already equals the baseline the change closes as externally reverted, otherwise it returns to pending and (auto-revert) gets a fresh window from now.
    public func recheck(_ changeID: UUID) async throws -> ChangeSummary {
        try requireLoaded()
        guard let record = try store.change(id: changeID) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        guard record.state == .conflict else {
            throw GateFSError.invalidArgument("change is not in conflict")
        }
        guard let rule = ruleRecords[record.ruleID]?.rule else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        try await reconcile(record.ruleID)

        guard let updated = try store.change(id: changeID) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        // The reconcile closed the change (externally reverted or otherwise resolved): report that outcome.
        guard trackers[record.ruleID]?[record.unit]?.changeID == changeID else {
            clearPausedUnit(ruleID: record.ruleID, unit: record.unit)
            clearRestoreFailureReasons(ruleID: record.ruleID)
            return try summary(for: updated, rule: rule).summary
        }

        let now = await clock.now()
        let newDeadline = rule.policy.revertDelay.map { now.addingTimeInterval(TimeInterval($0)) }
        var pendingRecord = updated
        pendingRecord.state = .pending
        pendingRecord.reason = nil
        pendingRecord.deadline = newDeadline

        if let tracker = trackers[record.ruleID]?[record.unit], let candidate = tracker.candidate {
            var refreshed = UnitChangeTracker(rule: rule, unit: record.unit, baseline: tracker.baseline)
            refreshed.restorePending(
                changeID: changeID,
                generation: tracker.generation,
                candidate: candidate,
                firstSeen: pendingRecord.firstSeen,
                deadline: newDeadline
            )
            trackers[record.ruleID, default: [:]][record.unit] = refreshed
        }
        try store.saveChange(pendingRecord)
        try store.appendEvent(
            EventRecord(
                time: now,
                ruleID: record.ruleID,
                unit: record.unit,
                kind: "rechecked",
                result: "ok"
            )
        )
        clearPausedUnit(ruleID: record.ruleID, unit: record.unit)
        scheduleDeadline(ruleID: record.ruleID, unit: record.unit, changeID: changeID, deadline: newDeadline)
        clearRestoreFailureReasons(ruleID: record.ruleID)
        return try summary(for: pendingRecord, rule: rule).summary
    }

    /// Re-scans a degraded rule and returns it to running when its root is back and readable.
    public func repair(ruleID: UUID) async throws -> RuleStatus {
        try requireLoaded()
        guard var record = ruleRecords[ruleID] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        guard record.health == .degraded else {
            throw GateFSError.invalidArgument("rule is not degraded")
        }
        guard let rootAttributes = try? PathInspector.attributes(atPath: record.rule.path),
              rootAttributes.identity.description == record.rootIdentity
        else {
            throw GateFSError.ioFailure("root still replaced: \(record.rule.path)")
        }
        if record.rule.policy == .block {
            // Locks GateFS released or failed to apply are not re-locked here (PRD 5.3: the user re-adds the
            // rule). Without this check an empty lock plan verifies clean and the rule would turn green while
            // nothing on disk is protected.
            let locks = try store.locks(ruleID: ruleID)
            if !locks.allSatisfy({ $0.phase == "applied" }) {
                throw GateFSError.ioFailure(Self.blockRolledBackReason)
            }
        }
        record.health = .running
        record.reasons = []
        try store.saveRule(record)
        ruleRecords[ruleID] = record
        try await reconcile(ruleID)
        if let updated = ruleRecords[ruleID] {
            emit(.ruleHealthChanged(ruleID, updated.health))
        }
        return status(for: ruleID)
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
                    reasons: record.reasons,
                    revertDelay: record.rule.policy.revertDelay
                )
            }
        let pendingCount = try await pending().count
        return ServiceStatus(state: "running", rules: rules, pendingCount: pendingCount)
    }

    /// Refuses with GateFSError.invalidArgument while the rule has any active change.
    /// For block rules, releases only the flags GateFS set before deleting the rule and returns the outcome;
    /// non-block rules return nil.
    @discardableResult
    public func remove(ruleID: UUID) async throws -> LockReleaseOutcome? {
        try requireLoaded()
        guard let record = ruleRecords[ruleID] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        if trackers[ruleID]?.values.contains(where: { !$0.isClean }) == true {
            throw GateFSError.invalidArgument("rule has pending changes; accept or revert them first")
        }
        var releaseOutcome: LockReleaseOutcome?
        if record.rule.policy == .block {
            releaseOutcome = try releaseLocks(for: record)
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
        deadlineGenerations.removeValue(forKey: ruleID)
        if ruleRecords.isEmpty {
            // Nothing left to watch; `watchingRequested` stays true so the next register re-arms the watcher.
            watcher?.cancel()
            watcher = nil
            eventTask?.cancel()
            eventTask = nil
            patrolTask?.cancel()
            patrolTask = nil
        }
        emit(.ruleRemoved(ruleID))
        return releaseOutcome
    }

    /// Persisted lock records for one rule.
    public func locks(ruleID: UUID) async throws -> [LockRecord] {
        try requireLoaded()
        return try store.locks(ruleID: ruleID)
    }

    /// Removes only the bits GateFS added on this rule's objects. Called by remove() and on quit/uninstall.
    public func releaseLocks(ruleID: UUID) async throws -> LockReleaseOutcome {
        try requireLoaded()
        guard let record = ruleRecords[ruleID] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        return try releaseLocks(for: record)
    }

    private func releaseLocks(for record: RuleRecord) throws -> LockReleaseOutcome {
        let plan = try lockPlan(for: record)
        let outcome = try lockManager.release(plan) { entry, released in
            guard released else { return }
            try? self.store.saveLock(
                LockRecord(
                    ruleID: record.rule.id,
                    path: entry.relativePath,
                    identity: entry.identity.description,
                    originalFlags: entry.originalFlags,
                    appliedMask: entry.appliedMask,
                    phase: "released"
                )
            )
        }
        try markRolledBack(record.rule.id)
        return outcome
    }

    /// A block rule whose bits GateFS released protects nothing any more. It stays registered but is
    /// reported degraded, so a later reconcile cannot present it as running again.
    private func markRolledBack(_ ruleID: UUID) throws {
        guard var stored = ruleRecords[ruleID] else { return }
        stored.health = .degraded
        var reasons = LockManager.knownLimitations
        for reason in stored.reasons
        where !LockManager.knownLimitations.contains(reason) && !reason.hasPrefix(Self.lockLostPrefix) {
            Self.appendReason(reason, to: &reasons)
        }
        Self.appendReason(Self.blockRolledBackReason, to: &reasons)
        stored.reasons = reasons
        try store.saveRule(stored)
        ruleRecords[ruleID] = stored
    }

    /// Release for every block rule (quit / uninstall path). Rules stay registered.
    public func releaseAllLocks() async throws -> [UUID: LockReleaseOutcome] {
        try requireLoaded()
        var outcomes: [UUID: LockReleaseOutcome] = [:]
        let blockRecords = ruleRecords.values
            .filter { $0.rule.policy == .block }
            .sorted { $0.rule.createdAt < $1.rule.createdAt }
        for record in blockRecords {
            outcomes[record.rule.id] = try releaseLocks(for: record)
        }
        return outcomes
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

    // Internal rather than private: the UI extension in ProtectionActor+UI.swift returns it from setPolicy.
    func status(for id: UUID) -> RuleStatus {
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
            reasons: record.reasons,
            revertDelay: record.rule.policy.revertDelay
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

    static func appendReason(_ reason: String, to reasons: inout [String]) {
        if !reasons.contains(reason) {
            reasons.append(reason)
        }
    }

    // MARK: - Monitor reconcile

    /// Monitor mode only records metadata: no change records, no deadlines, no content objects (PRD 5.1).
    private func reconcileMonitor(ruleID: UUID, planned: [String], now: Date) async throws {
        guard var record = ruleRecords[ruleID] else {
            throw GateFSError.invalidArgument("unknown rule")
        }
        let rule = record.rule
        for rel in planned {
            let current: Manifest
            if unitExists(rule: rule, unit: rel) {
                do {
                    current = try scanOnly(rule: rule, unit: rel)
                } catch let error as GateFSError {
                    try store.appendEvent(
                        EventRecord(
                            time: now,
                            ruleID: ruleID,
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

            let last: Manifest
            if let baselineDigest = unitRecords[ruleID]?[rel]?.baselineDigest {
                last = try storedManifest(baselineDigest)
            } else {
                last = .empty
            }

            if current.digest != last.digest {
                let diff = ManifestDiff.compare(baseline: last, candidate: current)
                try store.appendEvent(
                    EventRecord(
                        time: now,
                        ruleID: ruleID,
                        unit: rel,
                        kind: "monitor-change",
                        result: "ok",
                        detail: "+\(diff.added) ~\(diff.modified) -\(diff.removed)"
                    )
                )
            }

            let generation = unitRecords[ruleID]?[rel]?.generation ?? 0
            let updatedUnit = UnitRecord(
                ruleID: ruleID,
                relativePath: rel,
                baselineDigest: current.digest,
                generation: generation
            )
            try store.saveUnit(updatedUnit)
            unitRecords[ruleID, default: [:]][rel] = updatedUnit
            try store.saveManifest(current)
            trackers[ruleID, default: [:]][rel] = UnitChangeTracker(rule: rule, unit: rel, baseline: current)
        }
        record.lastReconcileAt = now
        try store.saveRule(record)
        ruleRecords[ruleID] = record
    }

    // MARK: - Recovery helpers

    /// True when the steps before `stepCount` are already in their completed state on disk (PRD 6.1 step 2).
    func completedPrefix(
        plan: RestorePlan,
        rule: Rule,
        unit: String,
        baseline: Manifest,
        stepCount: Int
    ) -> Bool {
        let unitRoot = revertUnitRoot(rule: rule, unit: unit, baseline: baseline)
        do {
            try executor.verifyCompletedSteps(plan, unitRoot: unitRoot, stepCount: stepCount)
            return true
        } catch {
            return false
        }
    }

    /// Digests of the file entries of `diff` with `kind`, taken from the corresponding manifest.
    static func fileDigests(in manifest: Manifest, diff: ManifestDiff, kind: ChangeKind) -> Set<String> {
        var digests = Set<String>()
        for change in diff.changes where change.kind == kind && !change.isDirectory {
            if let entry = manifest.entry(at: change.relativePath), entry.kind == .file {
                digests.insert(entry.digest)
            }
        }
        return digests
    }

    static let pauseConflictReason = "paused after repeated automatic reverts; re-check to resume"

    static func pausedReason(_ unit: String) -> String {
        "unit \(unit) paused after repeated automatic reverts"
    }

    /// Extracts the unit from a persisted pause reason, or nil for any other reason text.
    static func pausedUnit(fromReason reason: String) -> String? {
        let prefix = "unit "
        let suffix = " paused after repeated automatic reverts"
        guard reason.hasPrefix(prefix), reason.hasSuffix(suffix) else { return nil }
        let inner = reason.dropFirst(prefix.count).dropLast(suffix.count)
        // Guard against a string that is only the overlapping prefix/suffix.
        guard reason.count >= prefix.count + suffix.count else { return nil }
        return String(inner)
    }

    /// Removes a paused unit and its rule reason after the user re-checks it (PRD 5.4).
    func clearPausedUnit(ruleID: UUID, unit: String) {
        if var paused = pausedUnits[ruleID] {
            paused.remove(unit)
            pausedUnits[ruleID] = paused.isEmpty ? nil : paused
        }
        guard var record = ruleRecords[ruleID] else { return }
        let reason = Self.pausedReason(unit)
        guard let index = record.reasons.firstIndex(of: reason) else { return }
        record.reasons.remove(at: index)
        try? store.saveRule(record)
        ruleRecords[ruleID] = record
    }

    /// Generation of every non-clean tracker before a reconcile, used to detect candidates that changed
    /// while events were missed (offline or asleep).
    func pendingGenerations() -> [UUID: [String: UInt64]] {
        var snapshot: [UUID: [String: UInt64]] = [:]
        for (ruleID, trackerMap) in trackers {
            var generations: [String: UInt64] = [:]
            for (unit, tracker) in trackerMap where !tracker.isClean {
                generations[unit] = tracker.generation
            }
            if !generations.isEmpty {
                snapshot[ruleID] = generations
            }
        }
        return snapshot
    }

    /// Turns pending changes whose deadline has passed while their candidate changed since `generationsBefore`
    /// into conflicts; the new candidate was never shown to the user and must not be reverted blindly.
    func conflictExpiredChanges(
        generationsBefore: [UUID: [String: UInt64]],
        now: Date,
        reason: String
    ) async throws {
        for (ruleID, trackerMap) in trackers {
            for (unit, tracker) in trackerMap {
                guard !tracker.isClean,
                      let changeID = tracker.changeID,
                      let deadline = tracker.deadline,
                      deadline <= now
                else { continue }
                guard let stored = try store.change(id: changeID), stored.state != .conflict else { continue }
                if tracker.generation != generationsBefore[ruleID]?[unit] {
                    try await markConflict(stored, reason: reason)
                }
            }
        }
    }

    /// Marks an interrupted operation and its change as an explicit conflict (PRD 6.1 step 2).
    func markInterrupted(_ change: ChangeRecord, operation: OperationRecord) async throws -> OperationRecord {
        var op = operation
        let now = await clock.now()
        op.result = "interrupted"
        op.updatedAt = now
        var conflicted = change
        conflicted.state = .conflict
        conflicted.reason = "interrupted restore left the tree in an unexpected state"
        try store.withTransaction {
            try store.saveOperation(op)
            try store.saveChange(conflicted)
            try store.appendEvent(
                EventRecord(
                    time: now,
                    ruleID: change.ruleID,
                    unit: change.unit,
                    kind: "conflict",
                    result: conflicted.reason ?? "interrupted"
                )
            )
        }
        cancelDeadline(ruleID: change.ruleID, unit: change.unit)
        return op
    }

    /// PRD 6.1 step 5: a storage or IO failure during restore stops automatic overwrites by degrading the rule.
    func degradeRuleIfNeeded(ruleID: UUID, error: Error) throws {
        guard let gatefsError = error as? GateFSError else { return }
        let message: String
        switch gatefsError {
        case .storageFailure(let text), .ioFailure(let text):
            message = text
        default:
            return
        }
        try degradeRule(ruleID: ruleID, reason: "restore failed: \(message)")
    }

    func degradeRule(ruleID: UUID, reason: String) throws {
        guard var record = ruleRecords[ruleID] else { return }
        record.health = .degraded
        Self.appendReason(reason, to: &record.reasons)
        try store.saveRule(record)
        ruleRecords[ruleID] = record
    }

    /// Removes the degradation reason a failed restore added once the rule is checked again.
    func clearRestoreFailureReasons(ruleID: UUID) {
        guard var record = ruleRecords[ruleID] else { return }
        let remaining = record.reasons.filter { !$0.hasPrefix("restore failed") }
        guard remaining.count != record.reasons.count else { return }
        record.reasons = remaining
        try? store.saveRule(record)
        ruleRecords[ruleID] = record
    }
}
