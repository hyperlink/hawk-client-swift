import XCTest
@testable import HawkClient

final class StressTests: XCTestCase {
    
    func testConcurrentBackoffStrategyAccess() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        // Create 100 concurrent tasks accessing the strategy
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    await strategy.recordFailure()
                    let _ = await strategy.calculateNextDelay()
                    let _ = await strategy.getFailureCount()
                }
            }
        }
        
        let finalCount = await strategy.getFailureCount()
        XCTAssertEqual(finalCount, 100, "All 100 failures should be recorded")
    }
    
    func testConcurrentStateMachineTransitions() async throws {
        let stateMachine = ConnectionStateMachine()
        
        // Try to transition from multiple threads simultaneously
        // Only valid transitions should succeed
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<50 {
                group.addTask {
                    do {
                        if i == 0 {
                            // First one transitions to connecting
                            try await stateMachine.transition(to: .connecting, reason: "Test \(i)")
                            return true
                        } else {
                            // Others try to transition but may fail
                            try await stateMachine.transition(to: .connecting, reason: "Test \(i)")
                            return true
                        }
                    } catch {
                        return false
                    }
                }
            }
        }
        
        // State machine should still be in a valid state
        let currentState = await stateMachine.currentState
        XCTAssertNotNil(currentState)
    }
    
    func testConcurrentTelemetryUpdates() async throws {
        let telemetry = TelemetryCollector()
        
        // Create 1000 concurrent telemetry updates
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<1000 {
                group.addTask {
                    if i % 3 == 0 {
                        await telemetry.recordConnectionAttempt()
                    } else if i % 3 == 1 {
                        await telemetry.recordConnectionSuccess()
                    } else {
                        await telemetry.recordConnectionFailure(reason: "Test")
                    }
                }
            }
        }
        
        let metrics = await telemetry.getMetrics()
        
        // Verify all updates were recorded
        let total = metrics.totalConnectionAttempts + metrics.successfulConnections + metrics.failedConnections
        XCTAssertEqual(total, 1000, "All 1000 updates should be recorded")
    }
    
    func testConcurrentResetAndAccess() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        // Concurrent resets and accesses
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<100 {
                group.addTask {
                    if i % 10 == 0 {
                        await strategy.reset()
                    } else {
                        await strategy.recordFailure()
                        let _ = await strategy.calculateNextDelay()
                    }
                }
            }
        }
        
        // Should complete without crashes
        let count = await strategy.getFailureCount()
        XCTAssertGreaterThanOrEqual(count, 0)
    }
    
    func testHighFrequencyStateTransitions() async throws {
        let stateMachine = ConnectionStateMachine()
        
        // Rapidly transition through valid states
        for _ in 0..<100 {
            do {
                try await stateMachine.transition(to: .connecting, reason: "Rapid test")
                try await stateMachine.transition(to: .connected, reason: "Rapid test")
                try await stateMachine.transition(to: .disconnected, reason: "Rapid test")
            } catch {
                // Some transitions may fail due to timing, that's ok
            }
        }
        
        // State machine should still be functional
        let currentState = await stateMachine.currentState
        XCTAssertNotNil(currentState)
    }
    
    func testConcurrentTelemetryReadsAndWrites() async throws {
        let telemetry = TelemetryCollector()
        
        // Mix reads and writes concurrently
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    if i % 2 == 0 {
                        // Write
                        await telemetry.recordConnectionAttempt()
                    } else {
                        // Read
                        let _ = await telemetry.getMetrics()
                    }
                }
            }
        }
        
        let metrics = await telemetry.getMetrics()
        XCTAssertEqual(metrics.totalConnectionAttempts, 100)
    }
    
    func testMemoryStressWithManyFailures() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        // Record many failures to test memory handling
        for _ in 0..<10000 {
            await strategy.recordFailure()
        }
        
        let count = await strategy.getFailureCount()
        XCTAssertEqual(count, 10000)
        
        // Reset should clear everything
        await strategy.reset()
        let resetCount = await strategy.getFailureCount()
        XCTAssertEqual(resetCount, 0)
    }
    
    func testConcurrentErrorCategorization() throws {
        let errors: [HawkClient.HawkError] = [
            .unableToCreateChannel(message: "Test", statusCode: 401),
            .unableToCreateChannel(message: "Test", statusCode: 503),
            .networkUnavailable,
            .connectionTimeout,
            .invalidToken,
            .expiredChannel
        ]
        
        // Categorize errors concurrently
        DispatchQueue.concurrentPerform(iterations: 1000) { i in
            let error = errors[i % errors.count]
            let _ = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        }
        
        // Should complete without crashes
        XCTAssertTrue(true)
    }
    
    func testLongRunningTelemetryCollection() async throws {
        let telemetry = TelemetryCollector()
        
        // Simulate long-running connection with many events
        for i in 0..<1000 {
            await telemetry.recordConnectionAttempt()
            
            if i % 10 == 0 {
                await telemetry.recordConnectionSuccess()
                await telemetry.recordDisconnection()
            } else {
                await telemetry.recordConnectionFailure(reason: "Test \(i)")
            }
            
            await telemetry.recordStateDuration(state: "connected", duration: 0.1)
        }
        
        let metrics = await telemetry.getMetrics()
        
        XCTAssertEqual(metrics.totalConnectionAttempts, 1000)
        XCTAssertGreaterThan(metrics.stateDurations["connected"] ?? 0, 0)
    }
    
    func testConcurrentConfigurationCreation() throws {
        // Create many configurations concurrently
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            do {
                let _ = try HawkClientConfiguration(
                    heartbeatTimeout: Double(10 + i % 50),
                    connectionTimeout: Double(5 + i % 20),
                    enableTelemetry: i % 2 == 0
                )
            } catch {
                // Some may fail validation, that's ok
            }
        }
        
        // Should complete without crashes
        XCTAssertTrue(true)
    }
}
