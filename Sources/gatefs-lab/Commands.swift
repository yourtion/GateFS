import Foundation
import GateFSContracts
import GateFSEngine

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
    let state: String
    let unit: String?
    let added: Int?
    let modified: Int?
    let removed: Int?
    let timeout: Int
}

/// Daemon-side implementation of every lab command. Each returns the text for client stdout.
enum Commands {
    static func handle(_ request: LabRequest, engine: ProtectionActor) async throws -> String {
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
        case "advance":
            let seconds = try mapped { try parseAdvance(request.arguments) }
            try await engine.advanceClock(bySeconds: seconds)
            return "ok"
        case "stop":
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
        guard let state = args.string("--state") else {
            throw UsageError(message: "missing --state")
        }
        let allowedStates = ["ready", "pending", "conflict", "externally-reverted", "accepted", "reverted"]
        guard allowedStates.contains(state) else {
            throw UsageError(message: "invalid --state: \(state)")
        }
        let timeout = try args.int("--timeout") ?? 10
        return WaitSpec(
            state: state,
            unit: args.string("--unit"),
            added: try args.int("--added"),
            modified: try args.int("--modified"),
            removed: try args.int("--removed"),
            timeout: timeout
        )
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

    // MARK: - Wait

    private static func wait(spec: WaitSpec, engine: ProtectionActor) async throws -> String {
        switch spec.state {
        case "ready":
            return try await waitReady(timeout: spec.timeout, engine: engine)
        case "pending", "conflict":
            guard let target = ChangeState(rawValue: spec.state) else {
                throw GateFSError.invalidArgument("invalid state: \(spec.state)")
            }
            let deadline = Date().addingTimeInterval(TimeInterval(max(spec.timeout, 0)))
            while true {
                let list = try await engine.pending()
                if let match = list.first(where: { matches($0, target: target, spec: spec) }) {
                    return try encodeLine(match)
                }
                if Date() >= deadline { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw GateFSError.timedOut("wait timed out after \(spec.timeout)s for state \(spec.state)")
        default:
            // State transitions for these outcomes arrive with PR3.
            throw GateFSError.unsupported("state \(spec.state) is not waitable yet")
        }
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
            throw LabInternalError(message: "failed to encode output: \(error)")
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
            throw LabInternalError(message: "GATEFS_LAB_SESSION_DIR is not set")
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
