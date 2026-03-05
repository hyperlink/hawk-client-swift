import XCTest
@testable import HawkClient

final class ConfigurationTests: XCTestCase {
    
    func testDefaultConfiguration() throws {
        let config = HawkClientConfiguration.default
        
        XCTAssertEqual(config.heartbeatTimeout, 35.0)
        XCTAssertEqual(config.connectionTimeout, 10.0)
        XCTAssertNil(config.maxReconnectionAttempts)
        XCTAssertEqual(config.minBackoffDelay, 1.0)
        XCTAssertEqual(config.maxBackoffDelay, 300.0)
        XCTAssertTrue(config.enableTelemetry)
    }
    
    func testValidCustomConfiguration() throws {
        let config = try HawkClientConfiguration(
            heartbeatTimeout: 60.0,
            connectionTimeout: 15.0,
            maxReconnectionAttempts: 10,
            minBackoffDelay: 2.0,
            maxBackoffDelay: 120.0,
            enableTelemetry: false
        )
        
        XCTAssertEqual(config.heartbeatTimeout, 60.0)
        XCTAssertEqual(config.connectionTimeout, 15.0)
        XCTAssertEqual(config.maxReconnectionAttempts, 10)
        XCTAssertEqual(config.minBackoffDelay, 2.0)
        XCTAssertEqual(config.maxBackoffDelay, 120.0)
        XCTAssertFalse(config.enableTelemetry)
    }
    
    func testHeartbeatTimeoutTooLow() throws {
        XCTAssertThrowsError(try HawkClientConfiguration(heartbeatTimeout: 4.0)) { error in
            guard case HawkClient.HawkError.invalidConfiguration(let message) = error else {
                XCTFail("Expected invalidConfiguration error")
                return
            }
            XCTAssertTrue(message.contains("Heartbeat timeout"))
            XCTAssertTrue(message.contains("5 and 300"))
        }
    }
    
    func testHeartbeatTimeoutTooHigh() throws {
        XCTAssertThrowsError(try HawkClientConfiguration(heartbeatTimeout: 301.0)) { error in
            guard case HawkClient.HawkError.invalidConfiguration(let message) = error else {
                XCTFail("Expected invalidConfiguration error")
                return
            }
            XCTAssertTrue(message.contains("Heartbeat timeout"))
            XCTAssertTrue(message.contains("5 and 300"))
        }
    }
    
    func testConnectionTimeoutTooLow() throws {
        XCTAssertThrowsError(try HawkClientConfiguration(connectionTimeout: 4.0)) { error in
            guard case HawkClient.HawkError.invalidConfiguration(let message) = error else {
                XCTFail("Expected invalidConfiguration error")
                return
            }
            XCTAssertTrue(message.contains("Connection timeout"))
            XCTAssertTrue(message.contains("5 and 60"))
        }
    }
    
    func testConnectionTimeoutTooHigh() throws {
        XCTAssertThrowsError(try HawkClientConfiguration(connectionTimeout: 61.0)) { error in
            guard case HawkClient.HawkError.invalidConfiguration(let message) = error else {
                XCTFail("Expected invalidConfiguration error")
                return
            }
            XCTAssertTrue(message.contains("Connection timeout"))
            XCTAssertTrue(message.contains("5 and 60"))
        }
    }
    
    func testHeartbeatTimeoutBoundaryValues() throws {
        // Test minimum valid value
        let config1 = try HawkClientConfiguration(heartbeatTimeout: 5.0)
        XCTAssertEqual(config1.heartbeatTimeout, 5.0)
        
        // Test maximum valid value
        let config2 = try HawkClientConfiguration(heartbeatTimeout: 300.0)
        XCTAssertEqual(config2.heartbeatTimeout, 300.0)
    }
    
    func testConnectionTimeoutBoundaryValues() throws {
        // Test minimum valid value
        let config1 = try HawkClientConfiguration(connectionTimeout: 5.0)
        XCTAssertEqual(config1.connectionTimeout, 5.0)
        
        // Test maximum valid value
        let config2 = try HawkClientConfiguration(connectionTimeout: 60.0)
        XCTAssertEqual(config2.connectionTimeout, 60.0)
    }
    
    func testUnlimitedReconnectionAttempts() throws {
        let config = try HawkClientConfiguration(maxReconnectionAttempts: nil)
        
        XCTAssertNil(config.maxReconnectionAttempts)
    }
    
    func testTelemetryCanBeDisabled() throws {
        let config = try HawkClientConfiguration(enableTelemetry: false)
        
        XCTAssertFalse(config.enableTelemetry)
    }
}
