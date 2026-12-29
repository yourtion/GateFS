import Foundation
import GateFSContracts
import GateFSIPC
import GateFSEngine
import GateFSStore

/// JSON shape for `changes --json`.
struct ChangesOutput: Codable, Sendable {
    let schemaVersion: Int
    let changes: [ChangeSummary]
}

/// Parsed arguments for `add`.
struct AddSpec {
    let rel: String
    let kind: TargetKind
    let policy: Policy
}

/// Parsed arguments for `diff`.
struct DiffSpec {
    let id: String
    let json: Bool
}

/// Parsed arguments for `wait`.
struct WaitSpec {
    let state: String?
    let events: String?
    let unit: String?
    let added: Int?
    let modified: Int?
    let removed: Int?
    /// Restricts the wait to one change, so a loop can wait for this round's record and not be released by a
    /// previous round's record for the same unit.
    let changeID: UUID?
    let timeout: Int
}

/// Parsed arguments for `events`.
struct EventsSpec {
    let json: Bool
    let limit: Int
    let ruleID: String?
}

/// Parsed `fault` subcommand.
enum FaultAction: Equatable {
    case show
    case clear
    case failNextRevert(String)
    case crashAfterStep(Int)
}

/// Parsed arguments for `accept` and `revert`.
struct DecisionSpec {
    let id: String
    let generation: UInt64?
}

/// Parsed arguments for `history`.
struct HistorySpec {
    let json: Bool
    let limit: Int
}

/// Parsed arguments for `locks`.
struct LocksSpec {
    let id: String
    let json: Bool
}

