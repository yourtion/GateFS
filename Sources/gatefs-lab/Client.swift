import Foundation
import Darwin
import GateFSContracts
import GateFSIPC

/// Short-lived CLI side of gatefs-lab: sends requests to the daemon and manages session lifecycle.
enum Client {
    /// Sends one request over the session socket and prints the result; exits the process.
    static func run(_ request: IPCRequest, sessionDirectory: String) -> Never {
        do {
            let response = try UnixSocketClient.send(request, to: SessionLayout.socket(sessionDirectory))
            if response.ok {
                writeStdout(response.output ?? "")
                exit(0)
            }
            let error = response.error
            writeStderr("gatefs-lab: \(error?.code ?? "internal-error"): \(error?.message ?? "empty error response")\n")
            exit(error?.exitCode ?? 6)
        } catch let error as IPCClientError {
            switch error {
            case .notRunning:
                writeStderr("gatefs-lab: service-unavailable: lab session is not running\n")
                exit(3)
            case .unauthorized, .timedOut, .malformed:
                writeStderr("gatefs-lab: io-failure: \(error)\n")
                exit(6)
            }
        } catch let error as GateFSError {
            writeStderr("gatefs-lab: \(error.code): \(error.message)\n")
            exit(error.exitCode)
        } catch {
            writeStderr("gatefs-lab: \(error)\n")
            exit(6)
        }
    }

    /// Resolves the session metadata and forwards one command to its daemon.
    static func send(_ request: IPCRequest, session token: String) throws -> Never {
        let metadata = try SessionStore.load(token)
        run(request, sessionDirectory: metadata.sessionDirectory)
    }

    /// Starts a new session and prints its token.
    static func start(_ raw: [String]) throws -> Never {
        let args = try Arguments(raw, flagNames: ["--foreground", "--keep"])
        guard args.positional.isEmpty else {
            throw UsageError(message: "start takes no positional arguments")
        }
        let mode = args.string("--clock") ?? "manual"
        guard mode == "manual" || mode == "real" else {
            throw UsageError(message: "invalid --clock: \(mode)")
        }
        let keep = args.bool("--keep")
        let foreground = args.bool("--foreground")

        _ = SessionStore.purgeDead()

        var token = ""
        var sessionDirectory = ""
        var allocated = false
        for _ in 0..<5 {
            let candidate = SessionLayout.makeToken()
            if FileManager.default.fileExists(atPath: "/tmp/gatefs-lab-\(candidate)") { continue }
            sessionDirectory = try SessionLayout.make(token: candidate)
            token = candidate
            allocated = true
            break
        }
        guard allocated else {
            throw GateFSError.ioFailure("could not allocate a session directory")
        }

        let createdAt = Date()
        let initial = SessionMetadata(
            token: token,
            sessionDirectory: sessionDirectory,
            pid: foreground ? getpid() : 0,
            clock: mode,
            keep: keep,
            createdAt: createdAt
        )
        try SessionStore.save(initial)

        if foreground {
            setenv("GATEFS_LAB_FOREGROUND", "1", 1)
            writeStdout(token)
            Daemon.run(sessionDirectory: sessionDirectory, clockMode: mode, idleTimeout: 3600)
        }

        let logPath = SessionLayout.log(sessionDirectory)
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let logHandle = FileHandle(forWritingAtPath: logPath) else {
            cleanup(directory: sessionDirectory, token: token)
            throw GateFSError.ioFailure("could not open daemon log at \(logPath)")
        }

        let process = Process()
        process.executableURL = executableURL()
        process.arguments = [
            "__daemon",
            "--session-dir", sessionDirectory,
            "--clock", mode,
            "--idle-timeout", "3600",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle
        do {
            try process.run()
        } catch {
            try? logHandle.close()
            cleanup(directory: sessionDirectory, token: token)
            throw GateFSError.ioFailure("failed to launch lab daemon: \(error)")
        }
        try? logHandle.close()

        let launched = SessionMetadata(
            token: token,
            sessionDirectory: sessionDirectory,
            pid: process.processIdentifier,
            clock: mode,
            keep: keep,
            createdAt: createdAt
        )
        do {
            try SessionStore.save(launched)
        } catch {
            _ = kill(process.processIdentifier, SIGTERM)
            _ = waitUntilDead(pid: process.processIdentifier, timeout: 2)
            cleanup(directory: sessionDirectory, token: token)
            throw error
        }

        let socketPath = SessionLayout.socket(sessionDirectory)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let response = try? UnixSocketClient.send(
                IPCRequest(command: "root", arguments: []),
                to: socketPath,
                timeout: 1
            ), response.ok {
                writeStdout(token)
                exit(0)
            }
            if !process.isRunning { break }
            usleep(100_000)
        }

        if process.isRunning {
            _ = kill(process.processIdentifier, SIGTERM)
            if !waitUntilDead(pid: process.processIdentifier, timeout: 2) {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        cleanup(directory: sessionDirectory, token: token)
        throw GateFSError.serviceUnavailable("lab daemon failed to start; see \(logPath)")
    }

    /// Stops a session daemon and cleans up its directory and metadata unless kept.
    static func stop(session token: String, arguments raw: [String]) throws -> Int32 {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "stop takes no positional arguments")
        }
        let metadata = try SessionStore.load(token)

        _ = try? UnixSocketClient.send(
            IPCRequest(command: "stop", arguments: []),
            to: SessionLayout.socket(metadata.sessionDirectory),
            timeout: 2
        )

        if metadata.pid > 0 {
            if !waitUntilDead(pid: metadata.pid, timeout: 5) {
                _ = kill(metadata.pid, SIGTERM)
                if !waitUntilDead(pid: metadata.pid, timeout: 2) {
                    _ = kill(metadata.pid, SIGKILL)
                }
            }
        }

        if !metadata.keep {
            try SessionLayout.remove(metadata.sessionDirectory, token: metadata.token)
        }
        SessionStore.delete(metadata.token)
        writeStdout("stopped")
        return 0
    }

