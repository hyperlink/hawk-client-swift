import Foundation

/// Actor that manages connection state transitions with validation
actor ConnectionStateMachine {
    private(set) var currentState: ConnectionState = .disconnected
    private var stateHistory: [(state: ConnectionState, timestamp: Date, reason: String)] = []
    private var stateStartTime: Date = Date()
    private let maxHistorySize = 100
    
    /// Enum representing base state types for transition validation
    private enum BaseState {
        case disconnected
        case connecting
        case connected
        case reconnecting
        case suspended
        case failed
    }
    
    /// Defines valid state transitions using base state types
    private let validTransitions: [BaseState: Set<BaseState>] = [
        .disconnected: [.connecting, .suspended],
        .connecting: [.connected, .disconnected, .failed, .suspended],
        .connected: [.disconnected, .reconnecting, .suspended, .failed],
        .reconnecting: [.connecting, .connected, .disconnected, .failed, .suspended],
        .suspended: [.disconnected, .connecting],
        .failed: [.connecting, .disconnected, .suspended]
    ]
    
    /// Attempts to transition to a new state with validation
    /// - Parameters:
    ///   - newState: The target state to transition to
    ///   - reason: The reason for the transition
    /// - Returns: A StateTransition event describing the transition
    /// - Throws: HawkError if the transition is invalid
    func transition(to newState: ConnectionState, reason: String) throws -> StateTransition {
        // Validate the transition
        guard canTransition(to: newState) else {
            throw HawkClient.HawkError.clientError(
                message: "Invalid state transition from \(currentState) to \(newState)"
            )
        }
        
        // Calculate duration in previous state
        let duration = Date().timeIntervalSince(stateStartTime)
        
        // Record the transition in history (capped to maxHistorySize)
        stateHistory.append((
            state: currentState,
            timestamp: Date(),
            reason: reason
        ))
        if stateHistory.count > maxHistorySize {
            stateHistory.removeFirst()
        }
        
        // Create the transition event
        let transition = StateTransition(
            from: currentState,
            to: newState,
            timestamp: Date(),
            reason: reason,
            duration: duration
        )
        
        // Update current state and reset timer
        currentState = newState
        stateStartTime = Date()
        
        return transition
    }
    
    /// Returns the duration spent in the current state
    /// - Returns: Time interval since entering the current state
    func getStateDuration() -> TimeInterval {
        return Date().timeIntervalSince(stateStartTime)
    }
    
    /// Checks if a transition to the target state is valid
    /// - Parameter newState: The target state to check
    /// - Returns: True if the transition is valid, false otherwise
    func canTransition(to newState: ConnectionState) -> Bool {
        // Get the base state for comparison (ignoring associated values)
        let currentBaseState = baseState(currentState)
        let newBaseState = baseState(newState)
        
        // Check if the transition is in the valid transitions map
        guard let validTargets = validTransitions[currentBaseState] else {
            return false
        }
        
        // Check if the new base state is in the valid targets
        return validTargets.contains(newBaseState)
    }
    
    /// Extracts the base state type, ignoring associated values
    /// - Parameter state: The state to extract the base type from
    /// - Returns: A base state enum for comparison
    private func baseState(_ state: ConnectionState) -> BaseState {
        switch state {
        case .disconnected:
            return .disconnected
        case .connecting:
            return .connecting
        case .connected:
            return .connected
        case .reconnecting:
            return .reconnecting
        case .suspended:
            return .suspended
        case .failed:
            return .failed
        }
    }
    
    /// Returns the complete state history
    /// - Returns: Array of state history entries
    func getStateHistory() -> [(state: ConnectionState, timestamp: Date, reason: String)] {
        return stateHistory
    }
}