/// Daemon-side implementation of every lab command. Each returns the text for client stdout.
enum Commands {
    static func handle(_ request: IPCRequest, engine: ProtectionActor) async throws -> String {
        switch request.command {
        case "root":
            return SessionLayout.root(try sessionDirectory())
        case "add":
            let spec = try mapped { try parseAdd(request.arguments) }
            let rel = try validatedRelativePath(spec.rel)
            let absolute = SessionLayout.root(try sessionDirectory()) + "/" + rel
            let status = try await engine.register(path: absolute, kind: spec.kind, policy: spec.policy)
            return try encodeLine(status)
        case "status":
            let json = try mapped { try parseStatus(request.arguments) }
            let serviceStatus = try await engine.status()
            return json ? try encodeLine(serviceStatus) : statusText(serviceStatus)
        case "changes":
            let json = try mapped { try parseChanges(request.arguments) }
            let list = try await engine.pending()
            if json {
                return try encodeLine(ChangesOutput(schemaVersion: 1, changes: list))
            }
            return list.map(changesLine).joined(separator: "\n")
        case "diff":
            let spec = try mapped { try parseDiff(request.arguments) }
            guard let id = UUID(uuidString: spec.id) else {
                throw GateFSError.invalidArgument("invalid change id: \(spec.id)")
            }
            let detail = try await engine.detail(changeID: id)
            if spec.json {
                return try encodeLine(detail)
            }
            var lines = [changesLine(detail.summary)]
            for change in detail.changes {
                lines.append("\(change.kind.rawValue)\t\(change.relativePath)")
            }
            return lines.joined(separator: "\n")
        case "wait":
            let spec = try mapped { try parseWait(request.arguments) }
            return try await wait(spec: spec, engine: engine)
        case "accept":
            let spec = try mapped { try parseDecision(request.arguments) }
            return try await applyDecision(spec, action: .accept, engine: engine)
        case "revert":
            let spec = try mapped { try parseDecision(request.arguments) }
            return try await applyDecision(spec, action: .revert, engine: engine)
        case "history":
            let spec = try mapped { try parseHistory(request.arguments) }
            let list = try await engine.history(limit: spec.limit)
            if spec.json {
                return try encodeLine(ChangesOutput(schemaVersion: 1, changes: list))
            }
            return list.map(historyLine).joined(separator: "\n")
        case "advance":
            let seconds = try mapped { try parseAdvance(request.arguments) }
            try await engine.advanceClock(bySeconds: seconds)
            if seconds > 0, let directory = ProcessInfo.processInfo.environment["GATEFS_LAB_SESSION_DIR"] {
                ManualClockFile.recordAdvance(seconds, sessionDirectory: directory)
            }
            return "ok"
        case "reconcile":
            _ = try mapped { try parseNoArguments(request.arguments, command: "reconcile") }
            try await engine.reconcileAll()
            return "ok"
        case "wake":
            _ = try mapped { try parseNoArguments(request.arguments, command: "wake") }
            await engine.handleWake()
            return "ok"
        case "repair":
            let idText = try mapped { try parseSingleID(request.arguments, command: "repair") }
            guard let id = UUID(uuidString: idText) else {
                throw GateFSError.invalidArgument("invalid rule id: \(idText)")
            }
            return try encodeLine(try await engine.repair(ruleID: id))
        case "recheck":
            let idText = try mapped { try parseSingleID(request.arguments, command: "recheck") }
            guard let id = UUID(uuidString: idText) else {
                throw GateFSError.invalidArgument("invalid change id: \(idText)")
            }
            return try encodeLine(try await engine.recheck(id))
        case "events":
            let spec = try mapped { try parseEvents(request.arguments) }
            let ruleID: UUID?
            if let raw = spec.ruleID {
                guard let parsed = UUID(uuidString: raw) else {
                    throw GateFSError.invalidArgument("invalid rule id: \(raw)")
                }
                ruleID = parsed
            } else {
                ruleID = nil
            }
            let list = try await engine.events(ruleID: ruleID, limit: spec.limit)
            if spec.json {
                return try encodeLine(list)
            }
            return list.map(eventLine).joined(separator: "\n")
        case "locks":
            let spec = try mapped { try parseLocks(request.arguments) }
            guard let id = UUID(uuidString: spec.id) else {
                throw GateFSError.invalidArgument("invalid rule id: \(spec.id)")
            }
            let records = try await engine.locks(ruleID: id)
            if spec.json {
                return try encodeLine(records)
            }
            return records.map(lockLine).joined(separator: "\n")
        case "unlock":
            let idText = try mapped { try parseSingleID(request.arguments, command: "unlock") }
            guard let id = UUID(uuidString: idText) else {
                throw GateFSError.invalidArgument("invalid rule id: \(idText)")
            }
            let outcome = try await engine.remove(ruleID: id)
            let released = outcome?.released.count ?? 0
            let skipped = outcome?.skipped.count ?? 0
            return "released=\(released) skipped=\(skipped)"
        case "release-all":
            try mapped { try parseNoArguments(request.arguments, command: "release-all") }
            let outcomes = try await engine.releaseAllLocks()
            let lines = outcomes.keys
                .sorted { $0.uuidString < $1.uuidString }
                .compactMap { id -> String? in
                    guard let outcome = outcomes[id] else { return nil }
                    return "\(id.uuidString.lowercased())\treleased=\(outcome.released.count) skipped=\(outcome.skipped.count)"
                }
            return lines.joined(separator: "\n")
        case "fault":
            let action = try mapped { try parseFault(request.arguments) }
            switch action {
            case .show:
                return try encodeLine(await engine.currentFaults())
            case .clear:
                await engine.setFaults(FaultSpec())
                return "ok"
            case .failNextRevert(let message):
                await engine.setFaults(FaultSpec(failNextRevert: message))
                return "ok"
            case .crashAfterStep(let step):
                await engine.setFaults(FaultSpec(crashAfterStep: step))
                return "ok"
            }
        case "restart":
            _ = try mapped { try parseNoArguments(request.arguments, command: "restart") }
            Task.detached {
                try? await Task.sleep(for: .milliseconds(100))
                exit(0)
            }
            return "restarting"
        case "stop":
            await engine.stopWatching()
            Task.detached {
                try? await Task.sleep(for: .milliseconds(100))
                exit(0)
            }
            return "stopped"
        default:
            throw GateFSError.invalidArgument("unknown command: \(request.command)")
        }
    }

    // MARK: - Client-side argument parsing (validation before sending)

