import Foundation

/// Represents the current state of the WebSocket connection
public enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case suspended
    case failed(reason: String)
    
    /// Indicates whether the connection is in an active state
    public var isActive: Bool {
        switch self {
        case .connected, .connecting, .reconnecting:
            return true
        default:
            return false
        }
    }
}

/// Represents a transition between connection states
struct StateTransition: Sendable {
    let from: ConnectionState
    let to: ConnectionState
    let timestamp: Date
    let reason: String
    let duration: TimeInterval
}
