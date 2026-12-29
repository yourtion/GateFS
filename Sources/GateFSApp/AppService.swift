import Darwin
import Foundation
import GateFSContracts
import GateFSEngine
import GateFSIPC

private struct EndpointInfo: Codable, Sendable {
    let socketPath: String
    let pid: Int32
    let schemaVersion: Int
}

/// One target passed on the --headless command line.
struct RuleSpec: Sendable {
    let path: String
    let kind: TargetKind
    let policy: Policy
}

/// Owns the engine, the read-only IPC server and the endpoint file. Used by --headless and by the menu bar app.
final class AppService: Sendable {
    let stateDirectory: String
    let engine: ProtectionActor
    let trustedCLI: TrustedCLI?
    private let server: UnixSocketServer
    private let endpointPath: String

    private init(
        stateDirectory: String,
        engine: ProtectionActor,
        trustedCLI: TrustedCLI?,
        server: UnixSocketServer,
        endpointPath: String
    ) {
        self.stateDirectory = stateDirectory
        self.engine = engine
        self.trustedCLI = trustedCLI
        self.server = server
        self.endpointPath = endpointPath
    }

    /// Resolves the state directory (expands ~, realpath), locks it, opens the engine, registers `rules`, starts watching,
    /// starts the server with the cdhash allow-list and writes endpoint.json (0600). On any failure everything started
    /// so far is undone and the error propagates.
    static func start(stateDirectory: String, rules: [RuleSpec]) async throws -> AppService {
        let directory = try resolveStateDirectory(stateDirectory)
        let engine = try await ProtectionActor.open(stateDirectory: directory, clock: SystemClock())
        let socketPath = directory + "/ipc.sock"
        let endpointPath = directory + "/endpoint.json"
        let server = UnixSocketServer(path: socketPath)
        var watchingStarted = false
        var serverStarted = false
        var endpointWritten = false
        do {
            for rule in rules {
                // Resolve symlinked ancestors (for example /tmp -> /private/tmp) the way the engine's
                // preflight expects; a missing path is left as-is so register reports the real error.
                let rulePath = realPath(rule.path) ?? rule.path
                _ = try await engine.register(path: rulePath, kind: rule.kind, policy: rule.policy)
            }
            try await engine.startWatching()
            watchingStarted = true

            let trusted = TrustedCLI.locate()
            if trusted == nil {
                writeStderr("gatefs-app: warning: no signed gatefs binary found; CLI requests will be rejected\n")
            }
            let admit: IPCAdmit = { token in
                guard let trusted, let token else { return false }
                guard let signature = PeerIdentity.signature(of: token) else { return false }
                return signature.cdHash == trusted.cdHash
            }
            let handler: IPCHandler = { request, _ in
                try await ReadOnlyCommands.handle(request, engine: engine)
            }
            try await server.start(handler: handler, admit: admit)
            serverStarted = true

            try writeEndpoint(endpointPath, socketPath: socketPath)
            endpointWritten = true

            return AppService(
                stateDirectory: directory,
                engine: engine,
                trustedCLI: trusted,
                server: server,
                endpointPath: endpointPath
            )
        } catch {
            if endpointWritten {
                _ = endpointPath.withCString { unlink($0) }
            }
            if serverStarted {
                await server.stop()
            }
            if watchingStarted {
                await engine.stopWatching()
            }
            throw error
        }
    }

    /// Stops watching, stops the server and removes endpoint.json. Does not release locks (PRD 4.1).
    func shutdown() async {
        await engine.stopWatching()
        await server.stop()
        _ = endpointPath.withCString { unlink($0) }
    }

    /// Best-effort synchronous part of shutdown, for process exit paths that cannot await.
    func shutdownForExit() {
        _ = endpointPath.withCString { unlink($0) }
        let engine = self.engine
        let server = self.server
        Task.detached {
            await engine.stopWatching()
            await server.stop()
        }
    }

    /// ~/Library/Application Support/GateFS, realpath'd when it exists.
    static func defaultStateDirectory() -> String {
        let expanded = ("~/Library/Application Support/GateFS" as NSString).expandingTildeInPath
        return realPath(expanded) ?? expanded
    }

    /// Expands ~, creates the directory (0700) when missing and returns the realpath.
    static func resolveStateDirectory(_ raw: String) throws -> String {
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
                throw GateFSError.storageFailure("cannot create state directory \(expanded): \(error)")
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

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
