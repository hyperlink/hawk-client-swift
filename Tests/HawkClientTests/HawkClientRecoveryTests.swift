import XCTest
import Combine
import Starscream
@testable import HawkClient

/// No-op `WebSocketClient` used as the `client` argument to `didReceive`. The HawkClient delegate
/// implementation ignores this argument, so a stub avoids opening any real socket.
private final class StubWebSocketClient: WebSocketClient {
    func connect() {}
    func disconnect(closeCode: UInt16) {}
    func write(string: String, completion: (() -> ())?) { completion?() }
    func write(stringData: Data, completion: (() -> ())?) { completion?() }
    func write(data: Data, completion: (() -> ())?) { completion?() }
    func write(ping: Data, completion: (() -> ())?) { completion?() }
    func write(pong: Data, completion: (() -> ())?) { completion?() }
}

/// Thread-safe call counter for renewal seams.
private actor CallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

/// Records `ConnectionManagerDelegate` callbacks. Delegate methods are invoked from the manager
/// actor's executor, so a lock guards the counters.
private final class RecordingDelegate: ConnectionManagerDelegate {
    private let lock = NSLock()
    private var _renewalRequestCount = 0
    var renewalRequestCount: Int { lock.lock(); defer { lock.unlock() }; return _renewalRequestCount }

    func performConnection() {}
    func closeStaleConnection() {}
    func pauseHeartbeat() {}
    func reportError(_ error: ErrorReportingHandler.EnrichedError) {}
    func attemptChannelRenewal() {
        lock.lock(); defer { lock.unlock() }
        _renewalRequestCount += 1
    }
}

/// Tests for the recovery/token hardening:
/// - thread-safe token rotation (`updateToken`),
/// - single-flight channel renewal (no overlapping renewals),
/// - manager-level failure de-duplication (duplicate close events don't inflate failures),
/// - auth (401) errors always reaching the renewal path even while a reconnection is pending.
///
/// All renewal work is replaced with a deterministic in-memory seam (`_renewalWorkOverride`) so
/// no test touches DNS/network.
final class HawkClientRecoveryTests: XCTestCase {
    private let stubClient = StubWebSocketClient()

    private func makeClient(minBackoff: TimeInterval = 120) throws -> HawkClient {
        let config = try HawkClientConfiguration(
            heartbeatTimeout: 30,
            connectionTimeout: 10,
            minBackoffDelay: minBackoff,
            maxBackoffDelay: max(minBackoff, 300),
            enableTelemetry: true
        )
        return HawkClient(token: "initial-token", host: "test.invalid", configuration: config)
    }

    private func validChannel() -> ChannelResponse {
        ChannelResponse(connectURI: "wss://test.invalid/channels/c1", id: "c1", expires: Date().addingTimeInterval(3600))
    }

    private func expiredChannel() -> ChannelResponse {
        ChannelResponse(connectURI: "wss://test.invalid/channels/c1", id: "c1", expires: Date().addingTimeInterval(-3600))
    }

    // MARK: - #1 Token thread-safety

    func testUpdateTokenIsThreadSafeUnderConcurrentReadWrite() async throws {
        let client = try makeClient()

        // Hammer the token from many tasks: writers via the public API, readers via the same
        // locked accessor production uses. With the lock removed this trips Thread Sanitizer.
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<500 {
                group.addTask { client.updateToken("token-\(i)") }
                group.addTask { _ = client._currentTokenForTesting() }
            }
        }

