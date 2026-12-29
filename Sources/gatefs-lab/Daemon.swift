import Foundation
import Darwin
import GateFSContracts
import GateFSCore
import GateFSEngine

/// Records the last time the daemon handled a request.
private actor IdleWatchdog {
    private var lastActivity: Date

    init() {
        self.lastActivity = Date()
    }

    func touch() {
        lastActivity = Date()
    }

    func idleSeconds() -> TimeInterval {
        Date().timeIntervalSince(lastActivity)
    }
}

/// The long-lived lab daemon that owns the ProtectionActor and serves the Unix socket.
enum Daemon {
    /// Runs the daemon in the current process; never returns.
    static func run(sessionDirectory: String, clockMode: String, idleTimeout: TimeInterval) -> Never {
        _ = setsid()
        signal(SIGPIPE, SIG_IGN)
        setenv("GATEFS_LAB_SESSION_DIR", sessionDirectory, 1)

        if getenv("GATEFS_LAB_FOREGROUND") == nil {
            let logPath = SessionLayout.log(sessionDirectory)
            _ = freopen(logPath, "a", stdout)
            _ = freopen(logPath, "a", stderr)
        }

        let signalSources = installSignalSources()
        Task.detached {
            await runEngine(sessionDirectory: sessionDirectory, clockMode: clockMode, idleTimeout: idleTimeout)
        }
        withExtendedLifetime(signalSources) {
            dispatchMain()
        }
    }

    private static func installSignalSources() -> [DispatchSourceSignal] {
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global())
            source.setEventHandler {
                exit(0)
            }
            source.resume()
            sources.append(source)
        }
        return sources
    }

    private static func runEngine(sessionDirectory: String, clockMode: String, idleTimeout: TimeInterval) async {
        do {
            let clock: any EngineClock
            if clockMode == "manual" {
                clock = ManualClock(start: Date(timeIntervalSince1970: 1_700_000_000))
            } else {
                clock = SystemClock()
            }
            let engine = try await ProtectionActor.open(stateDirectory: SessionLayout.state(sessionDirectory), clock: clock)
            // A fresh session has no rule roots yet and `startWatching()` rejects an empty path set; the first
            // successful `add` below arms the watcher instead.
            if !(try await engine.status().rules.isEmpty) {
                try await engine.startWatching()
            }
            let server = UnixSocketServer(path: SessionLayout.socket(sessionDirectory))
            let watchdog = IdleWatchdog()
            try await server.start { request in
                let output = try await Commands.handle(request, engine: engine)
                if request.command == "add" {
                    try await engine.startWatching()
                }
                await watchdog.touch()
                return output
            }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { break }
                if await watchdog.idleSeconds() > idleTimeout {
                    await server.stop()
                    exit(0)
                }
            }
        } catch {
            let message: String
            if let gateError = error as? GateFSError {
                message = "\(gateError.code): \(gateError.message)"
            } else {
                message = "\(error)"
            }
            FileHandle.standardError.write(Data("gatefs-lab daemon: \(message)\n".utf8))
            exit(6)
        }
    }
}
