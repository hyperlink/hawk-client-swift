# HawkClient

A Swift WebSocket notification client for iOS, macOS, and tvOS. Connects to Hawk notification services with automatic reconnection, network awareness, and Combine-based event streaming.

## Requirements

- Swift 6.0+ (Xcode 16+). The package builds in Swift 6 language mode, and `HawkClient` and its public types are `Sendable`.
- iOS 16+ / macOS 12+ / tvOS 13+

## Features

- Subscribe to notification topics and receive events as [SwiftyJSON](https://github.com/SwiftyJSON/SwiftyJSON) values
- Automatic reconnection with exponential backoff
- Network reachability awareness — pauses reconnection when offline, resumes when connectivity returns
- Suspend/wake handling — detects app backgrounding and stale connections on resume
- Heartbeat monitoring with automatic reconnection on missed heartbeats
- Channel management with automatic renewal on expiration
- Combine publishers for notifications, socket events, state transitions, network status, and connection health
- Optional connection lifecycle hooks
- Optional telemetry for connection health metrics

## Install

### Swift Package Manager

```swift
dependencies: [
    .package(url: "https://github.com/hyperlink/hawk-client-swift", .upToNextMajor(from: "4.0.0"))
]
```

## Migration from 3.x

4.0.0 makes the client safe to share across actors in Swift 6. Breaking changes:

1. **Swift 6.0+ toolchain (Xcode 16+).** The package uses swift-tools-version 6.0 and builds in Swift 6 language mode. Platforms are unchanged.
2. **`HawkClient` is `Sendable` and `final`.** In Swift 6 mode, drop any `@preconcurrency import HawkClient`: awaiting the client from the main actor or another actor no longer warns or errors.
3. **Lifecycle hook closures are `@Sendable`.** A hook that mutates a captured `var` or touches main-actor state stops compiling in Swift 6 mode. Hop with `Task { @MainActor in ... }`, or guard the state with a lock. See [Lifecycle hooks](#lifecycle-hooks).

These public types are now `Sendable`: `HawkEvent`, `HawkClient.HawkError`, `HawkClient.EventPayload`, `HawkClientConfiguration`, `ConnectionLifecycleHooks`, `ConnectionState`, `StateTransitionEvent`, `NetworkStatusEvent`, `ConnectionHealthEvent`, `ChannelResponse`, `ReachabilityMonitor.NetworkStatus` and `TelemetryCollector.ConnectionMetrics`.

## Migration from 2.x

Three breaking changes to be aware of:

**1. `connect()` is now `async throws`**

```swift
// Before
try hawkClient.connect()

// After
try await hawkClient.connect()
```

**2. `HawkClientConfiguration.init` is now `throws`**

```swift
// Before
let config = HawkClientConfiguration(heartbeatTimeout: 60)

// After
let config = try HawkClientConfiguration(heartbeatTimeout: 60)
```

The `.default` static property is unchanged and non-throwing.

**3. New `HawkError` cases**

If you have an exhaustive `switch` over `HawkError`, add cases for:
- `.invalidConfiguration(String)`
- `.networkUnavailable`
- `.connectionTimeout`
- `.suspendedState`
- `.userDisconnected`

## Usage

### Basic setup

```swift
let client = HawkClient(token: myAuthToken, host: "mypurecloud.com")

// Subscribe to topics (implicitly creates a channel)
let topics = try await client.subscribeToTopics(topics: ["v2.users.abc123.presence"])

// Listen for notification messages
client.notificationMessage
    .sink { payload in
        print("Topic: \(payload.topic)")
        print("Body: \(payload.message["eventBody"])")
    }
    .store(in: &cancellables)

// Connect
try await client.connect()
```

### Custom configuration

```swift
let config = try HawkClientConfiguration(
    heartbeatTimeout: 60,           // seconds, 5–300 (default: 35)
    connectionTimeout: 15,          // seconds, 5–60 (default: 10)
    maxReconnectionAttempts: 10,    // nil = unlimited (default: nil)
    minBackoffDelay: 1.0,           // seconds (default: 1.0)
    maxBackoffDelay: 120.0,         // seconds (default: 300.0)
    enableTelemetry: true           // default: true
)

let client = HawkClient(token: myAuthToken, host: "mypurecloud.com", configuration: config)
```

### Observing connection state

```swift
// State transitions (connecting, connected, reconnecting, suspended, failed, disconnected)
client.stateTransition
    .sink { event in
        print("\(event.from) → \(event.to) after \(event.duration)s: \(event.reason)")
    }
    .store(in: &cancellables)

// Network reachability changes
client.networkStatus
    .sink { event in
        print("Network: \(event.previousStatus) → \(event.status)")
    }
    .store(in: &cancellables)

// Connection health degradation (fires after 5+ consecutive failures)
client.connectionHealth
    .sink { event in
        if event.isDegraded {
            print("Degraded after \(event.consecutiveFailures) failures: \(event.message)")
        }
    }
    .store(in: &cancellables)

// Raw socket events (connected/disconnected/error)
client.socketEvent
    .sink { event in
        switch event {
        case .connectionState(let isConnected, _): print("Connected: \(isConnected)")
        case .error(let error): print("Error: \(error)")
        }
    }
    .store(in: &cancellables)
```

### Lifecycle hooks

Hooks are `@Sendable` closures and may run off the main thread: `beforeConnection` runs inside `connect()` on the concurrency thread pool, `afterConnection` on the main thread, and `onError` on the client's internal connection actor. To update main-actor state, hop with `Task { @MainActor in ... }`. Set the hooks from one place, for example before calling `connect()`.

```swift
client.lifecycleHooks.beforeConnection = {
    print("Connecting...")
}
client.lifecycleHooks.afterConnection = { success in
    print("Connection \(success ? "established" : "failed")")
}
client.lifecycleHooks.onError = { error in
    print("Error: \(error)")
}
```

### Telemetry

```swift
if let metrics = await client.getConnectionMetrics() {
    print("Attempts: \(metrics.totalConnectionAttempts)")
    print("Successes: \(metrics.successfulConnections)")
    print("Failures: \(metrics.failedConnections)")
    print("Reconnections: \(metrics.reconnectionCount)")
    print("Avg duration: \(metrics.averageConnectionDuration)s")
}

// Reset counters
await client.resetConnectionMetrics()
```

### Disconnect

```swift
await client.disconnect()
```

Calling `disconnect()` suppresses all automatic reconnection. Call `connect()` again to reconnect.
