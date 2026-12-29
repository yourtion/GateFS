import Foundation
import Testing
@testable import GateFSCore
@testable import GateFSContracts

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private func waitUntilParked(_ clock: ManualClock, expected: Int) async {
    var spins = 0
    while await clock.parkedSleepers != expected && spins < 10_000 {
        await Task.yield()
        spins += 1
    }
}

@Test func sleepAtOrBeforeNowReturnsImmediately() async throws {
    let clock = ManualClock(start: t0)
    try await clock.sleep(until: t0.addingTimeInterval(-1))
    try await clock.sleep(until: t0)
    #expect(await clock.parkedSleepers == 0)
}

@Test func advanceResumesSleepersOnceDeadlinePasses() async throws {
    let clock = ManualClock(start: t0)
    let deadline = t0.addingTimeInterval(10)
    let task = Task {
        try await clock.sleep(until: deadline)
        return true
    }

    await waitUntilParked(clock, expected: 1)
    #expect(await clock.parkedSleepers == 1)

    await clock.advance(bySeconds: 5)
    #expect(await clock.parkedSleepers == 1)

    await clock.advance(bySeconds: 5)
    #expect(await clock.parkedSleepers == 0)
    #expect(try await task.value)
}

@Test func advanceToNeverMovesBackwards() async {
    let clock = ManualClock(start: t0)

    await clock.advance(to: t0.addingTimeInterval(-100))
    #expect(await clock.now() == t0)

    await clock.advance(to: t0.addingTimeInterval(50))
    #expect(await clock.now() == t0.addingTimeInterval(50))

    await clock.advance(bySeconds: 0)
    await clock.advance(bySeconds: -5)
    #expect(await clock.now() == t0.addingTimeInterval(50))
}

@Test func cancelledSleepThrowsCancellationError() async throws {
    let clock = ManualClock(start: t0)
    let task = Task {
        try await clock.sleep(until: t0.addingTimeInterval(100))
    }

    await waitUntilParked(clock, expected: 1)
    #expect(await clock.parkedSleepers == 1)

    task.cancel()
    await #expect(throws: CancellationError.self) {
        try await task.value
    }
    #expect(await clock.parkedSleepers == 0)
}
