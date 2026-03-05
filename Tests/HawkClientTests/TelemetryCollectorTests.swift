import XCTest
@testable import HawkClient

final class TelemetryCollectorTests: XCTestCase {
    
    func testInitialMetricsAreZero() async throws {
        let telemetry = TelemetryCollector()
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.totalConnectionAttempts, 0)
        XCTAssertEqual(metrics.successfulConnections, 0)
        XCTAssertEqual(metrics.failedConnections, 0)
        XCTAssertEqual(metrics.reconnectionCount, 0)
        XCTAssertEqual(metrics.averageConnectionDuration, 0)
    }
    
    func testRecordConnectionAttempt() async throws {
        let telemetry = TelemetryCollector()
        
        await telemetry.recordConnectionAttempt()
        await telemetry.recordConnectionAttempt()
        await telemetry.recordConnectionAttempt()
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.totalConnectionAttempts, 3)
    }
    
    func testRecordConnectionSuccess() async throws {
        let telemetry = TelemetryCollector()
        
        await telemetry.recordConnectionSuccess()
        await telemetry.recordConnectionSuccess()
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.successfulConnections, 2)
        XCTAssertNotNil(metrics.lastConnectionTime)
    }
    
    func testRecordConnectionFailure() async throws {
        let telemetry = TelemetryCollector()
        
        await telemetry.recordConnectionFailure(reason: "Network timeout")
        await telemetry.recordConnectionFailure(reason: "Network timeout")
        await telemetry.recordConnectionFailure(reason: "Auth error")
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.failedConnections, 3)
        XCTAssertEqual(metrics.errorCounts["Network timeout"], 2)
        XCTAssertEqual(metrics.errorCounts["Auth error"], 1)
    }
    
    func testAverageConnectionDurationCalculation() async throws {
        let telemetry = TelemetryCollector()
        
        // First connection
        await telemetry.recordConnectionSuccess()
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
        await telemetry.recordDisconnection()
        
        // Second connection
        await telemetry.recordConnectionSuccess()
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
        await telemetry.recordDisconnection()
        
        let metrics = await telemetry.getMetrics()
        
        // Average should be around 0.1 seconds
        XCTAssertGreaterThan(metrics.averageConnectionDuration, 0.09)
        XCTAssertLessThan(metrics.averageConnectionDuration, 0.15)
    }
    
    func testRecordStateDuration() async throws {
        let telemetry = TelemetryCollector()
        
        await telemetry.recordStateDuration(state: "connected", duration: 10.5)
        await telemetry.recordStateDuration(state: "connected", duration: 5.5)
        await telemetry.recordStateDuration(state: "disconnected", duration: 2.0)
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.stateDurations["connected"], 16.0)
        XCTAssertEqual(metrics.stateDurations["disconnected"], 2.0)
    }
    
    func testResetClearsAllMetrics() async throws {
        let telemetry = TelemetryCollector()
        
        await telemetry.recordConnectionAttempt()
        await telemetry.recordConnectionSuccess()
        await telemetry.recordConnectionFailure(reason: "Test")
        await telemetry.recordStateDuration(state: "connected", duration: 10.0)
        
        await telemetry.reset()
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.totalConnectionAttempts, 0)
        XCTAssertEqual(metrics.successfulConnections, 0)
        XCTAssertEqual(metrics.failedConnections, 0)
        XCTAssertEqual(metrics.reconnectionCount, 0)
        XCTAssertEqual(metrics.averageConnectionDuration, 0)
        XCTAssertTrue(metrics.stateDurations.isEmpty)
        XCTAssertTrue(metrics.errorCounts.isEmpty)
    }
    
    func testRecordReconnection() async throws {
        let telemetry = TelemetryCollector()
        
        await telemetry.recordReconnection()
        await telemetry.recordReconnection()
        await telemetry.recordReconnection()
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.reconnectionCount, 3)
    }
}