    /// Restarts a session's daemon in place: asks the old process to exit (when still alive), spawns a fresh
    /// `__daemon` with the same session directory and clock, updates the metadata pid and waits for the socket.
    static func restart(session token: String) throws -> Never {
        let metadata = try SessionStore.load(token)
        let socketPath = SessionLayout.socket(metadata.sessionDirectory)

        if metadata.pid > 0 && isAlive(metadata.pid) {
            _ = try? UnixSocketClient.send(
                IPCRequest(command: "restart", arguments: []),
                to: socketPath,
                timeout: 2
            )
            if !waitUntilDead(pid: metadata.pid, timeout: 5) {
                _ = kill(metadata.pid, SIGTERM)
                if !waitUntilDead(pid: metadata.pid, timeout: 2) {
                    _ = kill(metadata.pid, SIGKILL)
                    _ = waitUntilDead(pid: metadata.pid, timeout: 1)
                }
            }
        }

        let logPath = SessionLayout.log(metadata.sessionDirectory)
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let logHandle = FileHandle(forWritingAtPath: logPath) else {
            throw GateFSError.ioFailure("could not open daemon log at \(logPath)")
        }

        let process = Process()
        process.executableURL = executableURL()
        process.arguments = [
            "__daemon",
            "--session-dir", metadata.sessionDirectory,
            "--clock", metadata.clock,
            "--idle-timeout", "3600",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle
        do {
            try process.run()
        } catch {
            try? logHandle.close()
            throw GateFSError.ioFailure("failed to launch lab daemon: \(error)")
        }
        try? logHandle.close()

        let restarted = SessionMetadata(
            token: metadata.token,
            sessionDirectory: metadata.sessionDirectory,
            pid: process.processIdentifier,
            clock: metadata.clock,
            keep: metadata.keep,
            createdAt: metadata.createdAt
        )
        try SessionStore.save(restarted)

        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let response = try? UnixSocketClient.send(
                IPCRequest(command: "root", arguments: []),
                to: socketPath,
                timeout: 1
            ), response.ok {
                writeStdout("restarted")
                exit(0)
            }
            if !isAlive(process.processIdentifier) { break }
            usleep(100_000)
        }

        if isAlive(process.processIdentifier) {
            _ = kill(process.processIdentifier, SIGTERM)
            if !waitUntilDead(pid: process.processIdentifier, timeout: 2) {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        throw GateFSError.serviceUnavailable("lab daemon failed to restart; see \(logPath)")
    }

    /// Waits until the session daemon process is gone. Times out with GateFSError.timedOut (exit 7).
    static func waitDaemonExit(session token: String, arguments raw: [String]) throws -> Int32 {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "wait-daemon-exit takes no positional arguments")
        }
        let timeout = try args.int("--timeout") ?? 10
        guard timeout >= 0 else {
            throw UsageError(message: "--timeout must not be negative")
        }
        let metadata = try SessionStore.load(token)
        if metadata.pid > 0 && !waitUntilDead(pid: metadata.pid, timeout: TimeInterval(timeout)) {
            throw GateFSError.timedOut("daemon did not exit within \(timeout)s")
        }
        writeStdout("exited")
        return 0
    }

    /// Prints one line per known session.
    static func list(_ raw: [String]) throws -> Int32 {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "list takes no positional arguments")
        }
        for metadata in SessionStore.list() {
            writeStdout("\(metadata.token) \(metadata.sessionDirectory) \(metadata.pid) \(metadata.clock)")
        }
        return 0
    }

    /// Internal daemon entrypoint used by `start` to spawn the background process.
    static func runDaemon(_ raw: [String]) throws -> Never {
        let args = try Arguments(raw, flagNames: [])
        guard args.positional.isEmpty else {
            throw UsageError(message: "__daemon takes no positional arguments")
        }
        guard let directory = args.string("--session-dir"), !directory.isEmpty else {
            throw UsageError(message: "missing --session-dir")
        }
        let mode = args.string("--clock") ?? "manual"
        guard mode == "manual" || mode == "real" else {
            throw UsageError(message: "invalid --clock: \(mode)")
        }
        let idle = try args.int("--idle-timeout") ?? 3600
        Daemon.run(sessionDirectory: directory, clockMode: mode, idleTimeout: TimeInterval(idle))
    }

    // MARK: - Output

    static func writeStdout(_ text: String) {
        if text.isEmpty { return }
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    // MARK: - Helpers

    private static func executableURL() -> URL {
        let arg0 = CommandLine.arguments[0]
        if arg0.hasPrefix("/") {
            return URL(fileURLWithPath: arg0)
        }
        if let bundled = Bundle.main.executableURL {
            return bundled
        }
        return URL(fileURLWithPath: arg0)
    }

    private static func cleanup(directory: String, token: String) {
        try? SessionLayout.remove(directory, token: token)
        SessionStore.delete(token)
    }

    private static func isAlive(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func waitUntilDead(pid: Int32, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isAlive(pid) { return true }
            usleep(50_000)
        }
        return !isAlive(pid)
    }
}
