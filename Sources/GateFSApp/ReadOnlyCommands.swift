import Foundation
import GateFSContracts
import GateFSCore
import GateFSIPC
import GateFSEngine

/// JSON shape for `changes --json`.
struct ChangesOutput: Codable, Sendable {
    let schemaVersion: Int
    let changes: [ChangeSummary]
}

/// JSON shape for `ping`.
struct PingOutput: Codable, Sendable {
    let ok: Bool
    let schemaVersion: Int
}

/// Read-only IPC surface of the headless app: query commands only, never writes.
enum ReadOnlyCommands {
    /// Returns JSON text (one line) for `status`, `changes`, `diff <id>`, `text-diff <id>`, `ping`.
    /// Anything else throws IPCErrorInfo(invalid-argument, "read-only service; \(command) is not available", exitCode 2).
    static func handle(_ request: IPCRequest, engine: ProtectionActor) async throws -> String {
        switch request.command {
        case "ping":
            return try encodeLine(PingOutput(ok: true, schemaVersion: 1))
        case "status":
            let status = try await engine.status()
            return try encodeLine(status)
        case "changes":
            let list = try await engine.pending()
            return try encodeLine(ChangesOutput(schemaVersion: 1, changes: list))
        case "diff":
            let id = try changeID(from: request.arguments, command: "diff")
            let detail = try await engine.detail(changeID: id)
            return try encodeLine(detail)
        case "text-diff":
            let id = try changeID(from: request.arguments, command: "text-diff")
            let result = try await engine.textDiff(changeID: id)
            return try encodeLine(ChangeTextDiffOutput(result))
        default:
            throw IPCErrorInfo(
                code: "invalid-argument",
                message: "read-only service; \(request.command) is not available",
                exitCode: 2
            )
        }
    }

    private static func changeID(from arguments: [String], command: String) throws -> UUID {
        let positional = arguments.filter { $0 != "--json" }
        guard positional.count == 1, let raw = positional.first else {
            throw GateFSError.invalidArgument("\(command) requires exactly one change id")
        }
        guard let id = UUID(uuidString: raw) else {
            throw GateFSError.invalidArgument("invalid change id: \(raw)")
        }
        return id
    }

    private static func encodeLine<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try JSONCodec.encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw GateFSError.ioFailure("failed to encode output: \(error)")
        }
    }
}

// MARK: - text-diff JSON

// TextDiff's synthesized Codable only stores `lines`, but the CLI wire format carries the
// line counts (added/removed) alongside the lines themselves.

private struct TextDiffOutput: Encodable {
    let lines: [TextDiffLine]
    let added: Int
    let removed: Int

    init(_ diff: TextDiff) {
        self.lines = diff.lines
        self.added = diff.added
        self.removed = diff.removed
    }
}

private struct FileTextDiffOutput: Encodable {
    let relativePath: String
    let kind: ChangeKind
    let isDirectory: Bool
    let isBinary: Bool
    let oldSize: Int?
    let newSize: Int?
    let oldExecutable: Bool?
    let newExecutable: Bool?
    let diff: TextDiffOutput?
    let busy: Bool

    init(_ file: FileTextDiff) {
        self.relativePath = file.relativePath
        self.kind = file.kind
        self.isDirectory = file.isDirectory
        self.isBinary = file.isBinary
        self.oldSize = file.oldSize
        self.newSize = file.newSize
        self.oldExecutable = file.oldExecutable
        self.newExecutable = file.newExecutable
        self.diff = file.diff.map(TextDiffOutput.init)
        self.busy = file.busy
    }
}

private struct ChangeTextDiffOutput: Encodable {
    let detail: ChangeDetail
    let files: [FileTextDiffOutput]

    init(_ value: ChangeTextDiff) {
        self.detail = value.detail
        self.files = value.files.map(FileTextDiffOutput.init)
    }
}
