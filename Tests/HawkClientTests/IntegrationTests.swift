import XCTest
import Combine
@testable import HawkClient

final class IntegrationTests: XCTestCase {
    var cancellables: Set<AnyCancellable> = []
    
    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }
    
    func testHawkClientInitializationWithConfiguration() throws {
        let config = try HawkClientConfiguration(
            heartbeatTimeout: 60.0,
            connectionTimeout: 15.0,
            enableTelemetry: true
        )
        
        let client = HawkClient(token: "test-token", host: "test.example.com", configuration: config)
        
        XCTAssertNotNil(client)
        XCTAssertEqual(client.configuration.heartbeatTimeout, 60.0)
        XCTAssertEqual(client.configuration.connectionTimeout, 15.0)
    }
    
    func testHawkClientInitializationWithDefaultConfiguration() throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        XCTAssertNotNil(client)
        XCTAssertEqual(client.configuration.heartbeatTimeout, 35.0)
        XCTAssertEqual(client.configuration.connectionTimeout, 10.0)
    }
    
    func testLifecycleHooksCanBeSet() throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        // Hooks are @Sendable (they run on the main thread and the manager actor), so record
        // calls through a lock rather than captured vars.
        let calls = Locked(Set<String>())
        
        client.lifecycleHooks.beforeConnection = {
            calls.withLock { _ = $0.insert("beforeConnection") }
        }
        
        client.lifecycleHooks.afterConnection = { success in
            calls.withLock { _ = $0.insert("afterConnection") }
        }
        
        client.lifecycleHooks.onError = { error in
            calls.withLock { _ = $0.insert("onError") }
        }
        
        XCTAssertNotNil(client.lifecycleHooks.beforeConnection)
        XCTAssertNotNil(client.lifecycleHooks.afterConnection)
        XCTAssertNotNil(client.lifecycleHooks.onError)
    }
    
    func testStateTransitionPublisherExists() throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        let expectation = XCTestExpectation(description: "State transition publisher exists")
        
        client.stateTransition
            .sink { event in
                // Publisher is working
                expectation.fulfill()
            }
            .store(in: &cancellables)
        
        // We don't expect this to fire immediately, just verify the publisher exists
        XCTAssertNotNil(client.stateTransition)
    }
    
    func testNetworkStatusPublisherExists() throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        XCTAssertNotNil(client.networkStatus)
    }
    
    func testConnectionHealthPublisherExists() throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        XCTAssertNotNil(client.connectionHealth)
    }
    
    func testTelemetryAPIAvailable() async throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        let metrics = await client.getConnectionMetrics()
        
        XCTAssertNotNil(metrics)
        XCTAssertEqual(metrics?.totalConnectionAttempts, 0)
    }
    
    func testTelemetryCanBeReset() async throws {
        let client = HawkClient(token: "test-token", host: "test.example.com")
        
        await client.resetConnectionMetrics()
        
        let metrics = await client.getConnectionMetrics()
        XCTAssertEqual(metrics?.totalConnectionAttempts, 0)
    }
    
    func testConnectionManagerIntegration() async throws {
        let config = try HawkClientConfiguration(
            heartbeatTimeout: 30.0,
            connectionTimeout: 10.0,
            minBackoffDelay: 1.0,
            maxBackoffDelay: 60.0,
            enableTelemetry: true
        )
        
        let client = HawkClient(token: "test-token", host: "test.example.com", configuration: config)
        
        // Verify ConnectionManager is initialized by checking telemetry works
        let metrics = await client.getConnectionMetrics()
        XCTAssertNotNil(metrics)
    }
    
    func testBackoffStrategyIntegration() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        // Simulate multiple failures
        await strategy.recordFailure()
        await strategy.recordFailure()
        await strategy.recordFailure()
        
        let failureCount = await strategy.getFailureCount()
        XCTAssertEqual(failureCount, 3)
        
        let delay = await strategy.calculateNextDelay()
        // After 3 failures: 1 * 2^3 = 8 seconds + jitter
        XCTAssertGreaterThanOrEqual(delay, 8.0)
        XCTAssertLessThanOrEqual(delay, 10.0)
    }
    
    func testStateMachineIntegration() async throws {
        let stateMachine = ConnectionStateMachine()
        
        // Simulate connection lifecycle
        try await stateMachine.transition(to: .connecting, reason: "Start")
        try await stateMachine.transition(to: .connected, reason: "Success")
        try await stateMachine.transition(to: .disconnected, reason: "User disconnect")
        
        let currentState = await stateMachine.currentState
        XCTAssertEqual(currentState, .disconnected)
    }
    
    func testTelemetryIntegration() async throws {
        let telemetry = TelemetryCollector()
        
        // Simulate connection lifecycle
        await telemetry.recordConnectionAttempt()
        await telemetry.recordConnectionSuccess()
        
        try await Task.sleep(nanoseconds: 50_000_000) // 0.05 seconds
        
        await telemetry.recordDisconnection()
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.totalConnectionAttempts, 1)
        XCTAssertEqual(metrics.successfulConnections, 1)
        XCTAssertGreaterThan(metrics.averageConnectionDuration, 0)
    }
    
    func testErrorReportingIntegration() throws {
        let error = HawkClient.HawkError.unableToCreateChannel(message: "Test", statusCode: 503)
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .server)
        XCTAssertTrue(enriched.isRetryable)
        XCTAssertNotNil(enriched.timestamp)
        XCTAssertNotNil(enriched.recoverySuggestion)
    }
}
