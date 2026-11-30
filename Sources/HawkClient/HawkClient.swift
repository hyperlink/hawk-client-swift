import Foundation
import Combine
import Starscream
import SwiftyJSON

public enum HawkEvent {
    case error(error: any Error)
    case connectionState(isConnected: Bool, headers: [String:String]? = nil)
}

public actor HawkSubscriptions {
    private var topics: Set<String> = Set()
    
    func getAll() -> Set<String> {
        return topics
    }
    
    func add(_ topic: String) {
        topics.insert(topic)
    }
    
    func removeAll() {
        topics.removeAll(keepingCapacity: true)
    }
    
    func addAll(_ newTopics: Set<String>) {
        topics.formUnion(newTopics)
    }
}

public class HawkClient: WebSocketDelegate {
    public enum HawkError: Error {
        case unableToCreateChannel(message: String, statusCode: Int?)
        case unableToSubscribeToTopics(message: String, statusCode: Int?)
        case invalidToken
        case missingChannel
        case expiredChannel
        case invalidMessage(message: String)
        case topicError(message: String)
        case clientError(message: String)
        case invalidConfiguration(String)
        case networkUnavailable
        case connectionTimeout
        case suspendedState
        /// Thrown when a connection attempt is rejected because the user explicitly disconnected
        case userDisconnected
    }

    public struct EventPayload {
        public let topic: String
        public let message: JSON
    }

    public private(set) var channelDetails: ChannelResponse?

