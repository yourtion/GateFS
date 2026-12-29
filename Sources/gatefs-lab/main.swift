import Foundation
import Darwin
import GateFSContracts
import GateFSIPC

private let usageText = """
usage: gatefs-lab <command> [options]
  start [--clock manual|real] [--foreground] [--keep]
  stop --session <token>
  list
  root --session <token>
  add <relpath> --kind skills|directory|file --mode auto-revert|manual|monitor|block [--delay N] --session <token>
  status [--json] --session <token>
  changes [--json] --session <token>
  diff <changeID> [--json] --session <token>
  wait --state <ready|pending|conflict|externally-reverted|accepted|reverted> [--unit U] [--added N] [--modified N] [--removed N] [--change <id>] [--timeout S] --session <token>
  wait --events <kind> [--timeout S] --session <token>
  accept <changeID> [--generation N] --session <token>
  revert <changeID> [--generation N] --session <token>
  history [--json] [--limit N] --session <token>
  events [--json] [--limit N] [--rule <ruleID>] --session <token>
  locks <ruleID> [--json] --session <token>
  unlock <ruleID> --session <token>
  release-all --session <token>
  advance <seconds> --session <token>
  reconcile --session <token>
  wake --session <token>
  repair <ruleID> --session <token>
  recheck <changeID> --session <token>
  fault show --session <token>
  fault clear --session <token>
  fault fail-next-revert <message> --session <token>
  fault crash-after-step <N> --session <token>
  restart --session <token>
  wait-daemon-exit [--timeout S] --session <token>
"""

private func run(_ arguments: [String]) throws -> Int32 {
    // Extract --session wherever it appears so it can precede or follow the subcommand.
    var rest: [String] = []
    var session: String?
    var index = 1
    while index < arguments.count {
        let token = arguments[index]
        if token == "--session" {
            guard index + 1 < arguments.count else {
                throw UsageError(message: "missing value for --session")
            }
            session = arguments[index + 1]
            index += 2
        } else {
            rest.append(token)
            index += 1
        }
    }

    guard let command = rest.first else {
        throw UsageError(message: "missing command")
    }
    let commandArguments = Array(rest.dropFirst())

    switch command {
    case "--help", "-h", "help":
        Client.writeStdout(usageText)
        return 0
    case "start":
        try Client.start(commandArguments)
    case "list":
        return try Client.list(commandArguments)
    case "__daemon":
        try Client.runDaemon(commandArguments)
    default:
        break
    }

    guard let session else {
        throw UsageError(message: "--session is required for \(command)")
    }

    switch command {
    case "stop":
        return try Client.stop(session: session, arguments: commandArguments)
    case "root":
        let args = try Arguments(commandArguments, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "root takes no positional arguments")
        }
        try Client.send(IPCRequest(command: "root", arguments: commandArguments), session: session)
    case "add":
        _ = try Commands.parseAdd(commandArguments)
        try Client.send(IPCRequest(command: "add", arguments: commandArguments), session: session)
    case "status":
        _ = try Commands.parseStatus(commandArguments)
        try Client.send(IPCRequest(command: "status", arguments: commandArguments), session: session)
    case "changes":
        _ = try Commands.parseChanges(commandArguments)
        try Client.send(IPCRequest(command: "changes", arguments: commandArguments), session: session)
    case "diff":
        _ = try Commands.parseDiff(commandArguments)
        try Client.send(IPCRequest(command: "diff", arguments: commandArguments), session: session)
    case "wait":
        _ = try Commands.parseWait(commandArguments)
        try Client.send(IPCRequest(command: "wait", arguments: commandArguments), session: session)
    case "accept":
        _ = try Commands.parseDecision(commandArguments)
        try Client.send(IPCRequest(command: "accept", arguments: commandArguments), session: session)
    case "revert":
        _ = try Commands.parseDecision(commandArguments)
        try Client.send(IPCRequest(command: "revert", arguments: commandArguments), session: session)
    case "history":
        _ = try Commands.parseHistory(commandArguments)
        try Client.send(IPCRequest(command: "history", arguments: commandArguments), session: session)
    case "advance":
        _ = try Commands.parseAdvance(commandArguments)
        try Client.send(IPCRequest(command: "advance", arguments: commandArguments), session: session)
    case "reconcile":
        try Commands.parseNoArguments(commandArguments, command: "reconcile")
        try Client.send(IPCRequest(command: "reconcile", arguments: commandArguments), session: session)
    case "wake":
        try Commands.parseNoArguments(commandArguments, command: "wake")
        try Client.send(IPCRequest(command: "wake", arguments: commandArguments), session: session)
    case "repair":
        _ = try Commands.parseSingleID(commandArguments, command: "repair")
        try Client.send(IPCRequest(command: "repair", arguments: commandArguments), session: session)
    case "recheck":
        _ = try Commands.parseSingleID(commandArguments, command: "recheck")
        try Client.send(IPCRequest(command: "recheck", arguments: commandArguments), session: session)
    case "events":
        _ = try Commands.parseEvents(commandArguments)
        try Client.send(IPCRequest(command: "events", arguments: commandArguments), session: session)
    case "locks":
        _ = try Commands.parseLocks(commandArguments)
        try Client.send(IPCRequest(command: "locks", arguments: commandArguments), session: session)
    case "unlock":
        _ = try Commands.parseSingleID(commandArguments, command: "unlock")
        try Client.send(IPCRequest(command: "unlock", arguments: commandArguments), session: session)
    case "release-all":
        try Commands.parseNoArguments(commandArguments, command: "release-all")
        try Client.send(IPCRequest(command: "release-all", arguments: commandArguments), session: session)
    case "fault":
        _ = try Commands.parseFault(commandArguments)
        try Client.send(IPCRequest(command: "fault", arguments: commandArguments), session: session)
    case "restart":
        try Commands.parseNoArguments(commandArguments, command: "restart")
        try Client.restart(session: session)
    case "wait-daemon-exit":
        return try Client.waitDaemonExit(session: session, arguments: commandArguments)
    default:
        throw UsageError(message: "unknown command: \(command)")
    }
}

signal(SIGPIPE, SIG_IGN)

do {
    exit(try run(CommandLine.arguments))
} catch let error as UsageError {
    Client.writeStderr("gatefs-lab: \(error.message)\n")
    Client.writeStderr(usageText + "\n")
    exit(2)
} catch let error as GateFSError {
    Client.writeStderr("gatefs-lab: \(error.code): \(error.message)\n")
    exit(error.exitCode)
} catch {
    Client.writeStderr("gatefs-lab: \(error)\n")
    exit(6)
}
