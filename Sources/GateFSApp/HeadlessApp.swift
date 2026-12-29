import Foundation
import Darwin
import GateFSContracts
import GateFSIPC
import GateFSEngine

private struct EndpointInfo: Codable, Sendable {
    let socketPath: String
    let pid: Int32
    let schemaVersion: Int
}

/// Headless read-only service: opens the engine, serves the read-only IPC socket to the
/// signed `gatefs` CLI, and exits on SIGTERM/SIGINT without releasing the state lock.
enum HeadlessApp {
    /// Never returns on success (dispatchMain). Returns an exit code on failure.
    static func run(stateDirectory: String, rules: [(path: String, kind: TargetKind, policy: Policy)]) -> Never {
        Darwin.signal(SIGPIPE, SIG_IGN)
        Task.detached {
            await serve(stateDirectory: stateDirectory, rules: rules)
        }
        dispatchMain()
    }

    private static func serve(
        stateDirectory: String,
        rules: [(path: String, kind: TargetKind, policy: Policy)]
    ) async -> Never {
        let directory = resolveStateDirectory(stateDirectory)

        let engine: ProtectionActor
        do {
            engine = try await ProtectionActor.open(stateDirectory: directory, clock: SystemClock())
        } catch {
            failOpen(error, directory: directory)
        }

        for rule in rules {
            // Resolve symlinked ancestors (for example /tmp -> /private/tmp) the way the engine's
            // preflight expects; a missing path is left as-is so register reports the real error.
            let rulePath = realPath(rule.path) ?? rule.path
            do {
                _ = try await engine.register(path: rulePath, kind: rule.kind, policy: rule.policy)
            } catch {
                fail(error, exitCode: 6)
            }
        }

        do {
            try await engine.startWatching()
        } catch {
            fail(error, exitCode: 6)
        }

        let trusted = TrustedCLI.locate()
        if trusted == nil {
            writeStderr("gatefs-app: warning: no signed gatefs binary found; CLI requests will be rejected\n")
        }
        let admit: IPCAdmit = { token in
            guard let trusted, let token else { return false }
            guard let signature = PeerIdentity.signature(of: token) else { return false }
            return signature.cdHash == trusted.cdHash
        }

        let socketPath = directory + "/ipc.sock"
        let server = UnixSocketServer(path: socketPath)
        let handler: IPCHandler = { request, _ in
            try await ReadOnlyCommands.handle(request, engine: engine)
        }
        do {
            try await server.start(handler: handler, admit: admit)
        } catch {
            fail(error, exitCode: 6)
        }

        let endpointPath = directory + "/endpoint.json"
        do {
            try writeEndpoint(endpointPath, socketPath: socketPath)
        } catch {
            fail(error, exitCode: 6)
        }

        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global())
            source.setEventHandler {
                Task {
                    await engine.stopWatching()
                    _ = endpointPath.withCString { unlink($0) }
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }

        while true {
            try? await Task.sleep(for: .seconds(3600))
            _ = server
            _ = engine
            _ = signalSources.count
        }
    }

    // MARK: - Helpers

    private static func resolveStateDirectory(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        if !FileManager.default.fileExists(atPath: expanded) {
            do {
                try FileManager.default.createDirectory(
                    atPath: expanded,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                _ = chmod(expanded, 0o700)
            } catch {
                writeStderr("gatefs-app: storage-failure: cannot create state directory \(expanded): \(error)\n")
                exit(6)
            }
        }
        return realPath(expanded) ?? expanded
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func writeEndpoint(_ endpointPath: String, socketPath: String) throws {
        let data: Data
        do {
            data = try JSONCodec.encoder.encode(
                EndpointInfo(socketPath: socketPath, pid: getpid(), schemaVersion: 1)
            )
        } catch {
            throw GateFSError.ioFailure("failed to encode endpoint: \(error)")
        }
        let tmpPath = endpointPath + ".tmp.\(getpid())"
        let fd = tmpPath.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600) }
        guard fd >= 0 else {
            throw GateFSError.ioFailure("open \(tmpPath) failed: \(String(cString: strerror(errno)))")
        }
        do {
            _ = fchmod(fd, 0o600)
            try Framing.writeAll(fd, data)
        } catch {
            _ = close(fd)
            _ = tmpPath.withCString { unlink($0) }
            throw error
        }
        _ = close(fd)
        guard rename(tmpPath, endpointPath) == 0 else {
            let message = String(cString: strerror(errno))
            _ = tmpPath.withCString { unlink($0) }
            throw GateFSError.ioFailure("rename \(endpointPath) failed: \(message)")
        }
    }

    private static func failOpen(_ error: Error, directory: String) -> Never {
        if let gateError = error as? GateFSError {
            if gateError.code == "service-unavailable", gateError.message.contains("another GateFS instance") {
                writeStderr("gatefs-app: service-unavailable: another GateFS instance holds \(directory)\n")
            } else {
                writeStderr("gatefs-app: \(gateError.code): \(gateError.message)\n")
            }
            exit(gateError.exitCode)
        }
        writeStderr("gatefs-app: \(error)\n")
        exit(6)
    }

    private static func fail(_ error: Error, exitCode: Int32) -> Never {
        if let gateError = error as? GateFSError {
            writeStderr("gatefs-app: \(gateError.code): \(gateError.message)\n")
        } else {
            writeStderr("gatefs-app: \(error)\n")
        }
        exit(exitCode)
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