    /// Backing store for `isConnected`. Always access through the `isConnected` computed property
    /// (read) and `setConnected(_:)` (write) so it is serialized via `stateLock` — it is mutated
    /// from Starscream callbacks, the heartbeat timer, and the ConnectionManager delegate, and is
    /// read as the reconnect gate, so it must not be a bare cross-thread `Bool`.
    private var _isConnected: Bool = false
    public var isConnected: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isConnected
    }

    /// Serializes access to the plain-stored state that is touched from multiple executors:
    /// `_authToken` (written by consumers via `updateToken`, read on URLSession/recovery threads),
    /// `_isConnected` (written from Starscream callbacks / heartbeat / delegate, read as the
    /// reconnect gate), and — in DEBUG only — `_renewalWorkOverrideStorage`. Without this lock those
    /// reads/writes race. (Single-flight renewal is handled by the `renewalCoordinator` actor, not
    /// this lock.)
    private let stateLock = NSLock()

    /// Backing store for `authToken`. Always access through the `authToken` computed property so
    /// reads/writes go through `stateLock`.
    private var _authToken: String

    /// Coordinates single-flight channel renewal so that concurrent recovery triggers (duplicate
    /// close events, a 401 error, and the manager's renewal request racing each other) await one
    /// shared renewal instead of running overlapping ones that clobber `channelDetails`/
    /// subscriptions. Actor-isolated so the in-flight handle is cleared atomically on completion —
    /// there is no "completed-but-not-yet-cleared" window for a stale result to be reused.
    private let renewalCoordinator = RenewalCoordinator()

    #if DEBUG
    /// Backing storage for the `_renewalWorkOverride` test seam. Guarded by `stateLock`.
    private var _renewalWorkOverrideStorage: (@Sendable () async throws -> Void)?
    private var _timerClearObserverStorage: (@Sendable (Bool) -> Void)?
    #endif

    private var host: String
    
    private let subscriptions = HawkSubscriptions()

    private var socket: WebSocket?
    private var heartbeatTimer: Timer?

    private var userDisconnect = false
    
    // Configuration and lifecycle hooks
    public let configuration: HawkClientConfiguration
    public var lifecycleHooks = ConnectionLifecycleHooks()
    
    // Connection manager for resilience features
    private var connectionManager: ConnectionManager?
    
    // Track if this is a reconnection for subscription preservation
    private var isReconnection = false
    private var wasConnectedBefore = false
    /// Set when the user explicitly calls disconnect() — suppresses auto-reconnect on wake/network restore
    private var userIntentDisconnected = false
    
    /// Actor-isolated readiness gate. Serializes all reads/writes to readiness state,
    /// eliminating data races on concurrent connect() calls during startup.
    private actor ReadinessGate {
        private var isReady = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        
        func resolve() {
            isReady = true
            let pending = waiters
            waiters.removeAll()
            for c in pending { c.resume() }
        }
        
        func wait() async {
            guard !isReady else { return }
            await withCheckedContinuation { continuation in
                if isReady {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }
    }
    
    private let readinessGate = ReadinessGate()

    /// Single-flight coordinator for channel renewal.
    ///
    /// Exactly one caller (the "leader") runs the renewal work; concurrent callers ("followers")
    /// suspend on a continuation and all receive the leader's outcome. The leader flips
    /// `isRenewing` back to false and resumes followers in the SAME synchronous slice in which the
    /// work completes (no suspension point in between), so there is no cached completed task handle
    /// for a later caller to reuse. Any `renew()` invoked once `isRenewing` is false leads a fresh
    /// renewal — so after a failed renewal, a subsequent attempt re-reads current state (e.g. a
    /// rotated token) instead of replaying the stale failure.
    private actor RenewalCoordinator {
        private var isRenewing = false
        private var waiters: [CheckedContinuation<Result<Void, RenewalError>, Never>] = []

        /// Wrapper so the renewal error can flow through a non-throwing continuation and be
        /// rethrown to every follower.
        struct RenewalError: Error { let underlying: Error }

        func renew(_ work: @Sendable @escaping () async throws -> Void) async throws {
            if isRenewing {
                let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, RenewalError>, Never>) in
                    waiters.append(continuation)
                }
                switch result {
                case .success:
                    return
                case .failure(let wrapped):
                    throw wrapped.underlying
                }
            }

            isRenewing = true
            let result: Result<Void, RenewalError>
            do {
                try await work()
                result = .success(())
            } catch {
                result = .failure(RenewalError(underlying: error))
            }
            // Reset and fan out in one synchronous slice (no await): a `renew()` queued after this
            // point observes isRenewing == false and leads a fresh renewal.
            isRenewing = false
            let pending = waiters
            waiters.removeAll()
            for continuation in pending { continuation.resume(returning: result) }

            // Propagate the original failure to the leader too.
            if case .failure(let wrapped) = result {
                throw wrapped.underlying
            }
        }
    }

    public var notificationMessage: AnyPublisher<EventPayload, Never> {
        internalNotificationMessage.eraseToAnyPublisher()
    }
    public var socketEvent: AnyPublisher<HawkEvent, Never> {
        internalSocketEvent.eraseToAnyPublisher()
    }
    
    // New publishers for resilience events
    public var stateTransition: AnyPublisher<StateTransitionEvent, Never> {
        internalStateTransition.eraseToAnyPublisher()
    }
    public var networkStatus: AnyPublisher<NetworkStatusEvent, Never> {
        internalNetworkStatus.eraseToAnyPublisher()
    }
    public var connectionHealth: AnyPublisher<ConnectionHealthEvent, Never> {
        internalConnectionHealth.eraseToAnyPublisher()
    }

    private let internalSocketEvent = PassthroughSubject<HawkEvent, Never>()
    private let internalNotificationMessage = PassthroughSubject<EventPayload, Never>()
    private let internalStateTransition = PassthroughSubject<StateTransitionEvent, Never>()
    private let internalNetworkStatus = PassthroughSubject<NetworkStatusEvent, Never>()
    private let internalConnectionHealth = PassthroughSubject<ConnectionHealthEvent, Never>()

    // constants
    private let topicLimit = 1000
    private let hawkServicePrefix = "streaming"
    private let apiPrefix = "api"
    private let userAgent = "Swift Hawk Client/1.0"
    private let systemTopics = ["channel.metadata", "v2.system.socket_closing"]

    public init(token: String, host: String, configuration: HawkClientConfiguration = .default) {
        self._authToken = token
        self.host = host
        self.configuration = configuration
        
        // Initialize ConnectionManager. Delegate/callbacks must be wired before connect()
        // can proceed. We use a CheckedContinuation barrier: connect() awaits awaitReady(),
        // which suspends until the setup Task below resolves the continuation.
        let manager = ConnectionManager(configuration: configuration)
        self.connectionManager = manager
        
        Task { [weak self] in
            guard let self = self else { return }
            await manager.setDelegate(self)
            await manager.onStateTransition { [weak self] event in
                self?.internalStateTransition.send(event)
            }
            await manager.onNetworkStatus { [weak self] event in
                self?.internalNetworkStatus.send(event)
            }
            await manager.onConnectionHealth { [weak self] event in
                self?.internalConnectionHealth.send(event)
            }
            // Signal that the manager is fully wired — unblocks any pending connect() calls
            self.resolveReady()
        }
    }
    
    deinit {
        // Cancel timers and close socket synchronously. The timer was scheduled on the main run
        // loop, so it must be invalidated there (deinit may run on any thread).
        if let timer = heartbeatTimer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                DispatchQueue.main.async { timer.invalidate() }
            }
        }
        heartbeatTimer = nil
        socket?.delegate = nil
        socket?.disconnect()
        socket = nil
        // Shut down ConnectionManager monitors asynchronously
        let manager = connectionManager
        Task {
            await manager?.shutdown()
        }
    }

    /// Thread-safe accessor for the bearer token. Reads happen on request-building / recovery
    /// threads; writes happen via `updateToken` on the consumer's thread. Both go through
    /// `stateLock` so the `String` is never read while being written.
    private var authToken: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _authToken }
        set { stateLock.lock(); defer { stateLock.unlock() }; _authToken = newValue }
    }

    /// Update the bearer token used for channel creation/renewal and topic subscriptions.
    ///
    /// Call this when the consumer rotates its auth token (e.g. on refresh) so that
    /// subsequent channel creation and subscription requests use the fresh token. This
    /// avoids having to recreate the client just to pick up a new token, and prevents the
    /// connection from getting stuck in a terminal `.failed`/401 state after rotation.
    ///
    /// Thread-safe: the write is serialized with token reads via `stateLock`.
    public func updateToken(_ newToken: String) {
        authToken = newToken
    }

    /// Serialized writer for `_isConnected` (see `isConnected`).
    private func setConnected(_ value: Bool) {
        stateLock.lock(); defer { stateLock.unlock() }
        _isConnected = value
    }

    private func resolveReady() {
        Task { await readinessGate.resolve() }
    }
    
    /// Suspends until ConnectionManager delegate and callbacks are fully wired.
    /// Actor-isolated — safe for any number of concurrent connect() callers.
    private func awaitReady() async {
        await readinessGate.wait()
    }

    private func createAuthedUrlRequest(url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)

        urlRequest.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        return urlRequest
    }

    private func createApiUrlRequest(url: URL) -> URLRequest {
        var urlRequest = createAuthedUrlRequest(url: url)

        urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.addValue("application/json", forHTTPHeaderField: "Accept")

        return urlRequest
    }

    private func isValidChannel() -> Bool {
        if let channelDetails {
            return channelDetails.expires > .now
        }
        return false
    }

    private func closeSocket() {
        if let socket {
            socket.delegate = nil
            socket.disconnect()
            self.socket = nil
        }
    }

    private func createAndConnectSocket() throws {
        if let channelDetails {
            guard let url = URL(string: channelDetails.connectURI) else {
                throw HawkError.clientError(message: "Invalid WebSocket URI: \(channelDetails.connectURI)")
            }
            closeSocket()
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            socket = WebSocket(request: request)
            if let socket {
                socket.delegate = self
                socket.connect()
            }
        } else {
            throw HawkError.missingChannel
        }
    }

    public func connect(renewExpired: Bool = true) async throws {
        // Ensure ConnectionManager delegate/callbacks are fully wired before proceeding.
        // This eliminates the init race: if connect() is called immediately after init,
        // it will suspend here until the setup Task completes.
        await awaitReady()
        
        // Invoke beforeConnection lifecycle hook — after readiness so it only fires
        // when an actual transport attempt is about to happen, not during queued startup.
        lifecycleHooks.beforeConnection?()
        
        // Clear both disconnect flags when user explicitly connects
        userDisconnect = false
        userIntentDisconnected = false
        await connectionManager?.setUserIntentDisconnected(false)
        
        // Ensure channel exists and is valid
        if channelDetails == nil {
            throw HawkError.missingChannel
        }

        if !isValidChannel() {
            if renewExpired {
                // Await renewal so caller gets a deterministic outcome
                try await renewChannel()
                // After successful renewal, fall through to connect
            } else {
                throw HawkError.expiredChannel
            }
        }
        
        // Delegate to ConnectionManager for resilient connection handling
        try await connectionManager?.connect()
    }

    private func reconnect() {
        guard !userIntentDisconnected && !userDisconnect else { return }
        // Only tear down a live connection. If we're already disconnected/reconnecting (e.g. a
        // close already kicked off recovery, or a reconnect is in flight), a heartbeat expiry,
        // server socket_closing, or Starscream reconnect hint must NOT tear the socket down again
        // or enqueue a redundant failure. `isConnected` flips back to true only on `.connected`,
        // so this naturally coalesces reconnect storms without any sticky flag to leak.
        guard isConnected else { return }
        socket?.disconnect()
        setConnected(false)
        Task { [weak self] in
            guard let self = self else { return }
            // Final atomic intent check — both local and manager-level — right before dispatch
            guard !self.userIntentDisconnected && !self.userDisconnect else { return }
            let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
            guard !managerIntentDisconnected else { return }
            let syntheticError = HawkError.clientError(message: "Reconnect triggered by heartbeat/server request")
            // One final check after the await hop to manager
            guard !self.userIntentDisconnected && !self.userDisconnect else { return }
            await self.connectionManager?.handleConnectionFailure(error: syntheticError)
        }
    }
    
    /// Returns true if the error is a user-intent rejection from ConnectionManager.
    private func isUserIntentRejection(_ error: Error) -> Bool {
        if let hawkError = error as? HawkError, case .userDisconnected = hawkError {
            return true
        }
        return false
    }

    /// Clears the heartbeat timer from any thread. `heartbeatTimer` is only touched on the main
    /// thread (where Starscream delivers callbacks and the timer is scheduled), so off-main callers
    /// hop with one non-blocking async block.
    private func clearTimerOnMain() {
        if Thread.isMainThread {
            clearTimerIfExist()
        } else {
            DispatchQueue.main.async { [weak self] in self?.clearTimerIfExist() }
        }
    }

    /// Main thread only.
    private func clearTimerIfExist() {
        #if DEBUG
        _timerClearObserver?(Thread.isMainThread)
        #endif
        // clear previous timer
        if heartbeatTimer != nil {
            heartbeatTimer?.invalidate()
            heartbeatTimer = nil
        }
    }

    /// Main thread only.
    private func startTimer() {
        clearTimerIfExist()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: configuration.heartbeatTimeout, repeats: false) {[weak self] _ in
            print("Hawk heartbeat expired!")
            self?.reconnect()
        }
    }

    public func disconnect() async {
        userDisconnect = true
        userIntentDisconnected = true
        await connectionManager?.handleUserDisconnect()
        socket?.disconnect()
    }

    public func didReceive(event: Starscream.WebSocketEvent, client: Starscream.WebSocketClient) {
        switch event {
        case .connected(let headers):
            setConnected(true)
            internalSocketEvent.send(.connectionState(isConnected: isConnected, headers: headers))
            print("websocket is connected: \(headers)")
            startTimer()
            userDisconnect = false
            
            // Check if this is a reconnection and resubscribe to preserved topics
            if isReconnection && wasConnectedBefore {
                Task {
                    let preservedTopics = await subscriptions.getAll()
                    if !preservedTopics.isEmpty {
                        print("Resubscribing to \(preservedTopics.count) preserved topics after reconnection")
                        do {
                            // Clear subscriptions before resubscribing to avoid duplicates
                            await subscriptions.removeAll()
                            let _ = try await subscribeToTopics(topics: preservedTopics)
                        } catch {
                            print("Failed to resubscribe to preserved topics: \(error)")
                        }
                    }
                    isReconnection = false
                }
            }
            
            // Mark that we've been connected at least once
            wasConnectedBefore = true
            
            // Notify ConnectionManager of successful connection
            Task {
                await connectionManager?.handleConnectionSuccess()
            }
            
            // Invoke afterConnection lifecycle hook with success
            lifecycleHooks.afterConnection?(true)

        case .disconnected(let reason, let code):
            setConnected(false)
            internalSocketEvent.send(.connectionState(isConnected: isConnected))
            print("websocket is disconnected: \(reason) with code: \(code)")
            clearTimerIfExist()
            handleUnexpectedClose(reason: "Reconnect after unexpected disconnect")

        case .text(let string):
            startTimer()
            let json = JSON(parseJSON: string)
            if let topicName = json["topicName"].string {
                if systemTopics.contains(topicName) {
                    if topicName == "v2.system.socket_closing" {
                        reconnect()
                        return
                    }
                    // let heartbeat fall through
                    return
                }
                internalNotificationMessage.send(EventPayload(topic: topicName, message: json))
            } else {
                internalSocketEvent.send(.error(error: HawkError.invalidMessage(message: "Event has no 'topicName' field: \"\(string)\"")))
            }
        case .binary(let data):
            print("Received data: \(data.count)")
        case .ping(_):
            break
        case .pong(_):
            break
        case .viabilityChanged(_):
            break
        case .reconnectSuggested(let shouldReconnect):
            // Starscream hints that a better path is available. Trigger a reconnect
            // through the unified recovery pipeline so we don't sit on a degraded socket.
            if shouldReconnect {
                reconnect()
            }
        case .cancelled:
            setConnected(false)
            clearTimerIfExist()
            internalSocketEvent.send(.connectionState(isConnected: isConnected))

        case .error(let error):
            handleError(error)
            setConnected(false)
            internalSocketEvent.send(.connectionState(isConnected: isConnected))
            clearTimerIfExist()
            
            // Normalize HTTP upgrade errors into typed HawkErrors before routing through manager.
            // This ensures 401 triggers channel renewal and all paths go through one coordinator.
            let effectiveError: Error
            if let upgradeError = error as? Starscream.HTTPUpgradeError {
                switch upgradeError {
                case .notAnUpgrade(let statusCode, _):
                    effectiveError = HawkError.unableToCreateChannel(
                        message: "HTTP upgrade failed with status \(statusCode)",
                        statusCode: statusCode
                    )
                case .invalidData:
                    effectiveError = HawkError.clientError(message: "Invalid WebSocket upgrade data")
                }
            } else {
                effectiveError = error ?? HawkError.clientError(message: "Unknown WebSocket error")
            }
            
            internalSocketEvent.send(.error(error: effectiveError))
            
            // Mark as reconnection for subscription preservation
            isReconnection = true
            
            // Route failures through ConnectionManager, but only if user hasn't explicitly disconnected.
            // Teardown-triggered errors (e.g. socket closed during disconnect) should not enter retry pipeline.
            // Re-validate intent inside the Task to close the TOCTOU window between the outer guard and dispatch.
            // The error path ALWAYS routes (it isn't deduped here): it carries the only meaningful
            // diagnostic — notably 401/auth — that the manager needs to trigger channel renewal. The
            // manager deduplicates redundant failures itself (auth-exempt), and renewChannel() is
            // single-flight, so this can't drop a renewal trigger or run overlapping renewals.
            if !userDisconnect && !userIntentDisconnected {
                Task { [weak self] in
                    guard let self = self else { return }
                    // Re-check intent after the async hop — disconnect may have been called in the gap
                    guard !self.userDisconnect && !self.userIntentDisconnected else { return }
                    let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
                    guard !managerIntentDisconnected else { return }
                    await self.connectionManager?.handleConnectionFailure(error: effectiveError)
                }
            }
            
            // Invoke afterConnection lifecycle hook with failure
            lifecycleHooks.afterConnection?(false)

        case .peerClosed:
            print("peerClosed")
            // The peer closed the connection without a `.disconnected` event. Previously this
            // was a dead-end: the socket would appear connected until the heartbeat eventually
            // fired (up to heartbeatTimeout seconds later). Treat it like an unexpected
            // disconnect so recovery kicks in immediately.
            setConnected(false)
            internalSocketEvent.send(.connectionState(isConnected: isConnected))
            clearTimerIfExist()
            handleUnexpectedClose(reason: "Reconnect after peer closed connection")
        }
    }

    /// Shared recovery path for unexpected socket closes (`.disconnected`, `.peerClosed`).
    ///
    /// Renews an expired channel first when needed, then routes a synthetic failure through
    /// the ConnectionManager so reconnection follows the unified backoff/state-machine pipeline.
    /// No-op when the user explicitly disconnected or there is no channel to reconnect to.
    private func handleUnexpectedClose(reason: String) {
        guard !userDisconnect && channelDetails != nil else { return }

        // peerClosed and disconnected frequently fire for the same teardown. We don't gate them
        // with a client-side flag (which is prone to leaking and wedging recovery); instead the
        // ConnectionManager deduplicates redundant failures before counting/scheduling, and
        // renewChannel() below is single-flight, so duplicate closes can neither inflate the
        // failure count nor run overlapping renewals.

        // Mark as reconnection to trigger subscription preservation on the next connect.
        isReconnection = true

        if !isValidChannel() {
            // Expired channel: renew first, then trigger recovery via unified pipeline.
            Task { [weak self] in
                guard let self = self else { return }
                guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                do {
                    try await self.renewChannel()
                } catch {
                    guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                    if self.isUserIntentRejection(error) { return }
                    await self.connectionManager?.handleConnectionFailure(error: error)
                    return
                }
                guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
                guard !managerIntentDisconnected else { return }
                // Preserve the originating close reason in diagnostics (don't flatten every
                // renewal-driven reconnect into one indistinguishable message).
                let syntheticError = HawkError.clientError(message: "\(reason) (after channel renewal)")
                await self.connectionManager?.handleConnectionFailure(error: syntheticError)
            }
        } else {
            // Valid channel: trigger reconnect via unified failure pipeline.
            Task { [weak self] in
                guard let self = self else { return }
                guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
                guard !managerIntentDisconnected else { return }
                let syntheticError = HawkError.clientError(message: reason)
                await self.connectionManager?.handleConnectionFailure(error: syntheticError)
            }
        }
    }

    private func handleError(_ error: Error?) {
        if let e = error as? WSError {
            print("websocket encountered an error: \(e.message)")
        } else if let e = error {
            print("websocket encountered an error: \(e.localizedDescription)")
        } else {
            print("websocket encountered an error")
        }
    }

    public func subscribeToTopics(topics: Set<String>, append: Bool = false) async throws -> Set<String> {
        if topics.count > topicLimit {
            throw HawkError.topicError(message: "Topic count of \(topics.count) is more than limit of \(topicLimit)")
        }
        let _ = try await getChannel()
        if let channelDetails {
            let urlString = "https://\(apiPrefix).\(host)/api/v2/notifications/channels/\(channelDetails.id)/subscriptions"
            guard let url = URL(string: urlString) else {
                throw HawkError.unableToSubscribeToTopics(message: "invalid subscription URL: \(urlString)", statusCode: nil)
            }
            var urlRequest = createApiUrlRequest(url: url)
            urlRequest.httpMethod = append ? "POST" : "PUT"
            urlRequest.httpBody = createSubscriptionPayload(topics: topics).data(using: .utf8)
            print(urlString)
            var data: Data
            do {
                let response = try await URLSession.shared.data(for: urlRequest)
                if let httpResponse = response.1 as? HTTPURLResponse {
                    if httpResponse.statusCode == 401 {
                        throw HawkError.invalidToken
                    }
                    if httpResponse.statusCode != 200 {
                        print("\(String(decoding: response.0, as: UTF8.self)) \(httpResponse.statusCode)")
                        throw HawkError.unableToSubscribeToTopics(message: "Unexpected status code", statusCode: httpResponse.statusCode)
                    }
                    data = response.0
                } else {
                    throw HawkError.unableToSubscribeToTopics(message: "unable to get status code", statusCode: nil)
                }
            } catch let hawkError as HawkError {
                // Preserve typed HawkErrors (e.g. invalidToken) — do not downgrade to generic
                throw hawkError
            } catch {
                throw HawkError.unableToSubscribeToTopics(message: error.localizedDescription, statusCode: nil)
            }

            do {
                let result = try JSONDecoder().decode(SubscriptionResponse.self, from: data)
                for entity in result.entities {
                    await subscriptions.add(entity.id)
                }
                return await getSubscribedTopics()
            } catch {
                throw HawkError.unableToSubscribeToTopics(message: "Response decode error \(error.localizedDescription)", statusCode: nil)
            }
        } else {
            throw HawkError.missingChannel
        }
    }
    
    public func getSubscribedTopics() async -> Set<String> {
        return await subscriptions.getAll()
    }

    /// Renews the channel, single-flighted: concurrent callers (duplicate close events, a 401
    /// error routed through the manager, and `connect()` on an expired channel) all await the
    /// same in-flight renewal instead of starting overlapping ones that would clobber
    /// `channelDetails`/subscriptions. The renewal's error is rethrown to every awaiter so each
    /// caller still sees auth-vs-transient outcomes.
    private func renewChannel() async throws {
        try await renewalCoordinator.renew { [weak self] in
            guard let self else { return }
            try await self.performChannelRenewal()
        }
    }

    /// The actual renewal work. Rethrows original typed errors (e.g. invalidToken) so callers can
    /// distinguish auth failures (non-retryable) from transient transport errors (retryable).
    private func performChannelRenewal() async throws {
        #if DEBUG
        if let override = _renewalWorkOverride {
            try await override()
            return
        }
        #endif
        try await createChannel()
        let topicsToSubscribeTo = await subscriptions.getAll()
        await subscriptions.removeAll()
        let _ = try await subscribeToTopics(topics: topicsToSubscribeTo)
        // Do NOT call createAndConnectSocket() here — the caller (connect path) handles transport
    }

    private func getChannel() async throws -> ChannelResponse {
        if let details = channelDetails {
            return details
        } else {
            try await createChannel()
            guard let details = channelDetails else {
                throw HawkError.missingChannel
            }
            return details
        }
    }

    private func createSubscriptionPayload(topics: Set<String>) -> String {
        let json = JSON(topics.map({ ["id" : $0] }))
        guard let jsonString = json.rawString() else {
            return "[]" // Default empty array
        }
        return jsonString
    }

    private func createChannel() async throws {
        let urlString = "https://\(apiPrefix).\(host)/api/v2/notifications/channels"
        print("Creating channel: \(urlString)")
        guard let url = URL(string: urlString) else {
            throw HawkError.unableToCreateChannel(message: "Invalid URL: \(urlString)", statusCode: nil)
        }
        var urlRequest = createAuthedUrlRequest(url: url)
        urlRequest.httpMethod = "POST"
        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            if let httpResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode == 401 {
                    print("Invalid token response: \(String(data: data, encoding: .utf8) ?? "empty")")
                    throw HawkError.invalidToken
                }
                if httpResponse.statusCode != 200 {
                    throw HawkError.unableToCreateChannel(message: "Unexpected status code", statusCode: httpResponse.statusCode)
                }

                do {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .customISO8601
                    channelDetails = try decoder.decode(ChannelResponse.self, from: data)
                    print("channel expires on \(channelDetails!.expires)")
                } catch {
                    throw HawkError.unableToCreateChannel(message: "Unable to decode response", statusCode: nil)
                }
            } else {
                throw HawkError.unableToCreateChannel(message: "Unexpected response type (not HTTP)", statusCode: nil)
            }
        } catch let hawkError as HawkError {
            // Preserve typed HawkErrors (e.g. invalidToken) — do not downgrade to generic
            throw hawkError
        } catch {
            throw HawkError.unableToCreateChannel(message: error.localizedDescription, statusCode: nil)
        }
    }
}

