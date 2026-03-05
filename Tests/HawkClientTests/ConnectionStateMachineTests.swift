import XCTest
@testable import HawkClient

final class ConnectionStateMachineTests: XCTestCase {
    
    func testInitialStateIsDisconnected() async throws {
        let stateMachine = ConnectionStateMachine()
        
        let currentState = await stateMachine.currentState
        
        XCTAssertEqual(currentState, .disconnected)
    }
    
    func testValidTransitionFromDisconnectedToConnecting() async throws {
        let stateMachine = ConnectionStateMachine()
        
        let transition = try await stateMachine.transition(to: .connecting, reason: "Test connection")
        
        XCTAssertEqual(transition.from, .disconnected)
        XCTAssertEqual(transition.to, .connecting)
        XCTAssertEqual(transition.reason, "Test connection")
        
        let currentState = await stateMachine.currentState
        XCTAssertEqual(currentState, .connecting)
    }
    
    func testValidTransitionFromConnectingToConnected() async throws {
        let stateMachine = ConnectionStateMachine()
        
        try await stateMachine.transition(to: .connecting, reason: "Start")
        let transition = try await stateMachine.transition(to: .connected, reason: "Success")
        
        XCTAssertEqual(transition.from, .connecting)
        XCTAssertEqual(transition.to, .connected)
        
        let currentState = await stateMachine.currentState
        XCTAssertEqual(currentState, .connected)
    }
    
    func testInvalidTransitionThrowsError() async throws {
        let stateMachine = ConnectionStateMachine()
        
        // Try to transition from disconnected directly to connected (invalid)
        do {
            try await stateMachine.transition(to: .connected, reason: "Invalid")
            XCTFail("Should have thrown an error for invalid transition")
        } catch {
            // Expected error
            XCTAssertTrue(error is HawkClient.HawkError)
        }
    }
    
    func testCanTransitionValidatesCorrectly() async throws {
        let stateMachine = ConnectionStateMachine()
        
        // From disconnected, can transition to connecting
        var canTransition = await stateMachine.canTransition(to: .connecting)
        XCTAssertTrue(canTransition)
        
        // From disconnected, cannot transition to connected
        canTransition = await stateMachine.canTransition(to: .connected)
        XCTAssertFalse(canTransition)
    }
    
    func testStateDurationTracking() async throws {
        let stateMachine = ConnectionStateMachine()
        
        try await stateMachine.transition(to: .connecting, reason: "Start")
        
        // Wait a bit
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
        
        let duration = await stateMachine.getStateDuration()
        
        // Duration should be at least 0.1 seconds
        XCTAssertGreaterThanOrEqual(duration, 0.1)
    }
    
    func testSuspendedStatePreventsCertainTransitions() async throws {
        let stateMachine = ConnectionStateMachine()
        
        try await stateMachine.transition(to: .suspended, reason: "App suspended")
        
        // From suspended, can only go to disconnected or connecting
        var canTransition = await stateMachine.canTransition(to: .disconnected)
        XCTAssertTrue(canTransition)
        
        canTransition = await stateMachine.canTransition(to: .connecting)
        XCTAssertTrue(canTransition)
        
        canTransition = await stateMachine.canTransition(to: .connected)
        XCTAssertFalse(canTransition)
    }
    
    func testReconnectingStateWithAttemptNumber() async throws {
        let stateMachine = ConnectionStateMachine()
        
        // Valid path: disconnected -> connecting -> connected -> reconnecting
        try await stateMachine.transition(to: .connecting, reason: "Initial")
        try await stateMachine.transition(to: .connected, reason: "Success")
        try await stateMachine.transition(to: .reconnecting(attempt: 3), reason: "Retry")
        
        let currentState = await stateMachine.currentState
        
        if case .reconnecting(let attempt) = currentState {
            XCTAssertEqual(attempt, 3)
        } else {
            XCTFail("Expected reconnecting state with attempt number")
        }
    }
    
    func testFailedStateWithReason() async throws {
        let stateMachine = ConnectionStateMachine()
        
        try await stateMachine.transition(to: .connecting, reason: "Start")
        try await stateMachine.transition(to: .failed(reason: "Network error"), reason: "Failed")
        
        let currentState = await stateMachine.currentState
        
        if case .failed(let reason) = currentState {
            XCTAssertEqual(reason, "Network error")
        } else {
            XCTFail("Expected failed state with reason")
        }
    }
}