    static func parseAdd(_ raw: [String]) throws -> AddSpec {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.count == 1, let rel = args.positional.first else {
            throw UsageError(message: "add requires exactly one relative path")
        }
        guard let kindRaw = args.string("--kind") else {
            throw UsageError(message: "missing --kind")
        }
        guard let kind = TargetKind(rawValue: kindRaw) else {
            throw UsageError(message: "invalid --kind: \(kindRaw)")
        }
        guard let modeRaw = args.string("--mode") else {
            throw UsageError(message: "missing --mode")
        }
        let policy: Policy
        switch modeRaw {
        case "auto-revert":
            guard let delay = try args.int("--delay") else {
                throw UsageError(message: "--mode auto-revert requires --delay")
            }
            guard delay > 0 else {
                throw UsageError(message: "--delay must be a positive integer")
            }
            policy = .autoRevert(seconds: delay)
        case "manual":
            try rejectDelay(args)
            policy = .manual
        case "monitor":
            try rejectDelay(args)
            policy = .monitor
        case "block":
            try rejectDelay(args)
            policy = .block
        default:
            throw UsageError(message: "invalid --mode: \(modeRaw)")
        }
        return AddSpec(rel: rel, kind: kind, policy: policy)
    }

    static func parseStatus(_ raw: [String]) throws -> Bool {
        let args = try Arguments(raw, flagNames: ["--json"])
        guard args.positional.isEmpty else {
            throw UsageError(message: "status takes no positional arguments")
        }
        return args.bool("--json")
    }

    static func parseChanges(_ raw: [String]) throws -> Bool {
        let args = try Arguments(raw, flagNames: ["--json"])
        guard args.positional.isEmpty else {
            throw UsageError(message: "changes takes no positional arguments")
        }
        return args.bool("--json")
    }

    static func parseDiff(_ raw: [String]) throws -> DiffSpec {
        let args = try Arguments(raw, flagNames: ["--json"])
        guard args.positional.count == 1, let id = args.positional.first else {
            throw UsageError(message: "diff requires a change id")
        }
        return DiffSpec(id: id, json: args.bool("--json"))
    }

