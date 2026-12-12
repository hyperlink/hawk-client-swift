import Foundation

/// Event published when a connection state transition occurs
public struct StateTransitionEvent: Sendable {
    /// The state the connection transitioned from
    public let from: ConnectionState
    
    /// The state the connection transitioned to
    public let to: ConnectionState
    
    /// The timestamp when the transition occurred
    public let timestamp: Date
    
    /// The reason for the state transition
    public let reason: String
    
    /// The duration spent in the previous state
    public let duration: TimeInterval
    
    public init(
        from: ConnectionState,
        to: ConnectionState,
        timestamp: Date,
        reason: String,
        duration: TimeInterval
    ) {
        self.from = from
        self.to = to
        self.timestamp = timestamp
        self.reason = reason
        self.duration = duration
    }
}

/// Event published when network status changes
public struct NetworkStatusEvent: Sendable {
    /// The current network status
    public let status: ReachabilityMonitor.NetworkStatus
    
    /// The timestamp when the status change occurred
    public let timestamp: Date
    
    /// The previous network status before the change
    public let previousStatus: ReachabilityMonitor.NetworkStatus
    
    public init(
        status: ReachabilityMonitor.NetworkStatus,
        timestamp: Date,
        previousStatus: ReachabilityMonitor.NetworkStatus
    ) {
        self.status = status
        self.timestamp = timestamp
        self.previousStatus = previousStatus
    }
}

/// Event published when connection health degrades or recovers
public struct ConnectionHealthEvent: Sendable {
    /// Indicates whether the connection is in a degraded state
    public let isDegraded: Bool
    
    /// The number of consecutive connection failures
    public let consecutiveFailures: Int
    
    /// The timestamp when the health event occurred
    public let timestamp: Date
    
    /// A descriptive message about the connection health
    public let message: String
    
    public init(
        isDegraded: Bool,
        consecutiveFailures: Int,
        timestamp: Date,
        message: String
    ) {
        self.isDegraded = isDegraded
        self.consecutiveFailures = consecutiveFailures
        self.timestamp = timestamp
        self.message = message
    }
}