// MARK: - ConnectionManagerDelegate

extension HawkClient: ConnectionManagerDelegate {
    func performConnection() {
        // Execute existing connection logic
        do {
            try createAndConnectSocket()
        } catch {
            // Report error through ConnectionManager
            Task {
                await connectionManager?.handleConnectionFailure(error: error)
            }
        }
    }
    
    func closeStaleConnection() {
        // Close and cleanup WebSocket for stale connections
        closeSocket()
        clearTimerOnMain()
        setConnected(false)
    }
    
    func pauseHeartbeat() {
        // Stop heartbeat timer when suspended (called off-main by ConnectionManager.handleSuspend)
        clearTimerOnMain()
    }
    
    func reportError(_ error: ErrorReportingHandler.EnrichedError) {
        // Publish enriched error through socketEvent publisher
        internalSocketEvent.send(.error(error: error.originalError))
        
        // Invoke error lifecycle hook if registered
        lifecycleHooks.onError?(error.originalError)
    }
    
    func attemptChannelRenewal() {
        Task { [weak self] in
            guard let self = self else { return }
            // Run the (single-flight) renewal, then ALWAYS close the manager's renewal window exactly
            // once — either by routing the terminal outcome (`completeRenewal`, which also supersedes
            // the now-stale reconnect scheduled by the originating close) or, when the user
            // disconnected mid-renewal, by just closing it (`renewalDidFinish`) and staying down.
            // Exactly one of those two calls happens per dispatch, keeping `renewalsInFlight` balanced.
            let renewalError: Error?
            do {
                try await self.renewChannel()
                renewalError = nil
            } catch {
                renewalError = error
            }

            // User disconnected during the renewal — don't reconnect; just close the window.
            guard !self.userIntentDisconnected && !self.userDisconnect else {
                await self.connectionManager?.renewalDidFinish()
                return
            }

            if let renewalError {
                if self.isUserIntentRejection(renewalError) {
                    await self.connectionManager?.renewalDidFinish()
                    return
                }
                // Route the renewal failure as a fresh recovery decision (not coalesced).
                await self.connectionManager?.completeRenewal(outcome: renewalError)
                return
            }

            let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
            guard !managerIntentDisconnected else {
                await self.connectionManager?.renewalDidFinish()
                return
            }
            // Renewal succeeded — route a synthetic reconnect through the unified recovery pipeline
            // (not direct connect) so the state machine transitions correctly and the stale backoff
            // reconnect is replaced with a prompt reconnect on the renewed channel.
            let syntheticError = HawkError.clientError(message: "Reconnect after channel renewal (401 recovery)")
            await self.connectionManager?.completeRenewal(outcome: syntheticError)
        }
    }
}