    static func parseWait(_ raw: [String]) throws -> WaitSpec {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "wait takes no positional arguments")
        }
        let state = args.string("--state")
        let events = args.string("--events")
        guard (state != nil) != (events != nil) else {
            throw UsageError(message: "wait requires exactly one of --state or --events")
        }
        if let state {
            let allowedStates = ["ready", "pending", "conflict", "externally-reverted", "accepted", "reverted"]
            guard allowedStates.contains(state) else {
                throw UsageError(message: "invalid --state: \(state)")
            }
        }
        if let events, events.isEmpty {
            throw UsageError(message: "--events requires an event kind")
        }
        let timeout = try args.int("--timeout") ?? 10
        return WaitSpec(
            state: state,
            events: events,
            unit: args.string("--unit"),
            added: try args.int("--added"),
            modified: try args.int("--modified"),
            removed: try args.int("--removed"),
            changeID: try parseChangeID(args.string("--change")),
            timeout: timeout
        )
    }

    private static func parseChangeID(_ raw: String?) throws -> UUID? {
        guard let raw else { return nil }
        guard let id = UUID(uuidString: raw) else {
            throw UsageError(message: "invalid --change: \(raw)")
        }
        return id
    }

    static func parseNoArguments(_ raw: [String], command: String) throws -> Void {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "\(command) takes no positional arguments")
        }
    }

    static func parseSingleID(_ raw: [String], command: String) throws -> String {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.count == 1, let id = args.positional.first else {
            throw UsageError(message: "\(command) requires exactly one id")
        }
        return id
    }

    static func parseEvents(_ raw: [String]) throws -> EventsSpec {
        let args = try Arguments(raw, flagNames: ["--json"])
        guard args.positional.isEmpty else {
            throw UsageError(message: "events takes no positional arguments")
        }
        let limit = try args.int("--limit") ?? 100
        guard limit >= 0 else {
            throw UsageError(message: "--limit must not be negative")
        }
        return EventsSpec(json: args.bool("--json"), limit: limit, ruleID: args.string("--rule"))
    }

    static func parseFault(_ raw: [String]) throws -> FaultAction {
        let args = try Arguments(raw, flagNames: [])
        guard let subcommand = args.positional.first else {
            throw UsageError(message: "fault requires a subcommand: show|clear|fail-next-revert|crash-after-step")
        }
        switch subcommand {
        case "show", "clear":
            guard args.positional.count == 1 else {
                throw UsageError(message: "fault \(subcommand) takes no arguments")
            }
            return subcommand == "show" ? .show : .clear
        case "fail-next-revert":
            guard args.positional.count == 2 else {
                throw UsageError(message: "fault fail-next-revert requires a message")
            }
            return .failNextRevert(args.positional[1])
        case "crash-after-step":
            guard args.positional.count == 2, let step = Int(args.positional[1]), step > 0 else {
                throw UsageError(message: "fault crash-after-step requires a positive step number")
            }
            return .crashAfterStep(step)
        default:
            throw UsageError(message: "unknown fault subcommand: \(subcommand)")
        }
    }

    static func parseAdvance(_ raw: [String]) throws -> Int {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.count == 1,
              let text = args.positional.first,
              let seconds = Int(text)
        else {
            throw UsageError(message: "advance requires an integer number of seconds")
        }
        return seconds
    }

    static func parseDecision(_ raw: [String]) throws -> DecisionSpec {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.count == 1, let id = args.positional.first else {
            throw UsageError(message: "decision requires exactly one change id")
        }
        var generation: UInt64?
        if let rawGeneration = args.string("--generation") {
            guard let parsed = UInt64(rawGeneration) else {
                throw UsageError(message: "expected a non-negative integer for --generation, got '\(rawGeneration)'")
            }
            generation = parsed
        }
        return DecisionSpec(id: id, generation: generation)
    }

    static func parseHistory(_ raw: [String]) throws -> HistorySpec {
        let args = try Arguments(raw, flagNames: ["--json"])
        guard args.positional.isEmpty else {
            throw UsageError(message: "history takes no positional arguments")
        }
        let limit = try args.int("--limit") ?? 50
        guard limit >= 0 else {
            throw UsageError(message: "--limit must not be negative")
        }
        return HistorySpec(json: args.bool("--json"), limit: limit)
    }

    static func parseLocks(_ raw: [String]) throws -> LocksSpec {
        let args = try Arguments(raw, flagNames: ["--json"])
        guard args.positional.count == 1, let id = args.positional.first else {
            throw UsageError(message: "locks requires exactly one rule id")
        }
        return LocksSpec(id: id, json: args.bool("--json"))
    }

    // MARK: - Decisions

    private static func applyDecision(_ spec: DecisionSpec, action: Decision, engine: ProtectionActor) async throws -> String {
        guard let id = UUID(uuidString: spec.id) else {
            throw GateFSError.invalidArgument("invalid change id")
        }
        let before = try await engine.history(limit: 500)
        guard let current = before.first(where: { $0.id == id }) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        let revision = Revision(
            changeID: id,
            generation: spec.generation ?? current.generation,
            manifestDigest: current.candidateDigest
        )
        try await engine.decide(action, expected: revision)
        let after = try await engine.history(limit: 500)
        guard let updated = after.first(where: { $0.id == id }) else {
            throw GateFSError.invalidArgument("unknown change")
        }
        return try encodeLine(updated)
    }

    // MARK: - Wait

    private static func wait(spec: WaitSpec, engine: ProtectionActor) async throws -> String {
        if let kind = spec.events {
            return try await waitEvent(kind: kind, timeout: spec.timeout, engine: engine)
        }
        guard let state = spec.state else {
            throw GateFSError.invalidArgument("missing --state")
        }
        if state == "ready" {
            return try await waitReady(timeout: spec.timeout, engine: engine)
        }
        guard let target = ChangeState(rawValue: state) else {
            throw GateFSError.invalidArgument("invalid state: \(state)")
        }
        let deadline = Date().addingTimeInterval(TimeInterval(max(spec.timeout, 0)))
        // Records already in the target state when the wait begins are baseline. The lab clock can be frozen
        // (manual clock), so a record's timestamp cannot tell old from new; identity can.
        let baselineIds = Set(
            try await engine.history(limit: 200)
                .filter { $0.state == target }
                .map(\.id)
        )
        while true {
            let candidates: [ChangeSummary]
            switch target {
            case .pending, .conflict:
                candidates = try await engine.pending()
            case .reverted, .accepted, .externallyReverted, .checking, .applying:
                candidates = try await engine.history(limit: 200)
            }
            let matching = candidates.filter { matches($0, target: target, spec: spec) }
            // A record that entered the target state after the wait began always wins over pre-existing ones;
            // a matching baseline record is still returned so an already-satisfied wait resolves immediately.
            if let fresh = matching.first(where: { !baselineIds.contains($0.id) }) {
                return try encodeLine(fresh)
            }
            if let existing = matching.first {
                return try encodeLine(existing)
            }
            if Date() >= deadline { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw GateFSError.timedOut("wait timed out after \(spec.timeout)s for state \(state)")
    }

    private static func waitEvent(kind: String, timeout: Int, engine: ProtectionActor) async throws -> String {
        let startMaxID = (try await engine.events(ruleID: nil, limit: 200)).map(\.id).max() ?? 0
        let deadline = Date().addingTimeInterval(TimeInterval(max(timeout, 0)))
        while true {
            let events = try await engine.events(ruleID: nil, limit: 200)
            if let match = events.first(where: { $0.kind == kind && $0.id > startMaxID }) {
                return try encodeLine(match)
            }
            if Date() >= deadline { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw GateFSError.timedOut("wait timed out after \(timeout)s for event \(kind)")
    }

    private static func waitReady(timeout: Int, engine: ProtectionActor) async throws -> String {
        let deadline = Date().addingTimeInterval(TimeInterval(max(timeout, 0)))
        while true {
            let status = try await engine.status()
            if !status.rules.isEmpty && status.rules.allSatisfy({ $0.health == .running }) {
                return statusText(status)
            }
            if Date() >= deadline { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw GateFSError.timedOut("wait timed out after \(timeout)s for state ready")
    }

    private static func matches(_ change: ChangeSummary, target: ChangeState, spec: WaitSpec) -> Bool {
        guard change.state == target else { return false }
        if let unit = spec.unit, change.unit != unit { return false }
        if let id = spec.changeID, change.id != id { return false }
        if let added = spec.added, change.added < added { return false }
        if let modified = spec.modified, change.modified < modified { return false }
        if let removed = spec.removed, change.removed < removed { return false }
        return true
    }

    // MARK: - Formatting

    private static func statusText(_ status: ServiceStatus) -> String {
        var lines = ["state=\(status.state) pending=\(status.pendingCount)"]
        for rule in status.rules {
            lines.append("\(rule.mode)\t\(rule.health.rawValue)\t\(rule.pendingCount)\t\(rule.path)")
        }
        return lines.joined(separator: "\n")
    }

    private static func changesLine(_ change: ChangeSummary) -> String {
        let deadline = change.deadline.map { isoString($0) } ?? "-"
        let counts = "+\(change.added)m\(change.modified)~\(change.removed)"
        return [
            change.id.uuidString.lowercased(),
            change.state.rawValue,
            change.unit,
            counts,
            deadline,
        ].joined(separator: "\t")
    }

    private static func eventLine(_ event: EventRecord) -> String {
        [
            isoString(event.time),
            event.kind,
            event.unit ?? "",
            event.result,
            event.detail ?? "",
        ].joined(separator: "\t")
    }

    private static func lockLine(_ record: LockRecord) -> String {
        [
            record.path,
            record.phase,
            record.identity,
            String(record.originalFlags),
            String(record.appliedMask),
        ].joined(separator: "\t")
    }

    private static func historyLine(_ change: ChangeSummary) -> String {
        let counts = "+\(change.added)m\(change.modified)~\(change.removed)"
        return [
            change.id.uuidString.lowercased(),
            change.state.rawValue,
            change.unit,
            counts,
            change.reason ?? "-",
        ].joined(separator: "\t")
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func encodeLine<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try JSONCodec.encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw IPCInternalError(message: "failed to encode output: \(error)")
        }
    }

    // MARK: - Helpers

    private static func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as UsageError {
            throw GateFSError.invalidArgument(error.message)
        }
    }

    private static func rejectDelay(_ args: Arguments) throws {
        if args.string("--delay") != nil {
            throw UsageError(message: "--delay is only valid with --mode auto-revert")
        }
    }

    private static func sessionDirectory() throws -> String {
        guard let directory = ProcessInfo.processInfo.environment["GATEFS_LAB_SESSION_DIR"],
              !directory.isEmpty
        else {
            throw IPCInternalError(message: "GATEFS_LAB_SESSION_DIR is not set")
        }
        return directory
    }

    private static func validatedRelativePath(_ rel: String) throws -> String {
        let components = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard !rel.isEmpty, !rel.hasPrefix("/"), !components.contains("..") else {
            throw GateFSError.invalidArgument("path must be relative to the lab root and must not contain '..'")
        }
        return rel
    }
}
