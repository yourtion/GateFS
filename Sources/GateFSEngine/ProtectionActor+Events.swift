import Darwin
import Foundation
import GateFSContracts
import GateFSCore
import GateFSStore
import GateFSLocal

extension ProtectionActor {
    // MARK: - Watch lifecycle

    /// Watches every rule root (and the parent directory of a file rule, filtered by name). Idempotent.
    public func startWatching() async throws {
        try requireLoaded()
        watchingRequested = true
        guard watcher == nil else { return }
        // With no rules there is nothing to watch; the next register re-arms it (PRD 4.1 single writer).
        guard !ruleRecords.isEmpty else { return }

        var pathSet = Set<String>()
        for record in ruleRecords.values {
            let rule = record.rule
            pathSet.insert(rule.kind == .file ? parentDirectory(of: rule.path) : rule.path)
        }
        let paths = pathSet.sorted()
        let (signals, newWatcher) = try FSEventWatcher.watch(paths: paths)
        watcher = newWatcher

        eventTask = Task { [weak self] in
            for await signal in signals {
                guard let self else { return }
                await self.handleSignal(signal)
            }
        }

        // Patrol is a real-clock safety net; the fake clock only controls deadlines.
        let interval = patrolInterval
        patrolTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                await self.reconcileAllQuietly()
            }
        }

        // The root may have been replaced while watching was stopped, and FSEvents only reports changes under
        // the old path (PRD 3.2 / T09). Degrade such rules as soon as the watcher is armed; leave healthy
        // rules to the normal event / wake reconcile so pending conflict detection sees the full generation jump.
        for ruleID in Array(ruleRecords.keys) {
            guard let record = ruleRecords[ruleID] else { continue }
            let matches = (try? PathInspector.attributes(atPath: record.rule.path))?
                .identity.description == record.rootIdentity
            if !matches {
                _ = try? await reconcile(ruleID)
            }
        }
    }

    /// Stops FSEvents, the debounce / deadline / patrol tasks. In-flight changes stay recorded.
    public func stopWatching() async {
        watchingRequested = false
        watcher?.cancel()
        watcher = nil
        eventTask?.cancel()
        eventTask = nil
        patrolTask?.cancel()
        patrolTask = nil
        for task in debounceTasks.values {
            task.cancel()
        }
        debounceTasks.removeAll()
        debounceDirtySince.removeAll()
        for tasks in deadlineTasks.values {
            for task in tasks.values {
                task.cancel()
            }
        }
        deadlineTasks.removeAll()
        for continuation in eventContinuations.values {
            continuation.finish()
        }
        eventContinuations.removeAll()
    }

    /// Call after wake or a large wall-clock jump: full reconcile and fresh timers.
    public func handleWake() async {
        guard loaded else { return }
        let now = await clock.now()
        let generationsBefore = pendingGenerations()
        _ = try? await reconcileAll()
        _ = try? await conflictExpiredChanges(
            generationsBefore: generationsBefore,
            now: now,
            reason: "deadline passed while offline and the candidate changed; re-check to decide"
        )
        for (ruleID, trackerMap) in trackers {
            for (unit, tracker) in trackerMap {
                guard !tracker.isClean,
                      let changeID = tracker.changeID,
                      let deadline = tracker.deadline,
                      let stored = try? store.change(id: changeID),
                      stored.state == .pending
                else { continue }
                // Re-arm with the same deadline so a sleeping task recomputes the remaining time.
                cancelDeadline(ruleID: ruleID, unit: unit)
                scheduleDeadline(ruleID: ruleID, unit: unit, changeID: changeID, deadline: deadline)
            }
        }
    }

    /// Recorded events, newest first.
    public func events(ruleID: UUID?, limit: Int = 100) async throws -> [EventRecord] {
        try requireLoaded()
        return try store.events(ruleID: ruleID, limit: limit)
    }

    // MARK: - Decision and history

    /// PRD 4.2 decision entry. `.accept` keeps the candidate the user saw; `.revert` restores the baseline now.
    public func decide(_ action: Decision, expected: Revision) async throws {
        try requireLoaded()
        guard var record = try store.change(id: expected.changeID) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        guard let rule = ruleRecords[record.ruleID]?.rule,
              var tracker = trackers[record.ruleID]?[record.unit],
              tracker.changeID == expected.changeID
        else {
            throw GateFSError.revisionConflict(expected)
        }

        switch action {
        case .accept:
            guard record.state == .pending else {
                throw GateFSError.invalidArgument("change is \(record.state.rawValue); re-check it first")
            }
            // Capture the reviewed candidate (bytes included): it becomes the baseline that a later revert restores.
            let captured = try capture(rule: rule, unit: record.unit)
            let current = captured.manifest
            _ = try tracker.accept(expected: expected, currentDigest: current.digest)

            let previousGeneration = unitRecords[record.ruleID]?[record.unit]?.generation ?? 0
            let updatedUnit = UnitRecord(
                ruleID: record.ruleID,
                relativePath: record.unit,
                baselineDigest: current.digest,
                generation: previousGeneration
            )
            // Baseline bytes, unit row and change state move together; the in-memory tables follow only on success.
            record.state = .accepted
            let decidedAt = await clock.now()
            try store.withTransaction {
                try store.saveManifest(current, contents: captured.contents)
                try store.saveUnit(updatedUnit)
                try store.saveChange(record)
                try store.appendEvent(
                    EventRecord(
                        time: decidedAt,
                        ruleID: record.ruleID,
                        unit: record.unit,
                        kind: "accepted",
                        result: "ok"
                    )
                )
            }
            unitRecords[record.ruleID, default: [:]][record.unit] = updatedUnit
            trackers[record.ruleID, default: [:]][record.unit] = tracker
            cancelDeadline(ruleID: record.ruleID, unit: record.unit)
            emit(.changeClosed(record.id, state: .accepted))

        case .revert:
            guard tracker.generation == expected.generation,
                  tracker.candidate?.digest == expected.manifestDigest
            else {
                throw GateFSError.revisionConflict(expected)
            }
            // Both pending and conflict may be reverted after the user re-reviewed the change.
            try await performRevert(
                ruleID: record.ruleID,
                unit: record.unit,
                changeID: record.id,
                trigger: "user"
            )
        }
    }

    /// Newest first, every state. Used by the UI history and the lab's `wait` for terminal states.
    public func history(limit: Int = 50) async throws -> [ChangeSummary] {
        try requireLoaded()
        let records = try store.changes(ruleID: nil, states: nil)
        var summaries: [ChangeSummary] = []
        for changeRecord in records {
            guard let rule = ruleRecords[changeRecord.ruleID]?.rule else { continue }
            summaries.append(try summary(for: changeRecord, rule: rule).summary)
        }
        summaries.sort { $0.firstSeen > $1.firstSeen }
        return Array(summaries.prefix(max(limit, 0)))
    }

    // MARK: - Event handling

    func handleSignal(_ signal: FSEventSignal) async {
        guard loaded else { return }
        if signal.requiresFullRescan || signal.rootChanged {
            for ruleID in ruleRecords.keys {
                scheduleReconcile(ruleID: ruleID)
            }
            return
        }
        for record in ruleRecords.values {
            let rule = record.rule
            let matched: Bool
            if rule.kind == .file {
                // The watcher follows the parent directory; only the file itself or its temp-file siblings matter.
                matched = signal.paths.contains { path in
                    path == rule.path || path.hasPrefix(rule.path + ".")
                }
            } else {
                matched = signal.paths.contains { path in
                    path == rule.path
                        || path.hasPrefix(rule.path + "/")
                        || rule.path.hasPrefix(path + "/")
                }
            }
            if matched {
                scheduleReconcile(ruleID: rule.id)
            }
        }
    }

    func scheduleReconcile(ruleID: UUID) {
        let now = ContinuousClock.now
        if let since = debounceDirtySince[ruleID], now - since >= maxDebounceWait {
            // Dirty for the maximum wait: reconcile now instead of pushing the quiet period out again.
            debounceTasks[ruleID]?.cancel()
            debounceTasks[ruleID] = Task { [weak self] in
                guard let self else { return }
                await self.runDebouncedReconcile(ruleID: ruleID)
            }
            return
        }
        if debounceDirtySince[ruleID] == nil {
            debounceDirtySince[ruleID] = now
        }
        debounceTasks[ruleID]?.cancel()
        let quiet = quietPeriod
        debounceTasks[ruleID] = Task { [weak self] in
            do {
                try await Task.sleep(for: quiet)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            await self.runDebouncedReconcile(ruleID: ruleID)
        }
    }

    /// Ends the current dirty window and reconciles; runs on the actor from the debounce task.
    func runDebouncedReconcile(ruleID: UUID) async {
        debounceDirtySince[ruleID] = nil
        _ = try? await reconcile(ruleID)
    }

    func cancelDebounce(ruleID: UUID) {
        debounceTasks[ruleID]?.cancel()
        debounceTasks.removeValue(forKey: ruleID)
        debounceDirtySince.removeValue(forKey: ruleID)
    }

    func reconcileAllQuietly() async {
        _ = try? await reconcileAll()
    }

    // MARK: - Deadlines

    func scheduleDeadline(ruleID: UUID, unit: String, changeID: UUID, deadline: Date?) {
        cancelDeadline(ruleID: ruleID, unit: unit)
        guard let deadline else { return }
        deadlineGenerations[ruleID, default: [:]][unit] = trackers[ruleID]?[unit]?.generation ?? 0
        let clock = self.clock
        deadlineTasks[ruleID, default: [:]][unit] = Task { [weak self] in
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleDeadline(ruleID: ruleID, unit: unit, changeID: changeID)
        }
    }

    func cancelDeadline(ruleID: UUID, unit: String) {
        if var tasks = deadlineTasks[ruleID] {
            tasks[unit]?.cancel()
            tasks.removeValue(forKey: unit)
            deadlineTasks[ruleID] = tasks.isEmpty ? nil : tasks
        }
        if var generations = deadlineGenerations[ruleID] {
            generations.removeValue(forKey: unit)
            deadlineGenerations[ruleID] = generations.isEmpty ? nil : generations
        }
    }

    func handleDeadline(ruleID: UUID, unit: String, changeID: UUID) async {
        // The change may have been closed, accepted or replaced since the timer was scheduled.
        guard let tracker = trackers[ruleID]?[unit], tracker.changeID == changeID else { return }
        guard var record = try? store.change(id: changeID) else { return }
        record.state = .checking
        do {
            try store.saveChange(record)
            try await reconcile(ruleID)
        } catch {
            return
        }
        guard let current = trackers[ruleID]?[unit], current.changeID == changeID else {
            cancelDeadline(ruleID: ruleID, unit: unit)
            return
        }
        // PRD 3.1: at the deadline the candidate must still be the version the deadline was armed for.
        guard current.generation == deadlineGenerations[ruleID]?[unit] else {
            if let stored = try? store.change(id: changeID) {
                try? await markConflict(stored, reason: "candidate changed at the deadline; re-check to decide")
            }
            return
        }
        guard let stored = try? store.change(id: changeID) else { return }
        do {
            try await performRevert(
                ruleID: ruleID,
                unit: unit,
                changeID: changeID,
                trigger: "deadline"
            )
            if let reverted = try? store.change(id: changeID), reverted.state == .reverted {
                await pauseUnitAfterRepeatedReverts(ruleID: ruleID, unit: unit)
            }
        } catch {
            let reason = (error as? GateFSError).map(Self.message(of:)) ?? "\(error)"
            try? await markConflict(stored, reason: reason)
        }
    }

    /// PRD 5.4: repeated automatic re-installs that keep getting reverted pause the unit until the user re-checks it.
    func pauseUnitAfterRepeatedReverts(ruleID: UUID, unit: String) async {
        let now = await clock.now()
        guard let events = try? store.events(ruleID: ruleID, limit: 100) else { return }
        let cutoff = now.addingTimeInterval(-600)
        // Events are newest first. Count only since the user's last decision on this unit: a re-check or
        // accept starts a fresh window, so one more timeout revert right after a re-check does not trip the
        // window the user just reviewed.
        var reverts = 0
        for event in events {
            guard event.unit == unit else { continue }
            if event.kind == "rechecked" || event.kind == "accepted" { break }
            if event.kind == "reverted" && event.detail == "deadline" && event.time >= cutoff {
                reverts += 1
            }
        }
        guard reverts >= 3 else { return }
        pausedUnits[ruleID, default: []].insert(unit)
        if var record = ruleRecords[ruleID] {
            Self.appendReason(Self.pausedReason(unit), to: &record.reasons)
            try? store.saveRule(record)
            ruleRecords[ruleID] = record
        }
        _ = try? store.appendEvent(
            EventRecord(
                time: now,
                ruleID: ruleID,
                unit: unit,
                kind: "unit-paused",
                result: "ok"
            )
        )
    }

    // MARK: - Restore

    func performRevert(
        ruleID: UUID,
        unit: String,
        changeID: UUID,
        trigger: String,
        resumeFrom: Int = 0
    ) async throws {
        guard let tracker = trackers[ruleID]?[unit],
              tracker.changeID == changeID,
              tracker.candidate != nil
        else {
            throw GateFSError.invalidArgument("unknown change")
        }
        guard var record = try store.change(id: changeID) else {
            throw GateFSError.storageFailure("change record missing: \(changeID)")
        }
        guard let rule = ruleRecords[ruleID]?.rule else {
            throw GateFSError.invalidArgument("unknown rule")
        }

        // Test/lab fault hook: one-shot storage failure before anything is written (PRD 8.1 T11).
        let activeFaults = faults.take()
        if let message = activeFaults.failNextRevert {
            let error = GateFSError.storageFailure(message)
            // PRD 6.1 step 5: stop automatic overwrites until the user repairs the rule.
            try degradeRuleIfNeeded(ruleID: ruleID, error: error)
            throw error
        }

        record.state = .checking
        record.reason = nil
        try store.saveChange(record)

        // 1. Rescan: the disk must still match the candidate the plan is built from. A resumed restore starts from its verified prefix instead (step 2), so the half-restored tree is not mistaken for a new candidate.
        let current: Manifest
        do {
            current = try rescanUnit(rule: rule, unit: unit)
        } catch {
            try degradeRuleIfNeeded(ruleID: ruleID, error: error)
            let reason = (error as? GateFSError).map(Self.message(of:)) ?? "\(error)"
            try await markConflict(record, reason: reason)
            return
        }
        if resumeFrom == 0 {
            guard current.digest == record.afterDigest else {
                try await markConflict(record, reason: "content differs from the reviewed candidate")
                return
            }
        }

        // 2. Plan. A resumed restore replays the original plan from the persisted unfinished operation so
        //    the step indices line up with the prefix already verified on disk.
        let baseline = try storedManifest(record.beforeDigest)
        var resumeOperation: OperationRecord?
        let plan: RestorePlan
        if resumeFrom > 0 {
            let unfinished = (try store.operations(changeID: changeID)).filter { $0.result == nil }
            resumeOperation = unfinished.last(where: { $0.progress == resumeFrom }) ?? unfinished.last
            guard let resumeOperation,
                  let original = try? JSONCodec.decoder.decode(RestorePlan.self, from: resumeOperation.plan)
            else {
                throw GateFSError.storageFailure("unfinished restore operation missing for resume")
            }
            plan = original
            // The prefix was verified in load(); verify it again right before writing.
            guard completedPrefix(plan: plan, rule: rule, unit: unit, baseline: baseline, stepCount: resumeFrom) else {
                try await markConflict(record, reason: "interrupted restore left the tree in an unexpected state")
                return
            }
        } else {
            plan = RestorePlanner.makePlan(changeID: changeID, baseline: baseline, candidate: current)
        }

        // 3. Persist the operation before any disk write so a crash can be replayed.
        let operationID: UUID
        let operation: OperationRecord
        let startedAt = await clock.now()
        if resumeOperation != nil, let reused = resumeOperation {
            operationID = reused.id
            operation = reused
        } else {
            operationID = UUID()
            operation = OperationRecord(
                id: operationID,
                changeID: changeID,
                action: "revert",
                plan: try JSONCodec.encoder.encode(plan),
                progress: 0,
                result: nil,
                startedAt: startedAt,
                updatedAt: startedAt
            )
        }
        try store.withTransaction {
            try store.saveOperation(operation)
            record.state = .applying
            try store.saveChange(record)
        }

        // 4. Apply. Synchronous, so the actor does not re-enter until it finishes. Archived bytes go straight to
        //    the content store and progress is persisted on every completed step (PRD 5.4).
        let unitRoot = revertUnitRoot(rule: rule, unit: unit, baseline: baseline)
        let progressNow = await clock.now()
        let crashAfterStep = activeFaults.crashAfterStep
        var configuredExecutor = executor
        configuredExecutor.onProgress = { [self] progress in
            recordProgress(operationID, progress, now: progressNow)
            if let crashAfterStep, progress.completed, progress.stepIndex + 1 == crashAfterStep {
                // Simulated mid-restore crash for recovery tests (PRD 8.1 T11).
                exit(97)
            }
        }
        do {
            try ensureUnitRootDirectory(rule: rule, unit: unit, path: unitRoot)
            try configuredExecutor.apply(
                plan,
                unitRoot: unitRoot,
                currentDigest: resumeFrom > 0 ? plan.candidateDigest : current.digest,
                resumeFrom: resumeFrom,
                content: { try store.content.get($0) },
                archive: { _, data in _ = try store.content.put(data) }
            )
            try removeRevertedUnitRootIfEmpty(rule: rule, unit: unit, baseline: baseline, path: unitRoot)
        } catch {
            var failed = (try? store.operation(id: operationID)) ?? operation
            failed.result = "failed"
            failed.updatedAt = await clock.now()
            try store.saveOperation(failed)
            try degradeRuleIfNeeded(ruleID: ruleID, error: error)
            let reason = (error as? GateFSError).map(Self.message(of:)) ?? "\(error)"
            try await markConflict(record, reason: reason)
            return
        }

        // 5. Post-restore rescan must match the baseline.
        let after: Manifest
        do {
            after = try rescanUnit(rule: rule, unit: unit)
        } catch {
            try degradeRuleIfNeeded(ruleID: ruleID, error: error)
            let reason = (error as? GateFSError).map(Self.message(of:)) ?? "\(error)"
            try await markConflict(record, reason: "post-restore rescan failed: \(reason)")
            return
        }
        guard after.digest == baseline.digest else {
            try await markConflict(record, reason: "post-restore tree differs from the baseline")
            return
        }

        // 6. Close the change.
        var closedTracker = tracker
        closedTracker.markReverted()
        trackers[ruleID, default: [:]][unit] = closedTracker

        var done = operation
        done.progress = plan.steps.count
        done.result = "applied"
        done.updatedAt = await clock.now()
        try store.saveOperation(done)
        record.state = .reverted
        record.reason = trigger
        try store.saveChange(record)
        cancelDeadline(ruleID: ruleID, unit: unit)
        try store.appendEvent(
            EventRecord(
                time: done.updatedAt,
                ruleID: ruleID,
                unit: unit,
                kind: "reverted",
                result: "ok",
                detail: trigger
            )
        )
        emit(.changeClosed(changeID, state: .reverted))
    }

    func recordProgress(_ operationID: UUID, _ progress: RestoreProgress, now: Date) {
        guard progress.completed else { return }
        guard var operation = try? store.operation(id: operationID) else { return }
        operation.progress = progress.stepIndex + 1
        operation.updatedAt = now
        try? store.saveOperation(operation)
    }

    func markConflict(_ record: ChangeRecord, reason: String) async throws {
        var conflicted = record
        conflicted.state = .conflict
        conflicted.reason = reason
        let now = await clock.now()
        try store.saveChange(conflicted)
        try store.appendEvent(
            EventRecord(
                time: now,
                ruleID: record.ruleID,
                unit: record.unit,
                kind: "conflict",
                result: reason
            )
        )
        cancelDeadline(ruleID: record.ruleID, unit: record.unit)
        emit(.conflict(conflicted.id, reason: reason))
    }

    // MARK: - Helpers

    /// Re-watches after a new rule is registered while watching is active. Keeps existing deadline timers.
    func refreshWatcherIfNeeded() async {
        guard watcher != nil else { return }
        watcher?.cancel()
        watcher = nil
        eventTask?.cancel()
        eventTask = nil
        patrolTask?.cancel()
        patrolTask = nil
        do {
            try await startWatching()
        } catch {
            // The rule is already registered; a failed re-subscribe simply leaves watching stopped.
        }
    }

    func rescanUnit(rule: Rule, unit: String) throws -> Manifest {
        unitExists(rule: rule, unit: unit) ? try scanOnly(rule: rule, unit: unit) : .empty
    }

    func revertUnitRoot(rule: Rule, unit: String, baseline: Manifest) -> String {
        if rule.kind == .file {
            return parentDirectory(of: rule.path)
        }
        if unit.isEmpty {
            return rule.path
        }
        if isFileUnit(rule: rule, rel: unit) {
            return rule.path
        }
        // A deleted loose child file has no on-disk entry; its baseline manifest still reveals the file shape.
        if baseline.entries.count == 1,
           let entry = baseline.entries.first,
           entry.kind == .file,
           entry.relativePath == unit {
            return rule.path
        }
        return rule.path + "/" + unit
    }

    /// Deleting a whole skill removes the unit root directory as well; the plan's paths are relative to it.
    private func ensureUnitRootDirectory(rule: Rule, unit: String, path: String) throws {
        guard rule.kind == .skillsRoot, !unit.isEmpty, path != rule.path else { return }
        if let attributes = try? PathInspector.attributes(atPath: path) {
            guard attributes.type == .directory else {
                throw GateFSError.ioFailure("unit root is not a directory: \(path)")
            }
            return
        }
        if mkdir(path, 0o755) != 0, errno != EEXIST {
            let code = errno
            throw GateFSError.ioFailure("mkdir failed for \(path): \(String(cString: strerror(code)))")
        }
    }

    /// When a skill was added after registration its baseline is empty and the plan only removes entries inside the
    /// unit root; remove the now-empty unit root directory itself so the skill disappears as a whole.
    private func removeRevertedUnitRootIfEmpty(rule: Rule, unit: String, baseline: Manifest, path: String) throws {
        guard rule.kind == .skillsRoot, !unit.isEmpty, path != rule.path else { return }
        guard baseline.digest == Manifest.empty.digest else { return }
        guard let attributes = try? PathInspector.attributes(atPath: path), attributes.type == .directory else {
            return
        }
        if rmdir(path) != 0 {
            let code = errno
            // Content added concurrently stays in place and surfaces in the post-restore rescan.
            if code != ENOENT && code != ENOTEMPTY {
                throw GateFSError.ioFailure("rmdir failed for \(path): \(String(cString: strerror(code)))")
            }
        }
    }

    private func parentDirectory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "." }
        let prefix = path[..<slash]
        return prefix.isEmpty ? "/" : String(prefix)
    }
}
