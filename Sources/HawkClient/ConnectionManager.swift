import Foundation

/// Actor that orchestrates all connection lifecycle operations and integrates supporting components.
///
/// ConnectionManager is the central coordinator for connection management, integrating:
/// - ConnectionStateMachine for state transitions
/// - BackoffStrategyManager for retry timing
/// - ReachabilityMonitor for network status
/// - SuspendWakeHandler for lifecycle events
/// - TelemetryCollector for metrics tracking
///
/// It ensures thread-safe connection operations and coordinates reconnection logic with
/// exponential backoff, network awareness, and suspend/wake handling.
actor ConnectionManager {
    // MARK: - Properties
    
    /// State machine managing connection state transitions
    private let stateMachine = ConnectionStateMachine()
    
    /// Strategy manager for calculating exponential backoff delays
    private let backoffStrategy: BackoffStrategyManager
    
    /// Monitor for network reachability status
    private let reachabilityMonitor = ReachabilityMonitor()
    
    /// Handler for application suspend and wake events
    private let suspendWakeHandler = SuspendWakeHandler()
    
    /// Collector for connection health metrics and telemetry
    private let telemetry: TelemetryCollector?
    
    /// Configuration settings for connection behavior
    private let configuration: HawkClientConfiguration
    
    /// Delegate for communicating with HawkClient
    weak var delegate: ConnectionManagerDelegate?
    
    /// Task for scheduled reconnection attempts
    private var reconnectionTask: Task<Void, Never>?
    
    /// Flag indicating if a reconnection is currently scheduled
    private var isReconnectionScheduled = false
    
    /// Number of connection-failure handlers currently in flight. Incremented synchronously on
    /// entry to `handleConnectionFailure` (before any `await`) and decremented on exit; because the
    /// actor runs one synchronous slice at a time, a duplicate failure for the same teardown sees a
    /// non-zero count and is dropped before it records a phantom failure or schedules a redundant
    /// reconnection. A counter (not a flag) avoids the reentrancy hole where one handler's exit
    /// could clear another handler's in-progress guard.
    private var activeFailureHandlers = 0

    /// Number of channel renewals currently in flight. A renewal is dispatched fire-and-forget to
    /// the delegate (`attemptChannelRenewal`) and runs on its own Task, so `handleConnectionFailure`
    /// returns — and `activeFailureHandlers` drops back to zero — long before the renewal finishes.
    /// Without a separate gate, a second 401 from the SAME transport attempt that arrives a few
    /// milliseconds later would no longer be seen as recovery-in-progress: it would record another
    /// (phantom) failure and spawn another renewal trigger. This counter keeps "recovery in
    /// progress" true for the whole renewal window. Incremented synchronously in `triggerRenewal()`
    /// (before the next failure can be processed) and decremented when the client reports completion.
    /// Balanced 1:1: every `triggerRenewal()` dispatch results in exactly ONE completion call — either
    /// `completeRenewal(outcome:)` (terminal success/failure, which routes the outcome) or
    /// `renewalDidFinish()` (an abort with no outcome, e.g. the user disconnected mid-renewal).
    private var renewalsInFlight = 0
    
    /// Flag indicating the user explicitly disconnected — suppresses auto-reconnect
    private var userIntentDisconnected = false
    
    /// Callbacks for event publishing
    private var stateTransitionCallback: (@Sendable (StateTransitionEvent) -> Void)?
    private var networkStatusCallback: (@Sendable (NetworkStatusEvent) -> Void)?
    private var connectionHealthCallback: (@Sendable (ConnectionHealthEvent) -> Void)?
    
    /// Track previous network status for event publishing
    private var previousNetworkStatus: ReachabilityMonitor.NetworkStatus = .unknown
    
    // MARK: - Initialization
    
    /// Initializes the ConnectionManager with the specified configuration and optional delegate
    /// - Parameters:
    ///   - configuration: Configuration settings for connection behavior
    ///   - delegate: Optional delegate to wire synchronously, avoiding init race
    init(configuration: HawkClientConfiguration, delegate: ConnectionManagerDelegate? = nil) {
        self.configuration = configuration
        self.delegate = delegate
        self.backoffStrategy = BackoffStrategyManager(
            minDelay: configuration.minBackoffDelay,
            maxDelay: configuration.maxBackoffDelay
        )
        self.telemetry = configuration.enableTelemetry ? TelemetryCollector() : nil
        
        // Setup monitoring for reachability and lifecycle events
        setupMonitoring()
    }
    
    /// Sets the delegate for ConnectionManager
    /// - Parameter delegate: The delegate to receive connection events
    func setDelegate(_ delegate: ConnectionManagerDelegate?) {
        self.delegate = delegate
    }
    
    /// Sets the callback for state transition events
    /// - Parameter callback: Closure to be called when state transitions occur
    func onStateTransition(_ callback: @escaping @Sendable (StateTransitionEvent) -> Void) {
        self.stateTransitionCallback = callback
    }
    
    /// Sets the callback for network status events
    /// - Parameter callback: Closure to be called when network status changes
    func onNetworkStatus(_ callback: @escaping @Sendable (NetworkStatusEvent) -> Void) {
        self.networkStatusCallback = callback
    }
    
    /// Sets the callback for connection health events
    /// - Parameter callback: Closure to be called when connection health changes
    func onConnectionHealth(_ callback: @escaping @Sendable (ConnectionHealthEvent) -> Void) {
        self.connectionHealthCallback = callback
    }
    
    // MARK: - Monitoring Setup
    
    /// Sets up monitoring for network reachability and application lifecycle events
    ///
    /// This method initializes:
    /// - Reachability monitoring to detect network availability changes
    /// - Suspend/wake monitoring to handle application lifecycle transitions
    ///
    /// Called automatically during initialization to ensure monitoring is active.
    private nonisolated func setupMonitoring() {
        // Setup reachability monitoring
        Task {
            await reachabilityMonitor.startMonitoring { [weak self] status in
                Task {
                    await self?.handleNetworkStatusChange(status)
                }
            }
        }
        
        // Setup suspend/wake monitoring
        Task {
            await suspendWakeHandler.startMonitoring(
                onSuspend: { [weak self] in
                    Task { await self?.handleSuspend() }
                },
                onWake: { [weak self] isStale in
                    Task { await self?.handleWake(isStale: isStale) }
                }
            )
        }
    }
    
    // MARK: - Connection Operations
    
    /// Initiates a connection attempt with state validation
    ///
    /// This method validates that the connection is not in a suspended state,
    /// records the connection attempt in telemetry, transitions to connecting state,
    /// and delegates the actual connection to HawkClient.
    ///
    /// - Throws: HawkError.suspendedState if called while in suspended state
    func connect() async throws {
        let currentState = await stateMachine.currentState
        
        // Hard gate: never connect if user explicitly disconnected
        guard !userIntentDisconnected else {
            throw HawkClient.HawkError.userDisconnected
        }
        
        guard currentState != .suspended else {
            throw HawkClient.HawkError.suspendedState
        }
        
        await telemetry?.recordConnectionAttempt()
        
        // Throw on invalid state transition so callers can distinguish "already connecting/connected"
        // from a genuine new connect attempt being accepted.
        let transition = try await stateMachine.transition(to: .connecting, reason: "User initiated connection")
        let event = StateTransitionEvent(
            from: transition.from,
            to: transition.to,
            timestamp: transition.timestamp,
            reason: transition.reason,
            duration: transition.duration
        )
        stateTransitionCallback?(event)
        
        // Delegate actual connection to HawkClient
        delegate?.performConnection()
    }
    
    /// Handles successful connection establishment
    ///
    /// This method:
    /// - Resets the backoff strategy (consecutive failures back to 0)
    /// - Records the success in telemetry
    /// - Transitions to connected state
    func handleConnectionSuccess() async {
        // Cancel any pending reconnection task — we're connected
        cancelReconnection()
        
        await backoffStrategy.reset()
        await telemetry?.recordConnectionSuccess()
        
        do {
            let transition = try await stateMachine.transition(to: .connected, reason: "Connection established")
            // Publish state transition event
            let event = StateTransitionEvent(
                from: transition.from,
                to: transition.to,
                timestamp: transition.timestamp,
                reason: transition.reason,
                duration: transition.duration
            )
            stateTransitionCallback?(event)
        } catch {
            // Transition failed, log but continue
        }
    }
    
    /// Handles connection failure with error categorization and retry logic
    /// - Parameter error: The error that caused the connection failure
    ///
    /// This method:
    /// - Records the failure in backoff strategy and telemetry
    /// - Categorizes the error with network context
    /// - Reports the enriched error to the delegate
    /// - Applies special handling for 401 (channel renewal) and 503 (max backoff) errors
    /// - Schedules reconnection if the error is retryable
    /// - Transitions to failed state if the error is not retryable
    func handleConnectionFailure(error: Error) async {
        // Deduplicate redundant failures from the same teardown BEFORE counting or scheduling.
        // peerClosed + disconnected (+ a trailing transport error) routinely fire together; without
        // this they each record a failure, inflating the consecutive-failure count and prematurely
        // tripping degraded/max-attempt behavior.
        // A transport auth error is a 401 from the socket upgrade / channel HTTP calls — the signal
        // that the channel needs renewing. It is distinct from `.invalidToken`, which is what a
        // renewal's OWN create/subscribe call throws on failure: re-triggering renewal for that
        // would loop, so a renewal's terminal `.invalidToken` falls through to normal scheduling.
        let isTransportAuthError = ConnectionManager.isTransportAuthError(error)
        let recoveryInProgress = activeFailureHandlers > 0 || isReconnectionScheduled || renewalsInFlight > 0
        if recoveryInProgress {
            // A recovery is already underway (a duplicate failure is in flight, a reconnection is
            // scheduled, or a renewal is running). A duplicate non-auth failure is dropped entirely.
            // A transport auth (401) failure is NOT re-counted either (close + 401, or serial 401s,
            // for one transport attempt must not count as multiple failures), but it still
            // (idempotently) re-arms channel renewal so a token problem surfaced mid-recovery isn't
            // ignored. renewChannel() is single-flight, so the repeat trigger coalesces.
            if isTransportAuthError {
                triggerRenewal()
            }
            return
        }
        activeFailureHandlers += 1
        defer { activeFailureHandlers -= 1 }
        
        await backoffStrategy.recordFailure()
        await telemetry?.recordConnectionFailure(reason: error.localizedDescription)
        
        let networkStatus = await reachabilityMonitor.currentStatus
        let enrichedError = ErrorReportingHandler.categorize(error: error, networkStatus: networkStatus)
        
        delegate?.reportError(enrichedError)
        
        // Check for degraded connection (5+ consecutive failures)
        let failureCount = await backoffStrategy.getFailureCount()
        if failureCount >= 5 {
            let healthEvent = ConnectionHealthEvent(
                isDegraded: true,
                consecutiveFailures: failureCount,
                timestamp: Date(),
                message: "Connection quality degraded after \(failureCount) consecutive failures"
            )
            connectionHealthCallback?(healthEvent)
        }
        
        // Special handling for authentication errors (401) - attempt channel renewal
        if let hawkError = error as? HawkClient.HawkError {
            switch hawkError {
            case .unableToCreateChannel(_, let statusCode), .unableToSubscribeToTopics(_, let statusCode):
                if statusCode == 401 {
                    // Authentication error - delegate should attempt channel renewal
                    triggerRenewal()
                    return
                } else if statusCode == 503 {
                    // Server unavailable - apply maximum backoff delay
                    await scheduleReconnectionWithMaxBackoff()
                    return
                }
            default:
                break
            }
        }
        
        if enrichedError.isRetryable {
            await scheduleReconnection()
        } else {
            do {
                let transition = try await stateMachine.transition(to: .failed(reason: enrichedError.message), reason: "Non-retryable error")
                let event = StateTransitionEvent(
                    from: transition.from,
                    to: transition.to,
                    timestamp: transition.timestamp,
                    reason: transition.reason,
                    duration: transition.duration
                )
                stateTransitionCallback?(event)
            } catch {
                // Transition failed, log but continue
            }
        }
    }
    
    // MARK: - Reconnection Management
    
    /// Schedules a reconnection attempt with exponential backoff
    ///
    /// This method:
    /// - Checks if reconnection is already scheduled (prevents duplicate scheduling)
    /// - Verifies network availability (skips if network unavailable)
    /// - Calculates delay using exponential backoff strategy
    /// - In degraded mode (5+ failures), applies maximum backoff delay
    /// - Transitions to reconnecting state with attempt number
    /// - Creates a Task that sleeps for the calculated delay then attempts connection
    private func scheduleReconnection() async {
        guard !isReconnectionScheduled else { return }
        
        let isNetworkAvailable = await reachabilityMonitor.isNetworkAvailable()
        guard isNetworkAvailable else {
            do {
                let transition = try await stateMachine.transition(to: .disconnected, reason: "Network unavailable")
                let event = StateTransitionEvent(
                    from: transition.from,
                    to: transition.to,
                    timestamp: transition.timestamp,
                    reason: transition.reason,
                    duration: transition.duration
                )
                stateTransitionCallback?(event)
            } catch {}
            return
        }
        
        let failureCount = await backoffStrategy.getFailureCount()
        
        // Enforce maxReconnectionAttempts if configured
        if let maxAttempts = configuration.maxReconnectionAttempts, failureCount >= maxAttempts {
            do {
                let transition = try await stateMachine.transition(to: .failed(reason: "Max reconnection attempts (\(maxAttempts)) reached"), reason: "Reconnection limit exceeded")
                let event = StateTransitionEvent(
                    from: transition.from,
                    to: transition.to,
                    timestamp: transition.timestamp,
                    reason: transition.reason,
                    duration: transition.duration
                )
                stateTransitionCallback?(event)
            } catch {}
            return
        }
        
        // In degraded mode (5+ failures), apply maximum backoff delay
        let rawDelay: TimeInterval = failureCount >= 5
            ? configuration.maxBackoffDelay
            : await backoffStrategy.calculateNextDelay()
        
        // Clamp delay to valid range — guards against NaN, negative, or UInt64 overflow
        // Max safe value: UInt64.max / 1e9 ≈ 18446 seconds
        let maxSafeDelay: TimeInterval = 18000.0 // 5 hours, well within UInt64 range
        let delay = rawDelay.isFinite && rawDelay > 0
            ? min(rawDelay, min(configuration.maxBackoffDelay, maxSafeDelay))
            : configuration.minBackoffDelay
        
        let attempt = failureCount
        
        do {
            let transition = try await stateMachine.transition(to: .reconnecting(attempt: attempt), reason: "Scheduling reconnection")
            let event = StateTransitionEvent(
                from: transition.from,
                to: transition.to,
                timestamp: transition.timestamp,
                reason: transition.reason,
                duration: transition.duration
            )
            stateTransitionCallback?(event)
        } catch {}
        
        isReconnectionScheduled = true
        
        reconnectionTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self.clearReconnectionFlag()
            try? await self.connect()
        }
    }
    
    /// Schedules a reconnection attempt with maximum backoff delay (for 503 errors)
    ///
    /// This method applies the maximum backoff delay regardless of failure count,
    /// used specifically for server unavailable (503) errors.
    private func scheduleReconnectionWithMaxBackoff() async {
        guard !isReconnectionScheduled else { return }
        
        let isNetworkAvailable = await reachabilityMonitor.isNetworkAvailable()
        guard isNetworkAvailable else {
            do {
                let transition = try await stateMachine.transition(to: .disconnected, reason: "Network unavailable")
                let event = StateTransitionEvent(
                    from: transition.from,
                    to: transition.to,
                    timestamp: transition.timestamp,
                    reason: transition.reason,
                    duration: transition.duration
                )
                stateTransitionCallback?(event)
            } catch {}
            return
        }
        
        let failureCount = await backoffStrategy.getFailureCount()
        
        // Enforce maxReconnectionAttempts if configured
        if let maxAttempts = configuration.maxReconnectionAttempts, failureCount >= maxAttempts {
            do {
                let transition = try await stateMachine.transition(to: .failed(reason: "Max reconnection attempts (\(maxAttempts)) reached"), reason: "Reconnection limit exceeded")
                let event = StateTransitionEvent(
                    from: transition.from,
                    to: transition.to,
                    timestamp: transition.timestamp,
                    reason: transition.reason,
                    duration: transition.duration
                )
                stateTransitionCallback?(event)
            } catch {}
            return
        }
        
        // Clamp max backoff delay — guards against invalid config values and UInt64 overflow
        // Max safe value before UInt64 overflow: UInt64.max / 1_000_000_000 ≈ 18446s
        let maxSafeDelay: TimeInterval = 18000.0
        let rawDelay = configuration.maxBackoffDelay
        let delay = rawDelay.isFinite && rawDelay > 0 ? min(rawDelay, maxSafeDelay) : 300.0
        
        let attempt = failureCount
        
        do {
            let transition = try await stateMachine.transition(to: .reconnecting(attempt: attempt), reason: "Scheduling reconnection with max backoff (503 error)")
            let event = StateTransitionEvent(
                from: transition.from,
                to: transition.to,
                timestamp: transition.timestamp,
                reason: transition.reason,
                duration: transition.duration
            )
            stateTransitionCallback?(event)
        } catch {}
        
        isReconnectionScheduled = true
        
        reconnectionTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self.clearReconnectionFlag()
            try? await self.connect()
        }
    }
    
    private func clearReconnectionFlag() {
        isReconnectionScheduled = false
    }
    
    /// Whether the error is a *transport* authentication failure — a 401 from the socket upgrade or
    /// the channel HTTP calls — that signals the channel needs renewing. This is intentionally NOT
    /// `.invalidToken`: that case is what a renewal's own create/subscribe throws when it fails, and
    /// re-triggering renewal for it (instead of letting it fall through to backoff scheduling) would
    /// create a renewal loop.
    private static func isTransportAuthError(_ error: Error) -> Bool {
        guard let hawkError = error as? HawkClient.HawkError else { return false }
        switch hawkError {
        case .unableToCreateChannel(_, let statusCode), .unableToSubscribeToTopics(_, let statusCode):
            return statusCode == 401
        default:
            return false
        }
    }

    /// Dispatches a single-flight channel renewal to the delegate and marks a renewal as in flight
    /// for the duration. The increment happens synchronously (before this actor slice yields) so a
    /// concurrent/serial duplicate failure for the same teardown sees `renewalsInFlight > 0` and is
    /// coalesced instead of recording a phantom failure. Balanced by exactly one completion call from
    /// the client's renewal Task — `completeRenewal(outcome:)` (terminal) or `renewalDidFinish()`
    /// (abort). If there is no delegate there is nothing to renew (and no Task will ever report
    /// completion), so we must not increment — guarding against a stuck count.
    private func triggerRenewal() {
        guard let delegate else { return }
        renewalsInFlight += 1
        delegate.attemptChannelRenewal()
    }

    /// Closes a renewal window WITHOUT routing an outcome. Called by the client when it dispatched a
    /// renewal but decides not to act on the result (e.g. the user disconnected mid-renewal). Exactly
    /// one of `renewalDidFinish()` or `completeRenewal(outcome:)` is called per `triggerRenewal()`
    /// dispatch, keeping `renewalsInFlight` balanced.
    func renewalDidFinish() {
        if renewalsInFlight > 0 { renewalsInFlight -= 1 }
    }

    /// Routes the terminal outcome of a dispatched channel renewal — a synthetic reconnect error on
    /// success, or the renewal's own error on failure. Called exactly once per `triggerRenewal()`
    /// dispatch (the alternative being `renewalDidFinish()`).
    ///
    /// A renewal's conclusion is a FRESH recovery decision, not a redundant copy of the close that
    /// kicked it off, so it must NOT be coalesced away. Two things make that true here:
    /// 1. The renewal window is closed first (`renewalsInFlight` decremented).
    /// 2. The reconnection scheduled by the originating close is now stale (it predates the renewal),
    ///    so it is cancelled. Otherwise `isReconnectionScheduled` would make `handleConnectionFailure`
    ///    treat this outcome as a duplicate teardown and silently drop it — leaving the client waiting
    ///    out the old backoff on success, or never surfacing a terminal `.invalidToken` on failure.
    ///
    /// With both cleared, the outcome flows through the normal failure pipeline: success reschedules a
    /// reconnect promptly with the renewed channel; a failure is recorded and either retried or
    /// surfaced as terminal per its retryability.
    func completeRenewal(outcome error: Error) async {
        if renewalsInFlight > 0 { renewalsInFlight -= 1 }
        cancelReconnection()
        await handleConnectionFailure(error: error)
    }
    
    // MARK: - Private Reconnection Cancellation
    
    /// Cancels any scheduled reconnection attempt (public entry point for disconnect)
    func cancelPendingReconnection() {
        cancelReconnection()
    }
    
    /// Signals that the user explicitly disconnected — suppresses auto-reconnect on wake/network restore
    func setUserIntentDisconnected(_ value: Bool) {
        userIntentDisconnected = value
    }
    
    /// Read-only access to the user-intent disconnect flag for external checks
    var isUserIntentDisconnected: Bool {
        return userIntentDisconnected
    }
    
    /// Forces the state machine to disconnected and cancels all pending reconnection work.
    /// Called on explicit user disconnect to ensure state is consistent.
    func handleUserDisconnect() async {
        userIntentDisconnected = true
        cancelReconnection()
        do {
            let transition = try await stateMachine.transition(to: .disconnected, reason: "User initiated disconnect")
            let event = StateTransitionEvent(
                from: transition.from,
                to: transition.to,
                timestamp: transition.timestamp,
                reason: transition.reason,
                duration: transition.duration
            )
            stateTransitionCallback?(event)
        } catch {
            // Already disconnected or in a terminal state — that's fine
        }
    }
    
    /// Internal cancellation of scheduled reconnection
    private func cancelReconnection() {
        reconnectionTask?.cancel()
        reconnectionTask = nil
        isReconnectionScheduled = false
    }
    
    // MARK: - Network Status Handling
    
    /// Handles network status changes detected by the reachability monitor
    /// - Parameter status: The new network status
    ///
    /// This method:
    /// - Cancels reconnection and transitions to disconnected when network becomes unavailable
    /// - Initiates connection attempt (with 2s delay) when network becomes available
    /// - Maintains existing connections during network type transitions (WiFi ↔ Cellular)
    private func handleNetworkStatusChange(_ status: ReachabilityMonitor.NetworkStatus) async {
        // Publish network status event
        let networkEvent = NetworkStatusEvent(
            status: status,
            timestamp: Date(),
            previousStatus: previousNetworkStatus
        )
        networkStatusCallback?(networkEvent)
        
        // Update previous status
        previousNetworkStatus = status
        
        if status == .unavailable {
            cancelReconnection()
            do {
                let transition = try await stateMachine.transition(to: .disconnected, reason: "Network unavailable")
                let event = StateTransitionEvent(
                    from: transition.from,
                    to: transition.to,
                    timestamp: transition.timestamp,
                    reason: transition.reason,
                    duration: transition.duration
                )
                stateTransitionCallback?(event)
            } catch {
                // Transition failed, log but continue
            }
        } else {
            let currentState = await stateMachine.currentState
            // Check if we should attempt connection when network becomes available
            let shouldConnect: Bool
            switch currentState {
            case .disconnected, .failed:
                shouldConnect = true
            default:
                shouldConnect = false
            }
            
            if shouldConnect {
                // Network became available, attempt connection after 2 second delay
                // But don't reconnect if user explicitly disconnected
                guard !userIntentDisconnected else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                // Re-check after delay — user may have disconnected during the wait
                guard !userIntentDisconnected else { return }
                try? await connect()
            }
            // If connected or connecting, maintain existing connection during network type transitions
        }
    }
    
    // MARK: - Suspend/Wake Handling
    
    /// Handles application suspend events
    ///
    /// This method:
    /// - Transitions to suspended state
    /// - Cancels any scheduled reconnection attempts
    /// - Pauses heartbeat monitoring via delegate
    private func handleSuspend() async {
        do {
            let transition = try await stateMachine.transition(to: .suspended, reason: "Application suspended")
            let event = StateTransitionEvent(
                from: transition.from,
                to: transition.to,
                timestamp: transition.timestamp,
                reason: transition.reason,
                duration: transition.duration
            )
            stateTransitionCallback?(event)
        } catch {
            // Transition failed, log but continue
        }
        cancelReconnection()
        delegate?.pauseHeartbeat()
    }
    
    /// Handles application wake events
    /// - Parameter isStale: Whether the connection is considered stale (suspended > 60s)
    ///
    /// This method:
    /// - Transitions from suspended to disconnected state
    /// - Closes stale connections via delegate
    /// - Initiates reconnection attempt
    private func handleWake(isStale: Bool) async {
        do {
            let transition = try await stateMachine.transition(to: .disconnected, reason: "Application resumed")
            let event = StateTransitionEvent(
                from: transition.from,
                to: transition.to,
                timestamp: transition.timestamp,
                reason: transition.reason,
                duration: transition.duration
            )
            stateTransitionCallback?(event)
        } catch {
            // Transition failed, log but continue
        }
        
        if isStale {
            delegate?.closeStaleConnection()
        }
        
        // Don't auto-reconnect if user explicitly disconnected
        guard !userIntentDisconnected else { return }
        
        try? await connect()
    }
    
    // MARK: - Telemetry Access
    
    /// Shuts down all monitoring and cancels pending work. Call on client teardown.
    func shutdown() async {
        cancelReconnection()
        await reachabilityMonitor.stopMonitoring()
        await suspendWakeHandler.stopMonitoring()
    }
    
    /// Retrieves current connection health metrics
    /// - Returns: Connection metrics if telemetry is enabled, nil otherwise
    func getMetrics() async -> TelemetryCollector.ConnectionMetrics? {
        return await telemetry?.getMetrics()
    }
    
    /// Resets all connection health metrics to initial state
    func resetMetrics() async {
        await telemetry?.reset()
    }
}

#if DEBUG
// MARK: - Test Seams (DEBUG only — not part of the public API)
//
// These let recovery accounting be exercised deterministically without depending on real network
// reachability (which gates whether a reconnection actually schedules).
extension ConnectionManager {
    /// Whether a reconnection is currently scheduled.
    var _isReconnectionScheduledForTesting: Bool { isReconnectionScheduled }

    /// Number of channel renewals currently counted as in flight.
    var _renewalsInFlightForTesting: Int { renewalsInFlight }

    /// Simulate a reconnection already scheduled by a prior generic close, without spinning up a real
    /// backoff timer (so the "renewal completes while a reconnect is pending" ordering is testable).
    func _simulatePendingReconnectionForTesting() { isReconnectionScheduled = true }

    /// Simulate a renewal dispatch being in flight, as `triggerRenewal()` would account for it.
    func _simulateRenewalInFlightForTesting() { renewalsInFlight += 1 }
}
#endif
