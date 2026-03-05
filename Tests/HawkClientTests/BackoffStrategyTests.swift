import XCTest
@testable import HawkClient

final class BackoffStrategyTests: XCTestCase {
    
    func testInitialDelayIsMinimum() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        let delay = await strategy.calculateNextDelay()
        
        // First delay should be minDelay (1.0) + jitter (0-25%)
        XCTAssertGreaterThanOrEqual(delay, 1.0)
        XCTAssertLessThanOrEqual(delay, 1.25)
    }
    
    func testExponentialBackoffIncrease() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        await strategy.recordFailure()
        let delay1 = await strategy.calculateNextDelay()
        
        await strategy.recordFailure()
        let delay2 = await strategy.calculateNextDelay()
        
        // Second delay should be greater than first (exponential growth)
        // delay1 ≈ 2.0 + jitter, delay2 ≈ 4.0 + jitter
        XCTAssertGreaterThan(delay2, delay1)
    }
    
    func testMaximumDelayEnforcement() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 10.0)
        
        // Record many failures to exceed max delay
        for _ in 0..<10 {
            await strategy.recordFailure()
        }
        
        let delay = await strategy.calculateNextDelay()
        
        // Delay should not exceed maxDelay + 25% jitter
        XCTAssertLessThanOrEqual(delay, 12.5)
    }
    
    func testResetClearsFailures() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        await strategy.recordFailure()
        await strategy.recordFailure()
        await strategy.recordFailure()
        
        var failureCount = await strategy.getFailureCount()
        XCTAssertEqual(failureCount, 3)
        
        await strategy.reset()
        
        failureCount = await strategy.getFailureCount()
        XCTAssertEqual(failureCount, 0)
        
        let delay = await strategy.calculateNextDelay()
        // After reset, should be back to minimum
        XCTAssertGreaterThanOrEqual(delay, 1.0)
        XCTAssertLessThanOrEqual(delay, 1.25)
    }
    
    func testFailureCountTracking() async throws {
        let strategy = BackoffStrategyManager(minDelay: 1.0, maxDelay: 300.0)
        
        var count = await strategy.getFailureCount()
        XCTAssertEqual(count, 0)
        
        await strategy.recordFailure()
        count = await strategy.getFailureCount()
        XCTAssertEqual(count, 1)
        
        await strategy.recordFailure()
        await strategy.recordFailure()
        count = await strategy.getFailureCount()
        XCTAssertEqual(count, 3)
    }
    
    func testJitterBounds() async throws {
        let strategy = BackoffStrategyManager(minDelay: 10.0, maxDelay: 300.0)
        
        // Test multiple times to verify jitter is within bounds
        for _ in 0..<10 {
            let delay = await strategy.calculateNextDelay()
            
            // Jitter should be 0-25% of base delay (10.0)
            XCTAssertGreaterThanOrEqual(delay, 10.0)
            XCTAssertLessThanOrEqual(delay, 12.5)
        }
    }
}