// MARK: - Public Telemetry API

extension HawkClient {
    /// Retrieves current connection health metrics
    ///
    /// Returns telemetry data including connection attempts, successes, failures,
    /// reconnection count, average connection duration, and state durations.
    ///
    /// - Returns: Connection metrics if telemetry is enabled, nil otherwise
    public func getConnectionMetrics() async -> TelemetryCollector.ConnectionMetrics? {
        return await connectionManager?.getMetrics()
    }
    
    /// Resets all connection health metrics to initial state
    ///
    /// Clears all counters, durations, and accumulated telemetry data.
    /// Useful for testing or when starting a new monitoring period.
    public func resetConnectionMetrics() async {
        await connectionManager?.resetMetrics()
    }
}

#if DEBUG
extension HawkClient {
    /// Test seam: replaces the network channel-renewal work so tests can count renewals and fail
    /// deterministically without DNS/network. Not part of the public API.
    var _renewalWorkOverride: (@Sendable () async throws -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _renewalWorkOverrideStorage }
        set { stateLock.lock(); defer { stateLock.unlock() }; _renewalWorkOverrideStorage = newValue }
    }

    /// Test seam: called at the top of `clearTimerIfExist` with `Thread.isMainThread`.
    var _timerClearObserver: (@Sendable (Bool) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _timerClearObserverStorage }
        set { stateLock.lock(); defer { stateLock.unlock() }; _timerClearObserverStorage = newValue }
    }

    /// Test seam: runs the private `startTimer()`. Call on the main thread only.
    func _startTimerForTesting() { startTimer() }
}
#endif

#if DEBUG
// MARK: - Test Seams (DEBUG only — not part of the public API)
//
// These exist solely so the recovery/token paths can be exercised deterministically in unit
// tests without a live notifications channel or socket. They are `internal` (consumers of the
// package cannot see them) and are compiled out of release builds.
extension HawkClient {
    /// Inject channel details so close/recovery paths (which require a channel) can run in tests.
    func _setChannelDetailsForTesting(_ channel: ChannelResponse?) {
        channelDetails = channel
    }

    /// The current bearer token, read through the same lock as production reads.
    func _currentTokenForTesting() -> String {
        authToken
    }

    /// Drives the single-flight `renewChannel()` so tests can exercise coalescing.
    func _renewChannelForTesting() async throws {
        try await renewChannel()
    }
}
#endif

