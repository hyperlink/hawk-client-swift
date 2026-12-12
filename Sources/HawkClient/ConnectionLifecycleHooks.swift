import Foundation

/// Callback hooks for connection lifecycle events.
///
/// This struct provides optional closures that are invoked at key points during
/// the connection lifecycle, allowing custom behavior during state changes.
///
/// All hooks are optional and will only be invoked if they are set. Hook execution
/// does not block connection operations.
///
/// Example usage:
/// ```swift
/// var hooks = ConnectionLifecycleHooks()
/// hooks.beforeConnection = {
///     print("About to connect...")
/// }
/// hooks.afterConnection = { success in
///     print("Connection \(success ? "succeeded" : "failed")")
/// }
/// client.lifecycleHooks = hooks
/// ```
public struct ConnectionLifecycleHooks: Sendable {
    /// Called before a connection attempt is initiated.
    ///
    /// Use this hook to perform any setup or logging before the connection starts.
    public var beforeConnection: (@Sendable () -> Void)?
    
    /// Called after a connection attempt completes.
    ///
    /// - Parameter success: `true` if the connection was successful, `false` if it failed.
    public var afterConnection: (@Sendable (Bool) -> Void)?
    
    /// Called before the connection is disconnected.
    ///
    /// Use this hook to perform cleanup or save state before disconnection.
    public var beforeDisconnection: (@Sendable () -> Void)?
    
    /// Called when the application enters suspended state.
    ///
    /// This occurs when the app moves to the background or the system suspends.
    public var onSuspend: (@Sendable () -> Void)?
    
    /// Called when the application resumes from suspended state.
    ///
    /// This occurs when the app returns to the foreground or the system wakes.
    public var onResume: (@Sendable () -> Void)?
    
    /// Called when a connection error occurs.
    ///
    /// - Parameter error: The error that occurred during connection operations.
    public var onError: (@Sendable (Error) -> Void)?
    
    /// Creates a new instance with all hooks set to `nil`.
    public init() {}
}