        XCTAssertTrue(client._currentTokenForTesting().hasPrefix("token-"))
    }

    func testUpdateTokenIsObservedByCurrentToken() throws {
        let client = try makeClient()
        XCTAssertEqual(client._currentTokenForTesting(), "initial-token")
        client.updateToken("rotated-token")
        XCTAssertEqual(client._currentTokenForTesting(), "rotated-token")
    }

    // MARK: - peerClosed basic behavior

    func testPeerClosedMarksDisconnectedAndEmits() throws {
        let client = try makeClient()
        var cancellables = Set<AnyCancellable>()
        let emitted = expectation(description: "connectionState(false) emitted")

        client.socketEvent.sink { event in
            if case .connectionState(let isConnected, _) = event, isConnected == false {
                emitted.fulfill()
            }
        }.store(in: &cancellables)

        client.didReceive(event: .peerClosed, client: stubClient)

        XCTAssertFalse(client.isConnected)
        wait(for: [emitted], timeout: 1.0)
    }

    // MARK: - #2 Single-flight channel renewal

    func testConcurrentRenewalsCoalesceIntoSingleRenewal() async throws {
        let client = try makeClient()
        let counter = CallCounter()
        client._renewalWorkOverride = {
            await counter.increment()
            // Hold the renewal open so concurrent callers overlap and must coalesce.
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        async let first: Void = client._renewChannelForTesting()
        async let second: Void = client._renewChannelForTesting()
        async let third: Void = client._renewChannelForTesting()
        _ = try await (first, second, third)

        let count = await counter.count
        XCTAssertEqual(count, 1, "concurrent renewals must coalesce into a single renewal")
    }

    func testExpiredChannelDuplicateCloseTriggersSingleRenewal() async throws {
        let client = try makeClient(minBackoff: 120)
        client._setChannelDetailsForTesting(expiredChannel())
        let counter = CallCounter()
        client._renewalWorkOverride = {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        // Duplicate close events on an expired channel both route through renewChannel().
        client.didReceive(event: .peerClosed, client: stubClient)
        client.didReceive(event: .disconnected("server closed", 1006), client: stubClient)

        try await Task.sleep(nanoseconds: 700_000_000)

        let renewals = await counter.count
        XCTAssertEqual(renewals, 1, "duplicate close events must not launch concurrent renewals")
        let metrics = await client.getConnectionMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "duplicate close events must coalesce into one recorded failure")
    }

    // MARK: - #4 Manager-level failure de-duplication

    func testDuplicateCloseEventsRecordSingleFailure() async throws {
        let client = try makeClient(minBackoff: 120)
        client._setChannelDetailsForTesting(validChannel())

        // A burst of close events for the same teardown (valid channel => no renewal needed).
        client.didReceive(event: .peerClosed, client: stubClient)
        client.didReceive(event: .disconnected("server closed", 1006), client: stubClient)
        client.didReceive(event: .peerClosed, client: stubClient)

        try await Task.sleep(nanoseconds: 600_000_000)

        let metrics = await client.getConnectionMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "duplicate close events must record exactly one failure")
    }

    // MARK: - #1 (new) Auth errors are never suppressed

    func testAuthErrorTriggersRenewalEvenWithPendingReconnection() async throws {
        let client = try makeClient(minBackoff: 120)
        client._setChannelDetailsForTesting(validChannel())
        let counter = CallCounter()
        client._renewalWorkOverride = {
            await counter.increment()
        }

        // First, a generic close schedules a (non-auth) reconnection.
        client.didReceive(event: .peerClosed, client: stubClient)
        try await Task.sleep(nanoseconds: 300_000_000)

        // Now a 401 arrives. Even though a reconnection is already scheduled, it must NOT be
        // coalesced away — it has to reach the channel-renewal path.
        client.didReceive(event: .error(HTTPUpgradeError.notAnUpgrade(401, [:])), client: stubClient)
        try await Task.sleep(nanoseconds: 500_000_000)

        let renewals = await counter.count
        XCTAssertEqual(renewals, 1, "a 401 must trigger channel renewal even while a reconnection is pending")
    }

    func testRenewalAfterFailureRunsFreshNotStale() async throws {
        let client = try makeClient()
        let counter = CallCounter()

        // First renewal fails.
        client._renewalWorkOverride = {
            await counter.increment()
            throw HawkClient.HawkError.clientError(message: "boom")
        }
        do {
            try await client._renewChannelForTesting()
            XCTFail("expected the first renewal to fail")
        } catch {
            // expected
        }
        let afterFirst = await counter.count
        XCTAssertEqual(afterFirst, 1)

        // Rotate the token and swap in a succeeding renewal. A renewal after the failed one must
        // run FRESH (re-reading current state) rather than replaying the stale failed result.
        client.updateToken("rotated-token")
        client._renewalWorkOverride = { await counter.increment() }
        try await client._renewChannelForTesting()
        let afterSecond = await counter.count
        XCTAssertEqual(afterSecond, 2, "a renewal after a failed one must run fresh, not reuse the stale failure")
    }

    // MARK: - #4 manager-level failure de-duplication

    func testManagerDeduplicatesConcurrentNonAuthFailures() async throws {
        let config = try HawkClientConfiguration(minBackoffDelay: 120, maxBackoffDelay: 300, enableTelemetry: true)
        let manager = ConnectionManager(configuration: config)

        // Many duplicate failures for the same teardown, fired concurrently. The ref-counted
        // in-progress guard must record exactly one.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<25 {
                group.addTask {
                    await manager.handleConnectionFailure(error: HawkClient.HawkError.clientError(message: "duplicate close"))
                }
            }
        }

        let metrics = await manager.getMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "concurrent duplicate failures must coalesce into one recorded failure")
    }

    func testManagerAuthErrorIsNotDeduplicatedAndTriggersRenewal() async throws {
        let config = try HawkClientConfiguration(minBackoffDelay: 120, maxBackoffDelay: 300, enableTelemetry: true)
        let delegate = RecordingDelegate()
        let manager = ConnectionManager(configuration: config, delegate: delegate)

        // Fire a burst that mixes generic closes with auth (401) errors. Generic duplicates must
        // coalesce, but every auth error must reach the renewal path (never be silently dropped).
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    let error: HawkClient.HawkError = (i % 2 == 0)
                        ? .clientError(message: "duplicate close")
                        : .unableToCreateChannel(message: "401", statusCode: 401)
                    await manager.handleConnectionFailure(error: error)
                }
            }
        }

        // Exactly one failure is recorded for the whole teardown (the first handler holds the
        // in-progress guard across its awaits; everyone else is coalesced), yet every one of the
        // ten 401s reaches the renewal path — none is silently swallowed by de-duplication.
        let metrics = await manager.getMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "the burst is one teardown => exactly one recorded failure")
        XCTAssertEqual(delegate.renewalRequestCount, 10, "every 401 must (idempotently) forward a renewal trigger")
    }

    /// The bug round 4 caught: a manager-triggered renewal is dispatched fire-and-forget, so the
    /// failure handler returns and `activeFailureHandlers` drops to 0 while the renewal is still
    /// running. A second 401 from the SAME transport attempt that lands during that window must not
    /// record a phantom failure. Here the delegate never reports completion, so the renewal window
    /// stays open for the whole test — exactly the gap the fix has to cover.
    func testManagerSerialAuthErrorsDuringRenewalCountAsSingleFailure() async throws {
        let config = try HawkClientConfiguration(minBackoffDelay: 120, maxBackoffDelay: 300, enableTelemetry: true)
        let delegate = RecordingDelegate()
        let manager = ConnectionManager(configuration: config, delegate: delegate)

        let auth = HawkClient.HawkError.unableToCreateChannel(message: "401", statusCode: 401)
        // Three serial 401s for one transport attempt, each fully awaited (a real delay between
        // them, not concurrency). The renewal triggered by the first stays "in flight".
        await manager.handleConnectionFailure(error: auth)
        await manager.handleConnectionFailure(error: auth)
        await manager.handleConnectionFailure(error: auth)

        let metrics = await manager.getMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "serial 401s during one renewal window must count as a single failure")
        XCTAssertEqual(delegate.renewalRequestCount, 3, "each 401 must still forward the (idempotent) renewal trigger")
    }

    /// Once the client reports the renewal finished, the window closes and the NEXT genuine failure
    /// is counted again (the fix must not wedge the counter permanently open).
    func testFailureAfterRenewalFinishesIsCountedAgain() async throws {
        let config = try HawkClientConfiguration(minBackoffDelay: 120, maxBackoffDelay: 300, enableTelemetry: true)
        let delegate = RecordingDelegate()
        let manager = ConnectionManager(configuration: config, delegate: delegate)

        let auth = HawkClient.HawkError.unableToCreateChannel(message: "401", statusCode: 401)
        await manager.handleConnectionFailure(error: auth)   // failure #1, renewal in flight
        await manager.handleConnectionFailure(error: auth)   // coalesced (window open)
        await manager.renewalDidFinish()                     // first renewal's completion...
        await manager.renewalDidFinish()                     // ...both dispatched triggers complete
        await manager.handleConnectionFailure(error: auth)   // window closed => counts again

        let metrics = await manager.getMetrics()
        XCTAssertEqual(metrics?.failedConnections, 2, "a failure after the renewal window closes must be counted")
    }

    /// Round-5 bug: a renewal's terminal outcome arriving while a generic reconnect is already
    /// scheduled was coalesced away (because `recoveryInProgress` also checks `isReconnectionScheduled`).
    /// On SUCCESS the synthetic reconnect must NOT be swallowed — it has to supersede the stale
    /// backoff so the client reconnects promptly on the renewed channel.
    func testRenewalSuccessIsNotSwallowedByPendingReconnect() async throws {
        let config = try HawkClientConfiguration(minBackoffDelay: 120, maxBackoffDelay: 300, enableTelemetry: true)
        let manager = ConnectionManager(configuration: config)

        // A prior generic close scheduled a reconnect, and a 401 then dispatched a renewal.
        await manager._simulatePendingReconnectionForTesting()
        await manager._simulateRenewalInFlightForTesting()
        let scheduledBefore = await manager._isReconnectionScheduledForTesting
        XCTAssertTrue(scheduledBefore)

        // Renewal succeeds: synthetic reconnect routed via completeRenewal.
        await manager.completeRenewal(outcome: HawkClient.HawkError.clientError(message: "Reconnect after channel renewal (401 recovery)"))

        // It was processed (recorded a failure / re-decided), not dropped, and the window closed.
        let metrics = await manager.getMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "successful renewal's reconnect must not be swallowed by the stale pending reconnect")
        let inFlightAfter = await manager._renewalsInFlightForTesting
        XCTAssertEqual(inFlightAfter, 0, "renewal window must close after completion")
    }

    /// On FAILURE the terminal `.invalidToken` must NOT be swallowed by a pending generic reconnect —
    /// the real auth failure has to surface (be recorded / scheduled / failed) rather than have the
    /// client silently wait out the stale backoff.
    func testRenewalFailureIsNotSwallowedByPendingReconnect() async throws {
        let config = try HawkClientConfiguration(minBackoffDelay: 120, maxBackoffDelay: 300, enableTelemetry: true)
        let manager = ConnectionManager(configuration: config)

        await manager._simulatePendingReconnectionForTesting()
        await manager._simulateRenewalInFlightForTesting()

        // Renewal fails because the refreshed token is still bad.
        await manager.completeRenewal(outcome: HawkClient.HawkError.invalidToken)

        let metrics = await manager.getMetrics()
        XCTAssertEqual(metrics?.failedConnections, 1, "a renewal's terminal .invalidToken must surface, not be coalesced away")
        let inFlightAfter = await manager._renewalsInFlightForTesting
        XCTAssertEqual(inFlightAfter, 0, "renewal window must close after completion")
    }

    // MARK: - #3 reconnectSuggested

    func testReconnectSuggestedFalseDoesNotTriggerRecovery() async throws {
        let client = try makeClient()
        client._setChannelDetailsForTesting(validChannel())

        client.didReceive(event: .reconnectSuggested(false), client: stubClient)

        try await Task.sleep(nanoseconds: 200_000_000)
        let metrics = await client.getConnectionMetrics()
        XCTAssertEqual(metrics?.failedConnections, 0)
    }

    func testReconnectSuggestedWhileDisconnectedIsNoOp() async throws {
        // isConnected is false (never connected), so a reconnect hint must not tear anything down
        // or enqueue a failure — recovery is already someone else's job.
        let client = try makeClient()
        client._setChannelDetailsForTesting(validChannel())

        client.didReceive(event: .reconnectSuggested(true), client: stubClient)

        XCTAssertFalse(client.isConnected)
        try await Task.sleep(nanoseconds: 200_000_000)
        let metrics = await client.getConnectionMetrics()
        XCTAssertEqual(metrics?.failedConnections, 0)
    }

    // MARK: - No channel => nothing to recover

    func testCloseWithoutChannelIsNoOp() async throws {
        let client = try makeClient()

        client.didReceive(event: .peerClosed, client: stubClient)
        client.didReceive(event: .disconnected("x", 1006), client: stubClient)

        try await Task.sleep(nanoseconds: 200_000_000)
        let metrics = await client.getConnectionMetrics()
        XCTAssertEqual(metrics?.failedConnections, 0)
    }
}
