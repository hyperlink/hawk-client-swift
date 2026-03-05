import Foundation

/// Actor that manages exponential backoff strategy for connection retry attempts.
/// Tracks consecutive failures and calculates delays with jitter to prevent thundering herd.
actor BackoffStrategyManager {
    private var consecutiveFailures: Int = 0
    private let minDelay: TimeInterval
    private let maxDelay: TimeInterval
    private let base: Double = 2.0
    
    /// Initialize the backoff strategy manager with delay bounds.
    /// - Parameters:
    ///   - minDelay: Minimum delay between retry attempts (default: 1 second)
    ///   - maxDelay: Maximum delay between retry attempts (default: 300 seconds)
    init(minDelay: TimeInterval, maxDelay: TimeInterval) {
        self.minDelay = minDelay
        self.maxDelay = maxDelay
    }
    
    /// Calculate the next retry delay using exponential backoff with jitter.
    /// Formula: min(minDelay * 2^failures, maxDelay) + jitter
    /// Jitter is a random value between 0% and 25% of the base delay.
    /// - Returns: The calculated delay in seconds
    func calculateNextDelay() -> TimeInterval {
        let exponentialDelay = minDelay * pow(base, Double(consecutiveFailures))
        let cappedDelay = min(exponentialDelay, maxDelay)
        
        // Add jitter: 0% to 25% of the delay
        let jitterRange = cappedDelay * 0.25
        let jitter = TimeInterval.random(in: 0...jitterRange)
        
        return cappedDelay + jitter
    }
    
    /// Record a connection failure, incrementing the consecutive failure count.
    func recordFailure() {
        consecutiveFailures += 1
    }
    
    /// Reset the failure count to zero, typically called after a successful connection.
    func reset() {
        consecutiveFailures = 0
    }
    
    /// Get the current consecutive failure count.
    /// - Returns: The number of consecutive failures
    func getFailureCount() -> Int {
        return consecutiveFailures
    }
}
