import Foundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Actor that monitors application lifecycle events and detects stale connections after wake
actor SuspendWakeHandler {
    private var suspendTime: Date?
    private var isSuspended: Bool = false
    private let staleConnectionThreshold: TimeInterval = 60.0
    
    private var suspendHandler: (() -> Void)?
    private var wakeHandler: ((Bool) -> Void)? // Bool indicates if connection is stale
    
    // Observer tokens are `NSObjectProtocol` (not `Sendable`). `nonisolated(unsafe)` only so the
    // nonisolated `deinit` can read them: they are otherwise touched only from this actor's
    // isolated methods, and `deinit` runs once no other reference to the actor exists, so the
    // reads there can't race a write.
    nonisolated(unsafe) private var suspendObserver: NSObjectProtocol?
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?
    
    /// Starts monitoring application lifecycle events
    /// - Parameters:
    ///   - onSuspend: Callback invoked when application enters background or suspends
    ///   - onWake: Callback invoked when application returns to foreground or wakes, with stale status
    func startMonitoring(
        onSuspend: @escaping () -> Void,
        onWake: @escaping (Bool) -> Void
    ) {
        suspendHandler = onSuspend
        wakeHandler = onWake
        
        // Register for platform-specific notifications
        #if canImport(UIKit)
        registerIOSNotifications()
        #elseif canImport(AppKit)
        registerMacOSNotifications()
        #endif
    }
    
    #if canImport(UIKit)
    /// Registers iOS-specific lifecycle notifications
    private func registerIOSNotifications() {
        suspendObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.handleSuspend() }
        }
        
        wakeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.handleWake() }
        }
    }
    #endif
    
    #if canImport(AppKit)
    /// Registers macOS-specific lifecycle notifications.
    ///
    /// Uses NSWorkspace sleep/wake notifications rather than NSApplication
    /// active/resign notifications. On macOS, willResignActive fires on every
    /// app switch (e.g. Cmd+Tab), which would trigger spurious reconnects.
    /// Sleep/wake notifications only fire on actual system sleep/wake cycles.
    private func registerMacOSNotifications() {
        suspendObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.handleSuspend() }
        }
        
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.handleWake() }
        }
    }
    #endif
    
    /// Handles application suspend event
    private func handleSuspend() {
        suspendTime = Date()
        isSuspended = true
        suspendHandler?()
    }
    
    /// Handles application wake event
    private func handleWake() {
        isSuspended = false
        
        let isStale: Bool
        if let suspendTime = suspendTime {
            let suspendDuration = Date().timeIntervalSince(suspendTime)
            isStale = suspendDuration > staleConnectionThreshold
        } else {
            isStale = false
        }
        
        suspendTime = nil
        wakeHandler?(isStale)
    }
    
    /// Returns the duration of the current suspend period
    /// - Returns: Time interval since suspend, or nil if not currently suspended
    func getSuspendDuration() -> TimeInterval? {
        guard let suspendTime = suspendTime else { return nil }
        return Date().timeIntervalSince(suspendTime)
    }
    
    /// Stops monitoring application lifecycle events
    func stopMonitoring() {
        if let suspendObserver = suspendObserver {
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(suspendObserver)
            #else
            NotificationCenter.default.removeObserver(suspendObserver)
            #endif
            self.suspendObserver = nil
        }
        
        if let wakeObserver = wakeObserver {
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            #else
            NotificationCenter.default.removeObserver(wakeObserver)
            #endif
            self.wakeObserver = nil
        }
        
        suspendHandler = nil
        wakeHandler = nil
    }
    
    deinit {
        if let suspendObserver = suspendObserver {
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(suspendObserver)
            #else
            NotificationCenter.default.removeObserver(suspendObserver)
            #endif
        }
        if let wakeObserver = wakeObserver {
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            #else
            NotificationCenter.default.removeObserver(wakeObserver)
            #endif
        }
    }
}
