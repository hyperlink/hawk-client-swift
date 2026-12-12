import Foundation

/// A value guarded by an `NSLock`: a minimal stand-in for `Synchronization.Mutex`, which needs
/// macOS 15 / iOS 18 / tvOS 18 while this package still supports macOS 12 / iOS 16 / tvOS 13.
///
/// Safety invariant for `@unchecked Sendable`: `value` is private and is read or written only
/// inside `withLock`, so every access from any thread is serialized by `lock`. `Value` may hold
/// non-`Sendable` references (e.g. a `WebSocket` or a `Timer`); a caller that takes such a
/// reference out of `withLock` is responsible for using it only in a way that type allows from
/// that thread, and documents why at the call site.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    /// Runs `body` with exclusive access to the value. `NSLock` is not recursive: `body` must not
    /// call back into this `Locked` (and must not invoke caller-supplied callbacks).
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
