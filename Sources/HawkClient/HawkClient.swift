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
    public private(set) var isConnected: Bool = false

    private var authToken: String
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
        self.authToken = token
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
        // Cancel timers and close socket synchronously
        heartbeatTimer?.invalidate()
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
        socket?.disconnect()
        isConnected = false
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

    private func clearTimerIfExist() {
        // clear previous timer
        if heartbeatTimer != nil {
            heartbeatTimer?.invalidate()
            heartbeatTimer = nil
        }
    }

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
            isConnected = true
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
            isConnected = false
            internalSocketEvent.send(.connectionState(isConnected: isConnected))
            print("websocket is disconnected: \(reason) with code: \(code)")
            clearTimerIfExist()

            if !userDisconnect && channelDetails != nil {
                // Mark as reconnection to trigger subscription preservation
                isReconnection = true
                
                if !isValidChannel() {
                    // Expired channel: renew first, then trigger recovery via unified pipeline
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
                        // Renewal succeeded — trigger reconnect via unified failure pipeline
                        guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                        let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
                        guard !managerIntentDisconnected else { return }
                        let syntheticError = HawkError.clientError(message: "Reconnect after channel renewal")
                        await self.connectionManager?.handleConnectionFailure(error: syntheticError)
                    }
                } else {
                    // Valid channel: trigger reconnect via unified failure pipeline
                    Task { [weak self] in
                        guard let self = self else { return }
                        guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                        let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
                        guard !managerIntentDisconnected else { return }
                        let syntheticError = HawkError.clientError(message: "Reconnect after unexpected disconnect")
                        await self.connectionManager?.handleConnectionFailure(error: syntheticError)
                    }
                }
            }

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
        case .reconnectSuggested(_):
            break
        case .cancelled:
            isConnected = false
            clearTimerIfExist()
            internalSocketEvent.send(.connectionState(isConnected: isConnected))

        case .error(let error):
            handleError(error)
            isConnected = false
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

    private func renewChannel() async throws {
        // Rethrow original typed errors (e.g. invalidToken) so callers can distinguish
        // auth failures (non-retryable) from transient transport errors (retryable).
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
        clearTimerIfExist()
        isConnected = false
    }
    
    func pauseHeartbeat() {
        // Stop heartbeat timer when suspended
        clearTimerIfExist()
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
            do {
                try await self.renewChannel()
            } catch {
                guard !self.userIntentDisconnected && !self.userDisconnect else { return }
                if self.isUserIntentRejection(error) { return }
                await self.connectionManager?.handleConnectionFailure(error: error)
                return
            }
            // Renewal succeeded — route through unified recovery pipeline (not direct connect)
            // so state machine transitions correctly before the next connect attempt
            guard !self.userIntentDisconnected && !self.userDisconnect else { return }
            let managerIntentDisconnected = await self.connectionManager?.isUserIntentDisconnected ?? false
            guard !managerIntentDisconnected else { return }
            let syntheticError = HawkError.clientError(message: "Reconnect after channel renewal (401 recovery)")
            await self.connectionManager?.handleConnectionFailure(error: syntheticError)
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

