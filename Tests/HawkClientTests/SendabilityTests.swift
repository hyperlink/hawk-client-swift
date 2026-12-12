import XCTest
import HawkClient

/// Compile-time checks that the public API can cross isolation domains in Swift 6 language mode.
/// If any of these types loses `Sendable`, this file stops compiling (the tests target builds in
/// Swift 6 mode), which is what a consumer importing `HawkClient` without `@preconcurrency` sees.
/// Uses a plain `import` (not `@testable`) so only the public surface is exercised.
private func requireSendable<T: Sendable>(_: T.Type) {}

private actor OtherActor {
    func hold(_ client: HawkClient) async -> Bool {
        // Reading synchronous state and awaiting the client from a different actor.
        _ = client.isConnected
        _ = client.channelDetails
        return await client.getSubscribedTopics().isEmpty
    }
}

final class SendabilityTests: XCTestCase {
    func testPublicTypesAreSendable() {
        requireSendable(HawkClient.self)
        requireSendable(HawkClient.HawkError.self)
        requireSendable(HawkClient.EventPayload.self)
        requireSendable(HawkEvent.self)
        requireSendable(HawkSubscriptions.self)
        requireSendable(HawkClientConfiguration.self)
        requireSendable(ConnectionLifecycleHooks.self)
        requireSendable(ConnectionState.self)
        requireSendable(StateTransitionEvent.self)
        requireSendable(NetworkStatusEvent.self)
        requireSendable(ConnectionHealthEvent.self)
        requireSendable(ChannelResponse.self)
        requireSendable(ReachabilityMonitor.NetworkStatus.self)
        requireSendable(TelemetryCollector.ConnectionMetrics.self)
    }

    /// Mirrors the app: a main-actor owner awaits the client and hands it to another actor and
    /// to a detached task. No network: `getSubscribedTopics` and the metrics calls are local.
    @MainActor
    func testClientCanBeAwaitedAcrossIsolation() async {
        let client = HawkClient(token: "t", host: "test.invalid")
        client.updateToken("t2")
        _ = await client.getConnectionMetrics()
        await client.resetConnectionMetrics()

        let other = OtherActor()
        let emptyOnOtherActor = await other.hold(client)
        XCTAssertTrue(emptyOnOtherActor)

        let connectedOffMain = await Task.detached { client.isConnected }.value
        XCTAssertFalse(connectedOffMain)
    }
}
