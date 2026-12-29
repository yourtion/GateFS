import Foundation
import Synchronization
import Testing
import GateFSContracts
import GateFSLocal

@Test func writeInsideWatchedDirectoryProducesSignal() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("watched")

    let (signals, watcher) = try FSEventWatcher.watch(paths: [dir.path("watched")])
    defer { watcher.cancel() }

    let received = Mutex<[FSEventSignal]>([])
    let consumer = Task {
        for await signal in signals {
            received.withLock { $0.append(signal) }
        }
    }
    defer { consumer.cancel() }

    try dir.write("watched/new.txt", "hello")

    let clock = ContinuousClock()
    let end = clock.now + .seconds(5)
    while clock.now < end {
        if received.withLock({ !$0.isEmpty }) { break }
        try await Task.sleep(for: .milliseconds(20))
    }

    let first = try #require(received.withLock { $0.first })
    #expect(first.requiresFullRescan == false)
    #expect(first.eventID > 0)
    #expect(first.paths.contains { $0.hasPrefix(dir.path("watched")) })
}

@Test func cancelFinishesStream() async throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let (signals, watcher) = try FSEventWatcher.watch(paths: [dir.path])
    let finished = Mutex(false)
    let consumer = Task {
        for await _ in signals {}
        finished.withLock { $0 = true }
    }

    watcher.cancel()

    let clock = ContinuousClock()
    let end = clock.now + .seconds(2)
    while clock.now < end {
        if finished.withLock({ $0 }) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    await consumer.value
    #expect(finished.withLock { $0 })
}

@Test func emptyPathsThrowInvalidArgument() throws {
    do {
        _ = try FSEventWatcher.watch(paths: [])
        Issue.record("expected invalidArgument for empty paths")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message == "no paths to watch")
    }
}

@Test func signalForRootChangeRequiresFullRescan() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("watched")

    let (signals, watcher) = try FSEventWatcher.watch(paths: [dir.path("watched")])
    defer { watcher.cancel() }

    let received = Mutex<[FSEventSignal]>([])
    let consumer = Task {
        for await signal in signals {
            received.withLock { $0.append(signal) }
        }
    }
    defer { consumer.cancel() }

    try FileManager.default.moveItem(atPath: dir.path("watched"), toPath: dir.path("watched-renamed"))

    let clock = ContinuousClock()
    let end = clock.now + .seconds(5)
    while clock.now < end {
        if received.withLock({ $0.contains { $0.rootChanged } }) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(received.withLock { $0.contains { $0.rootChanged } })
}
