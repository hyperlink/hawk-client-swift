import Foundation

/// Configuration object for customizing HawkClient behavior
public struct HawkClientConfiguration: Sendable {
    /// Timeout duration for heartbeat messages (must be between 5 and 300 seconds)
    public let heartbeatTimeout: TimeInterval
    
    /// Timeout duration for connection attempts (must be between 5 and 60 seconds)
    public let connectionTimeout: TimeInterval
    
    /// Maximum number of reconnection attempts (nil for unlimited)
    public let maxReconnectionAttempts: Int?
    
    /// Minimum delay between reconnection attempts
    public let minBackoffDelay: TimeInterval
    
    /// Maximum delay between reconnection attempts
    public let maxBackoffDelay: TimeInterval
    
    /// Whether to enable connection health telemetry
    public let enableTelemetry: Bool
    
    /// Default configuration with known-safe values — bypasses throwing validation
    public static let `default` = HawkClientConfiguration(
        _unchecked: (
            heartbeatTimeout: 35.0,
            connectionTimeout: 10.0,
            maxReconnectionAttempts: nil,
            minBackoffDelay: 1.0,
            maxBackoffDelay: 300.0,
            enableTelemetry: true
        )
    )
    
    /// Creates a new configuration with validation.
    ///
    /// - Parameters:
    ///   - heartbeatTimeout: Timeout for heartbeat messages (default: 35.0s, must be 5–300)
    ///   - connectionTimeout: Timeout for connection attempts (default: 10.0s, must be 5–60)
    ///   - maxReconnectionAttempts: Max reconnection attempts (default: nil = unlimited, must be ≥ 1 if set)
    ///   - minBackoffDelay: Minimum backoff delay in seconds (default: 1.0, must be > 0)
    ///   - maxBackoffDelay: Maximum backoff delay in seconds (default: 300.0, must be ≥ minBackoffDelay)
    ///   - enableTelemetry: Enable telemetry collection (default: true)
    /// - Throws: `HawkClient.HawkError.invalidConfiguration` if any value is out of range
    public init(
        heartbeatTimeout: TimeInterval = 35.0,
        connectionTimeout: TimeInterval = 10.0,
        maxReconnectionAttempts: Int? = nil,
        minBackoffDelay: TimeInterval = 1.0,
        maxBackoffDelay: TimeInterval = 300.0,
        enableTelemetry: Bool = true
    ) throws {
        guard heartbeatTimeout >= 5.0 && heartbeatTimeout <= 300.0 else {
            throw HawkClient.HawkError.invalidConfiguration("Heartbeat timeout must be between 5 and 300 seconds")
        }
        guard connectionTimeout >= 5.0 && connectionTimeout <= 60.0 else {
            throw HawkClient.HawkError.invalidConfiguration("Connection timeout must be between 5 and 60 seconds")
        }
        guard minBackoffDelay > 0 else {
            throw HawkClient.HawkError.invalidConfiguration("minBackoffDelay must be greater than 0")
        }
        guard maxBackoffDelay >= minBackoffDelay else {
            throw HawkClient.HawkError.invalidConfiguration("maxBackoffDelay must be >= minBackoffDelay")
        }
        if let maxAttempts = maxReconnectionAttempts {
            guard maxAttempts >= 1 else {
                throw HawkClient.HawkError.invalidConfiguration("maxReconnectionAttempts must be >= 1 if set")
            }
        }
        self.heartbeatTimeout = heartbeatTimeout
        self.connectionTimeout = connectionTimeout
        self.maxReconnectionAttempts = maxReconnectionAttempts
        self.minBackoffDelay = minBackoffDelay
        self.maxBackoffDelay = maxBackoffDelay
        self.enableTelemetry = enableTelemetry
    }
    
    /// Bypass-validation initializer for known-safe values only (used by `.default`).
    private init(_unchecked values: (
        heartbeatTimeout: TimeInterval,
        connectionTimeout: TimeInterval,
        maxReconnectionAttempts: Int?,
        minBackoffDelay: TimeInterval,
        maxBackoffDelay: TimeInterval,
        enableTelemetry: Bool
    )) {
        self.heartbeatTimeout = values.heartbeatTimeout
        self.connectionTimeout = values.connectionTimeout
        self.maxReconnectionAttempts = values.maxReconnectionAttempts
        self.minBackoffDelay = values.minBackoffDelay
        self.maxBackoffDelay = values.maxBackoffDelay
        self.enableTelemetry = values.enableTelemetry
    }
}
