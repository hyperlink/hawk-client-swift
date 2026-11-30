import XCTest
@testable import HawkClient

/// `heartbeatTimer` must only be touched on the main thread. `ConnectionManager.handleSuspend`
/// calls `pauseHeartbeat()` from a Swift concurrency pool thread while Starscream callbacks
/// (`startTimer()`) run on main; touching the timer off-main is a use-after-free.
final class HeartbeatTimerThreadingTests: XCTestCase {
    private func makeClient() throws -> HawkClient {
        let config = try HawkClientConfiguration(
            heartbeatTimeout: 30,
            connectionTimeout: 10,
            minBackoffDelay: 120,
            maxBackoffDelay: 300,
            enableTelemetry: false
        )
        return HawkClient(token: "t", host: "test.invalid", configuration: config)
    }

    /// Records the thread each `clearTimerIfExist` ran on. Lock guards the array.
    private final class ThreadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Bool] = []
        func add(_ v: Bool) { lock.lock(); values.append(v); lock.unlock() }
        var all: [Bool] { lock.lock(); defer { lock.unlock() }; return values }
    }

    func testPauseHeartbeatFromBackgroundClearsTimerOnMainThread() async throws {
        let client = try makeClient()
        let log = ThreadLog()
        let cleared = expectation(description: "clearTimerIfExist ran")
        client._timerClearObserver = { isMain in log.add(isMain); cleared.fulfill() }

        await Task.detached { client.pauseHeartbeat() }.value
        await fulfillment(of: [cleared], timeout: 5)

        XCTAssertEqual(log.all, [true], "clearTimerIfExist must run on the main thread")
    }

    func testCloseStaleConnectionFromBackgroundClearsTimerOnMainThread() async throws {
        let client = try makeClient()
        let log = ThreadLog()
        let cleared = expectation(description: "clearTimerIfExist ran")
        client._timerClearObserver = { isMain in log.add(isMain); cleared.fulfill() }

        await Task.detached { client.closeStaleConnection() }.value
        await fulfillment(of: [cleared], timeout: 5)

        XCTAssertEqual(log.all, [true], "clearTimerIfExist must run on the main thread")
    }

    /// Regression guard: main-thread `startTimer()` against background `pauseHeartbeat()`.
    /// On the unfixed code this is a use-after-free that crashes (CFRetain trap / SIGSEGV) in some
    /// runs and is reported as a data race under `swift test --sanitize=thread`. It asserts that no
    /// timer clear ran off the main thread, which fails deterministically if the hop is removed.
    @MainActor
    func testStartTimerOnMainRacingBackgroundPauseHeartbeat() async throws {
        let client = try makeClient()
        let log = ThreadLog()
        client._timerClearObserver = { log.add($0) }
        let iterations = 20_000
        let bg = Task.detached {
            for _ in 0..<iterations { client.pauseHeartbeat() }
        }
        for _ in 0..<iterations { client._startTimerForTesting() }
        await bg.value
        // Drain queued main-thread clears.
        await MainActor.run {}
        client.pauseHeartbeat()
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 5)

        XCTAssertFalse(log.all.contains(false), "a timer clear ran off the main thread")
        XCTAssertGreaterThanOrEqual(log.all.count, iterations)
    }
}
