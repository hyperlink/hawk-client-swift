import Foundation

/// Actor responsible for tracking connection health metrics and telemetry data.
/// Provides thread-safe access to connection statistics including attempts, successes,
/// failures, reconnections, and state durations.
public actor TelemetryCollector {
    
    /// Structured metrics containing all connection health data
    public struct ConnectionMetrics: Codable, Sendable {
        public var totalConnectionAttempts: Int = 0
        public var successfulConnections: Int = 0
        public var failedConnections: Int = 0
        public var reconnectionCount: Int = 0
        public var averageConnectionDuration: TimeInterval = 0
        public var stateDurations: [String: TimeInterval] = [:]
        public var errorCounts: [String: Int] = [:]
        public var lastConnectionTime: Date?
        public var lastDisconnectionTime: Date?
        
        public init() {}
    }
    
    // MARK: - Private Properties
    
    private var metrics = ConnectionMetrics()
    private var connectionStartTime: Date?
    private var totalConnectionTime: TimeInterval = 0
    
    // MARK: - Public Methods
    
    /// Records a connection attempt
    func recordConnectionAttempt() {
        metrics.totalConnectionAttempts += 1
    }
    
    /// Records a successful connection establishment
    func recordConnectionSuccess() {
        metrics.successfulConnections += 1
        connectionStartTime = Date()
        metrics.lastConnectionTime = Date()
    }
    
    /// Records a connection failure with the reason
    /// - Parameter reason: Description of why the connection failed
    func recordConnectionFailure(reason: String) {
        metrics.failedConnections += 1
        metrics.errorCounts[reason, default: 0] += 1
    }
    
    /// Records a reconnection attempt
    func recordReconnection() {
        metrics.reconnectionCount += 1
    }
    
    /// Records a disconnection and calculates average connection duration
    func recordDisconnection() {
        if let startTime = connectionStartTime {
            let duration = Date().timeIntervalSince(startTime)
            totalConnectionTime += duration
            
            // Calculate average connection duration
            let totalSuccessful = metrics.successfulConnections
            metrics.averageConnectionDuration = totalSuccessful > 0
                ? totalConnectionTime / TimeInterval(totalSuccessful)
                : 0
            
            connectionStartTime = nil
        }
        metrics.lastDisconnectionTime = Date()
    }
    
    /// Records the duration spent in a specific connection state
    /// - Parameters:
    ///   - state: The connection state name
    ///   - duration: Time spent in that state
    func recordStateDuration(state: String, duration: TimeInterval) {
        metrics.stateDurations[state, default: 0] += duration
    }
    
    /// Retrieves the current metrics snapshot
    /// - Returns: A copy of the current connection metrics
    func getMetrics() -> ConnectionMetrics {
        return metrics
    }
    
    /// Resets all metrics to their initial state
    func reset() {
        metrics = ConnectionMetrics()
        connectionStartTime = nil
        totalConnectionTime = 0
    }
}
