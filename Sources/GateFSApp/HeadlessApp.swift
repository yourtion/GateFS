import Darwin
import Foundation
import GateFSContracts
import GateFSIPC
import GateFSEngine

/// Headless read-only service: runs `AppService` without the UI, serves the read-only IPC socket to the
/// signed `gatefs` CLI, and exits on SIGTERM/SIGINT without releasing the state lock.
enum HeadlessApp {
    /// Never returns on success (dispatchMain). Returns an exit code on failure.
    static func run(stateDirectory: String, rules: [RuleSpec]) -> Never {
        Darwin.signal(SIGPIPE, SIG_IGN)
        Task.detached {
            await serve(stateDirectory: stateDirectory, rules: rules)
        }
        dispatchMain()
    }

    private static func serve(stateDirectory: String, rules: [RuleSpec]) async -> Never {
        let service: AppService
        do {
            service = try await AppService.start(stateDirectory: stateDirectory, rules: rules)
        } catch {
            let directory = (try? AppService.resolveStateDirectory(stateDirectory)) ?? stateDirectory
            failOpen(error, directory: directory)
        }

        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global())
            source.setEventHandler {
                Task {
                    await service.shutdown()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }

        while true {
            try? await Task.sleep(for: .seconds(3600))
            _ = service
            _ = signalSources.count
        }
    }

    // MARK: - Helpers

    private static func failOpen(_ error: Error, directory: String) -> Never {
        if let gateError = error as? GateFSError {
            if gateError.code == "service-unavailable", gateError.message.contains("another GateFS instance") {
                writeStderr("gatefs-app: service-unavailable: another GateFS instance holds \(directory)\n")
            } else {
                writeStderr("gatefs-app: \(gateError.code): \(gateError.message)\n")
            }
            // Lock conflicts keep exit 3; every other startup failure exits 6 like the old headless path.
            exit(gateError.exitCode == 3 ? 3 : 6)
        }
        writeStderr("gatefs-app: \(error)\n")
        exit(6)
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
