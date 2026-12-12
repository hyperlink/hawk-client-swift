import Foundation

/// Protocol for ConnectionManager to communicate with HawkClient
///
/// This delegate protocol allows the ConnectionManager actor to request actions
/// from HawkClient without creating a circular dependency. The ConnectionManager
/// orchestrates connection lifecycle but delegates actual WebSocket operations
/// to the HawkClient implementation.
protocol ConnectionManagerDelegate: AnyObject, Sendable {
    /// Perform the actual WebSocket connection
    ///
    /// Called by ConnectionManager when it's time to establish a connection.
    /// The delegate should execute the WebSocket connection logic.
    func performConnection()
    
    /// Close a stale connection after wake from suspend
    ///
    /// Called by ConnectionManager when the connection is determined to be stale
    /// (typically after being suspended for more than 60 seconds). The delegate
    /// should close the WebSocket connection and clean up resources.
    func closeStaleConnection()
    
    /// Pause the heartbeat monitoring
    ///
    /// Called by ConnectionManager when entering suspended state. The delegate
    /// should stop the heartbeat timer to conserve resources while suspended.
    func pauseHeartbeat()
    
    /// Report an enriched error to the application
    ///
    /// Called by ConnectionManager when an error occurs. The delegate should
    /// publish the error through appropriate channels (e.g., Combine publishers)
    /// and invoke any registered error lifecycle hooks.
    ///
    /// - Parameter error: The enriched error with categorization and recovery suggestions
    func reportError(_ error: ErrorReportingHandler.EnrichedError)
    
    /// Attempt to renew the channel after authentication error (401)
    ///
    /// Called by ConnectionManager when a 401 authentication error is detected.
    /// The delegate should attempt to renew the channel and reconnect.
    func attemptChannelRenewal()
}
