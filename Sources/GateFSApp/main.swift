import AppKit
import Foundation
import Darwin
import GateFSContracts

private let versionText = "GateFS 0.3.0 (schema 1)"

private func failUsage(_ message: String) -> Never {
    FileHandle.standardError.write(Data("gatefs-app: \(message)\n".utf8))
    exit(2)
}

/// Parses `<path>:<kind>:<policy>[:<delay>]`. The path may itself contain colons; the
/// trailing components are matched from the right.
private func parseRule(_ raw: String) -> RuleSpec? {
    let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.count >= 3 else { return nil }
    let policyNames = ["auto-revert", "manual", "monitor", "block"]

    var delay: Int?
    var policyIndex = parts.count - 1
    if !policyNames.contains(parts[policyIndex]) {
        guard let parsedDelay = Int(parts[policyIndex]) else { return nil }
        delay = parsedDelay
        policyIndex -= 1
    }
    guard policyIndex >= 2 else { return nil }
    let policyName = parts[policyIndex]
    let kindName = parts[policyIndex - 1]
    let path = parts[0..<(policyIndex - 1)].joined(separator: ":")
    guard !path.isEmpty else { return nil }
    guard let kind = TargetKind(rawValue: kindName) else { return nil }

    let policy: Policy
    switch policyName {
    case "auto-revert":
        guard let delay, delay > 0 else { return nil }
        policy = .autoRevert(seconds: delay)
    case "manual":
        guard delay == nil else { return nil }
        policy = .manual
    case "monitor":
        guard delay == nil else { return nil }
        policy = .monitor
    case "block":
        guard delay == nil else { return nil }
        policy = .block
    default:
        return nil
    }
    return RuleSpec(path: path, kind: kind, policy: policy)
}

private func renderSnapshots(_ arguments: [String]) -> Never {
    guard arguments.count == 2 else {
        failUsage("invalid-argument: --snapshot requires a directory")
    }
    let directory = arguments[1]
    do {
        let paths = try MainActor.assumeIsolated {
            _ = NSApplication.shared
            return try SnapshotRenderer.renderAll(to: directory)
        }
        for path in paths {
            print(path)
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("gatefs-app: snapshot failed: \(error)\n".utf8))
        exit(1)
    }
}

private func run(_ arguments: [String]) -> Never {
    if arguments.isEmpty {
        MainActor.assumeIsolated {
            GateFSMenuApp.main()
        }
        exit(0)
    }

    if arguments == ["--version"] {
        FileHandle.standardOutput.write(Data((versionText + "\n").utf8))
        exit(0)
    }

    if arguments.first == "--snapshot" {
        renderSnapshots(arguments)
    }

    if arguments.first == "--uninstall" {
        runUninstall(Array(arguments.dropFirst()))
    }

    guard arguments.first == "--headless" else {
        failUsage("invalid-argument: unknown option: \(arguments.first ?? "")")
    }

    var stateDirectory = "~/Library/Application Support/GateFS"
    var rules: [RuleSpec] = []
    var index = 1
    while index < arguments.count {
        let token = arguments[index]
        switch token {
        case "--state-dir":
            guard index + 1 < arguments.count else {
                failUsage("invalid-argument: missing value for --state-dir")
            }
            stateDirectory = arguments[index + 1]
            index += 2
        case "--rule":
            guard index + 1 < arguments.count else {
                failUsage("invalid-argument: missing value for --rule")
            }
            guard let rule = parseRule(arguments[index + 1]) else {
                failUsage("invalid-argument: invalid --rule: \(arguments[index + 1])")
            }
            rules.append(rule)
            index += 2
        default:
            failUsage("invalid-argument: unknown option: \(token)")
        }
    }

    HeadlessApp.run(stateDirectory: stateDirectory, rules: rules)
}

signal(SIGPIPE, SIG_IGN)
run(Array(CommandLine.arguments.dropFirst()))
