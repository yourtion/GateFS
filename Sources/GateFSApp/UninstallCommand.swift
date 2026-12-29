import Darwin
import Foundation
import ServiceManagement
import GateFSContracts
import GateFSEngine
import GateFSIPC
import GateFSLocal

/// `--uninstall [--state-dir <dir>]`: releases every lock GateFS applied, unregisters the login item,
/// and reports what it did. Never touches flags GateFS did not set and never removes the state
/// directory itself — `Scripts/uninstall.sh` does that only after this command exits 0.
func runUninstall(_ arguments: [String]) -> Never {
    var rawStateDirectory: String?
    var index = 0
    while index < arguments.count {
        let token = arguments[index]
        switch token {
        case "--state-dir":
            guard index + 1 < arguments.count else {
                uninstallFailUsage("missing value for --state-dir")
            }
            rawStateDirectory = arguments[index + 1]
            index += 2
        default:
            uninstallFailUsage("unknown option: \(token)")
        }
    }

    let raw = rawStateDirectory ?? AppService.defaultStateDirectory()
    let directory: String
    do {
        directory = try AppService.resolveStateDirectory(raw)
    } catch let error as GateFSError {
        writeStderr("gatefs-app: \(error.code): \(error.message)\n")
        exit(error.exitCode)
    } catch {
        writeStderr("gatefs-app: storage-failure: \(error)\n")
        exit(6)
    }

    Darwin.signal(SIGPIPE, SIG_IGN)
    Task.detached {
        await performUninstall(directory: directory)
    }
    dispatchMain()
}

private func performUninstall(directory: String) async -> Never {
    let actor: ProtectionActor
    do {
        actor = try await ProtectionActor.open(stateDirectory: directory, clock: SystemClock())
    } catch let error as GateFSError {
        writeStderr("gatefs-app: \(error.code): \(error.message)\n")
        // A leftover endpoint.json after a crash is not a running instance: the state-directory
        // flock is what decides. Only mention it when the flock really was held.
        if error.code == "service-unavailable",
           FileManager.default.fileExists(atPath: directory + "/endpoint.json")
        {
            writeStderr("gatefs-app: endpoint.json is present; quit GateFS and run this again.\n")
        }
        exit(error.exitCode)
    } catch {
        writeStderr("gatefs-app: \(error)\n")
        exit(6)
    }

    let outcomes: [UUID: LockReleaseOutcome]
    do {
        outcomes = try await actor.releaseAllLocks()
    } catch let error as GateFSError {
        writeStderr("gatefs-app: io-failure: \(error.message)\n")
        writeStderr(
            "Some locks could not be released. Nothing was removed; the lock records stay in \(directory).\n"
        )
        exit(6)
    } catch {
        writeStderr("gatefs-app: io-failure: \(error)\n")
        writeStderr(
            "Some locks could not be released. Nothing was removed; the lock records stay in \(directory).\n"
        )
        exit(6)
    }

    var loginItemLine = "login-item: unavailable (not running inside GateFS.app)"
    var loginItemFailed = false
    if Bundle.main.bundleIdentifier != nil {
        if SMAppService.mainApp.status == .enabled {
            do {
                try await SMAppService.mainApp.unregister()
                loginItemLine = "login-item: unregistered"
            } catch {
                loginItemLine = "login-item: unregister failed: \(error.localizedDescription)"
                loginItemFailed = true
            }
        } else {
            loginItemLine = "login-item: not-enabled"
        }
    }

    // Sort rule ids so the output is deterministic regardless of dictionary iteration order.
    let sortedIDs = outcomes.keys.sorted { $0.uuidString < $1.uuidString }
    var releasedCount = 0
    var skipped: [LockEntry] = []
    for id in sortedIDs {
        guard let outcome = outcomes[id] else { continue }
        releasedCount += outcome.released.count
        skipped.append(contentsOf: outcome.skipped)
    }
    skipped.sort { $0.path < $1.path }

    var lines: [String] = [
        "state-dir: \(directory)",
        "block-rules: \(outcomes.count)",
        "released: \(releasedCount)",
        "skipped: \(skipped.count)",
    ]
    for entry in skipped {
        lines.append("  skipped \(entry.relativePath) (identity \(entry.identity)): not touched")
    }
    lines.append(loginItemLine)
    for entry in skipped {
        lines.append(
            "Skipped items were locked by someone other than GateFS, or the object changed; check them individually with: ls -lO \(entry.path)"
        )
    }
    writeStdout(lines.joined(separator: "\n") + "\n")

    if loginItemFailed {
        writeStderr(
            "gatefs-app: io-failure: the login item could not be unregistered; locks were released\n"
        )
        exit(6)
    }
    exit(0)
}

private func uninstallFailUsage(_ message: String) -> Never {
    writeStderr("gatefs-app: invalid-argument: \(message)\n")
    exit(2)
}

private func writeStdout(_ text: String) {
    FileHandle.standardOutput.write(Data(text.utf8))
}

private func writeStderr(_ text: String) {
    FileHandle.standardError.write(Data(text.utf8))
}
