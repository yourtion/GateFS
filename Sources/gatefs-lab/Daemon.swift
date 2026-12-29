import Foundation
import Darwin
import GateFSContracts
import GateFSIPC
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

/// Persists the manual clock across daemon restarts so a restarted session keeps the time the test driver
/// already advanced. Stored next to the state database under the session directory.
enum ManualClockFile {
    static let initial: TimeInterval = 1_700_000_000
    static let fileName = "manual-clock"

    static func path(_ sessionDirectory: String) -> String {
        sessionDirectory + "/" + fileName
    }

    static func load(sessionDirectory: String) -> Date {
        guard let data = FileManager.default.contents(atPath: path(sessionDirectory)),
              let text = String(data: data, encoding: .utf8),
              let seconds = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            return Date(timeIntervalSince1970: initial)
        }
        return Date(timeIntervalSince1970: seconds)
    }

    static func save(_ date: Date, sessionDirectory: String) {
        let text = String(date.timeIntervalSince1970)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path(sessionDirectory)), options: [])
    }

    static func recordAdvance(_ seconds: Int, sessionDirectory: String) {
        let current = load(sessionDirectory: sessionDirectory)
        save(current.addingTimeInterval(TimeInterval(seconds)), sessionDirectory: sessionDirectory)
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
                clock = ManualClock(start: ManualClockFile.load(sessionDirectory: sessionDirectory))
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
            try await server.start(
                handler: { request, _ in
                    let output = try await Commands.handle(request, engine: engine)
                    if request.command == "add" {
                        try await engine.startWatching()
                    }
                    await watchdog.touch()
                    return output
                },
                admit: nil
            )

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
