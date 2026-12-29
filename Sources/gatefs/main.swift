import Foundation
import Darwin
import GateFSContracts
import GateFSIPC

private let versionText = "GateFS 0.3.0 (schema 1)"

private let usageText = """
usage: gatefs <command> [options]
  status [--json]
  changes [--json]
  diff <changeID> [--json]
  text-diff <changeID> [--json]
  --version
  --help
options:
  --state-dir <path>
"""

private struct EndpointFile: Decodable {
    let socketPath: String
}

private struct StatusView: Decodable {
    struct RuleView: Decodable {
        let mode: String
        let health: String
        let pendingCount: Int
        let path: String
    }

    let state: String
    let pendingCount: Int
    let rules: [RuleView]
}

private struct ChangesView: Decodable {
    struct ChangeView: Decodable {
        let id: String
        let state: String
        let unit: String
        let added: Int
        let modified: Int
        let removed: Int
        let deadline: String?
    }

    let changes: [ChangeView]
}

private struct DiffView: Decodable {
    struct FileView: Decodable {
        let relativePath: String
        let kind: String
    }

    let changes: [FileView]
}

private struct TextDiffView: Decodable {
    struct DiffLines: Decodable {
        struct Line: Decodable {
            let kind: String
            let text: String
        }

        let lines: [Line]
    }

    struct FileView: Decodable {
        let relativePath: String
        let diff: DiffLines?
    }

    let files: [FileView]
}

private func fail(_ code: String, _ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data("gatefs: \(code): \(message)\n".utf8))
    exit(status)
}

private func writeStdout(_ text: String) {
    if text.isEmpty { return }
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

private func formatStatus(_ output: String) -> String {
    guard let view = try? JSONDecoder().decode(StatusView.self, from: Data(output.utf8)) else {
        fail("io-failure", "invalid status response", status: 6)
    }
    var lines = ["state=\(view.state) pending=\(view.pendingCount)"]
    for rule in view.rules {
        lines.append("\(rule.mode)\t\(rule.health)\t\(rule.pendingCount)\t\(rule.path)")
    }
    return lines.joined(separator: "\n")
}

private func formatChanges(_ output: String) -> String {
    guard let view = try? JSONDecoder().decode(ChangesView.self, from: Data(output.utf8)) else {
        fail("io-failure", "invalid changes response", status: 6)
    }
    return view.changes.map { change in
        let counts = "+\(change.added)m\(change.modified)~\(change.removed)"
        return [
            change.id.lowercased(),
            change.state,
            change.unit,
            counts,
            change.deadline ?? "-",
        ].joined(separator: "\t")
    }.joined(separator: "\n")
}

private func formatDiff(_ output: String) -> String {
    guard let view = try? JSONDecoder().decode(DiffView.self, from: Data(output.utf8)) else {
        fail("io-failure", "invalid diff response", status: 6)
    }
    return view.changes.map { "\($0.kind)\t\($0.relativePath)" }.joined(separator: "\n")
}

private func formatTextDiff(_ output: String) -> String {
    guard let view = try? JSONDecoder().decode(TextDiffView.self, from: Data(output.utf8)) else {
        fail("io-failure", "invalid text-diff response", status: 6)
    }
    var lines: [String] = []
    for file in view.files {
        lines.append("--- \(file.relativePath)")
        for line in file.diff?.lines ?? [] {
            let prefix: String
            switch line.kind {
            case "added":
                prefix = "+"
            case "removed":
                prefix = "-"
            default:
                prefix = " "
            }
            lines.append(prefix + line.text)
        }
    }
    return lines.joined(separator: "\n")
}

private func run(_ arguments: [String]) -> Never {
    var rest: [String] = []
    var stateDirectory: String?
    var index = 0
    while index < arguments.count {
        let token = arguments[index]
        if token == "--state-dir" {
            guard index + 1 < arguments.count else {
                fail("invalid-argument", "missing value for --state-dir", status: 2)
            }
            stateDirectory = arguments[index + 1]
            index += 2
        } else {
            rest.append(token)
            index += 1
        }
    }

    guard let command = rest.first else {
        fail("invalid-argument", "missing command", status: 2)
    }

    if command == "--version" {
        guard rest.count == 1 else {
            fail("invalid-argument", "unexpected argument: \(rest[1])", status: 2)
        }
        writeStdout(versionText)
        exit(0)
    }
    if command == "--help" || command == "-h" || command == "help" {
        writeStdout(usageText)
        exit(0)
    }

    let knownCommands = ["status", "changes", "diff", "text-diff"]
    guard knownCommands.contains(command) else {
        fail("invalid-argument", "unknown command: \(command) (this CLI is read-only)", status: 2)
    }

    var json = false
    var positional: [String] = []
    for argument in rest.dropFirst() {
        if argument == "--json" {
            json = true
        } else if argument.hasPrefix("-") {
            fail("invalid-argument", "unknown option: \(argument)", status: 2)
        } else {
            positional.append(argument)
        }
    }

    switch command {
    case "status", "changes":
        guard positional.isEmpty else {
            fail("invalid-argument", "\(command) takes no positional arguments", status: 2)
        }
    default:
        guard positional.count == 1 else {
            fail("invalid-argument", "\(command) requires exactly one change id", status: 2)
        }
    }

    let rawDirectory = stateDirectory ?? "~/Library/Application Support/GateFS"
    let directory = (rawDirectory as NSString).expandingTildeInPath
    let endpointPath = directory + "/endpoint.json"
    guard let data = FileManager.default.contents(atPath: endpointPath),
          let endpoint = try? JSONDecoder().decode(EndpointFile.self, from: data),
          !endpoint.socketPath.isEmpty
    else {
        fail("service-unavailable", "GateFS is not running", status: 3)
    }

    let request = IPCRequest(command: command, arguments: positional)
    let response: IPCResponse
    do {
        response = try UnixSocketClient.send(request, to: endpoint.socketPath, timeout: 30)
    } catch let error as IPCClientError {
        switch error {
        case .notRunning:
            fail("service-unavailable", "GateFS is not running", status: 3)
        case .unauthorized:
            fail(
                "unauthorized",
                "this gatefs binary is not the one shipped with the running GateFS app",
                status: 4
            )
        case .timedOut:
            fail("timed-out", "no response from GateFS", status: 7)
        case .malformed:
            fail("io-failure", "malformed response from GateFS", status: 6)
        }
    } catch let error as GateFSError {
        fail(error.code, error.message, status: error.exitCode)
    } catch {
        fail("io-failure", "\(error)", status: 6)
    }

    if !response.ok {
        let error = response.error
        fail(
            error?.code ?? "internal-error",
            error?.message ?? "empty error response",
            status: error?.exitCode ?? 6
        )
    }

    let output = response.output ?? ""
    if json {
        writeStdout(output)
        exit(0)
    }

    let text: String
    switch command {
    case "status":
        text = formatStatus(output)
    case "changes":
        text = formatChanges(output)
    case "diff":
        text = formatDiff(output)
    case "text-diff":
        text = formatTextDiff(output)
    default:
        text = output
    }
    writeStdout(text)
    exit(0)
}

signal(SIGPIPE, SIG_IGN)
run(Array(CommandLine.arguments.dropFirst()))
