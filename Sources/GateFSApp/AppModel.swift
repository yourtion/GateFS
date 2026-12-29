import Foundation
import Observation
import GateFSContracts
import GateFSEngine

/// Shared UI state for the menu bar app: owns the running `AppService`, mirrors the latest engine snapshot
/// and turns user actions into engine calls.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var service: AppService?
    private(set) var snapshot: EngineSnapshot?
    private(set) var selectedChangeID: UUID?
    /// textDiff of selectedChangeID.
    private(set) var detail: ChangeTextDiff?
    var errorMessage: String?
    /// Non-error notices such as "Protected".
    var notice: String?
    /// Refreshed every second for countdowns.
    private(set) var now: Date = Date()

    private var eventTask: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    var isRunning: Bool { service != nil }
    var hasBlockingRules: Bool { snapshot?.status.rules.contains { $0.mode == "block" } ?? false }

    private init() {}

    /// Starts the service on the default state directory, subscribes to engine events and begins the one-second ticker.
    /// A lock conflict (another instance) is reported through errorMessage and leaves isRunning false.
    func start() async {
        guard service == nil else { return }
        do {
            let started = try await AppService.start(
                stateDirectory: AppService.defaultStateDirectory(),
                rules: []
            )
            service = started
            let stream = await started.engine.events()
            eventTask = Task { [weak self] in
                for await _ in stream {
                    guard let self else { return }
                    await self.refresh()
                }
            }
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    self.now = Date()
                }
            }
            await refresh()
        } catch {
            if let gateError = error as? GateFSError,
               gateError.code == "service-unavailable",
               gateError.message.contains("another GateFS instance")
            {
                errorMessage = "Another GateFS instance is already running."
            } else {
                errorMessage = Self.describe(error)
            }
        }
    }

    /// Fetches a fresh snapshot and keeps the selection valid; notifies for newly opened pending changes.
    func refresh() async {
        guard let service else { return }
        do {
            let previousPendingIDs = Set(snapshot?.pending.map(\.id) ?? [])
            let fresh = try await service.engine.snapshot()
            snapshot = fresh
            if let selected = selectedChangeID {
                if fresh.pending.contains(where: { $0.id == selected })
                    || fresh.recent.contains(where: { $0.id == selected })
                {
                    detail = try? await service.engine.textDiff(changeID: selected)
                } else {
                    selectedChangeID = nil
                    detail = nil
                }
            }
            for change in fresh.pending where !previousPendingIDs.contains(change.id) {
                let rule = fresh.status.rules.first { $0.ruleID == change.ruleID }
                await NotificationService.shared.notifyOpened(change, rule: rule)
            }
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    func select(_ changeID: UUID?) async {
        selectedChangeID = changeID
        guard let changeID else {
            detail = nil
            return
        }
        guard let service else { return }
        do {
            detail = try await service.engine.textDiff(changeID: changeID)
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    // MARK: - Actions

    func addRule(path: String, kind: TargetKind, policy: Policy) async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        do {
            _ = try await service.engine.register(path: path, kind: kind, policy: policy)
            notice = "Protected"
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }

    func setPolicy(ruleID: UUID, policy: Policy) async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        do {
            _ = try await service.engine.setPolicy(ruleID: ruleID, policy: policy)
            notice = "Policy updated"
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }

    func removeRule(ruleID: UUID) async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        do {
            _ = try await service.engine.remove(ruleID: ruleID)
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }

    func accept(_ changeID: UUID) async {
        await decide(.accept, changeID: changeID)
    }

    func revert(_ changeID: UUID) async {
        await decide(.revert, changeID: changeID)
    }

    func recheck(_ changeID: UUID) async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        do {
            _ = try await service.engine.recheck(changeID)
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }

    func repair(ruleID: UUID) async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        do {
            _ = try await service.engine.repair(ruleID: ruleID)
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }

    /// PRD 6.1 step 4: after wake or a large wall-clock jump the engine reconciles and re-arms timers,
    /// turning expired, changed candidates into conflicts.
    func wake() async {
        guard let service else { return }
        await service.engine.handleWake()
    }

    func releaseAllLocks() async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        do {
            _ = try await service.engine.releaseAllLocks()
            notice = "Released all locks set by GateFS"
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }

    func rule(for changeID: UUID) -> RuleStatus? {
        guard let summary = pendingSummary(for: changeID) else { return nil }
        return snapshot?.status.rules.first { $0.ruleID == summary.ruleID }
    }

    /// Only active (pending / conflict) changes; closed changes are nil so stale notifications expire.
    func pendingSummary(for changeID: UUID) -> ChangeSummary? {
        snapshot?.pending.first(where: { $0.id == changeID })
    }

    /// Injects static sample state for offscreen snapshots; no engine is involved.
    func loadSample(_ snapshot: EngineSnapshot, detail: ChangeTextDiff?) {
        self.snapshot = snapshot
        self.detail = detail
        selectedChangeID = detail?.detail.summary.id
        now = Date()
        errorMessage = nil
        notice = nil
    }

    /// The human-readable message of an engine or system error.
    static func describe(_ error: Error) -> String {
        if let gateError = error as? GateFSError {
            return gateError.message
        }
        return "\(error)"
    }

    // MARK: - Private

    private func decide(_ action: Decision, changeID: UUID) async {
        errorMessage = nil
        guard let service else {
            errorMessage = "GateFS is not running."
            return
        }
        guard let summary = snapshot?.pending.first(where: { $0.id == changeID }) else {
            errorMessage = "That change is no longer pending."
            await refresh()
            return
        }
        do {
            try await service.engine.decide(action, expected: summary.revision)
        } catch let gateError as GateFSError {
            if case .revisionConflict = gateError {
                errorMessage = "A newer version is now shown; review it and decide again."
            } else {
                errorMessage = Self.describe(gateError)
            }
        } catch {
            errorMessage = Self.describe(error)
        }
        await refresh()
    }
}
