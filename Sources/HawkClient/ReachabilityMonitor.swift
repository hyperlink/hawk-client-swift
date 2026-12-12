import Foundation
import Network

/// Actor that monitors network reachability and detects network type changes
public actor ReachabilityMonitor {
    /// Represents the current network connectivity status
    public enum NetworkStatus: Equatable, Sendable {
        case unavailable
        case wifi
        case cellular
        case wired
        case unknown
    }
    
    private let pathMonitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.hawkclient.reachability")
    private(set) var currentStatus: NetworkStatus = .unknown
    private var statusChangeHandler: ((NetworkStatus) -> Void)?
    
    init() {
        pathMonitor = NWPathMonitor()
    }
    
    /// Starts monitoring network status changes
    /// - Parameter onChange: Callback invoked when network status changes
    func startMonitoring(onChange: @escaping (NetworkStatus) -> Void) {
        statusChangeHandler = onChange
        
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task {
                await self?.handlePathUpdate(path)
            }
        }
        
        pathMonitor.start(queue: monitorQueue)
        
        // Seed initial status synchronously from the current path
        let initialPath = pathMonitor.currentPath
        let initialStatus = Self.status(from: initialPath)
        currentStatus = initialStatus
    }
    
    /// Stops monitoring network status changes
    func stopMonitoring() {
        pathMonitor.cancel()
    }
    
    /// Handles network path updates from NWPathMonitor
    /// - Parameter path: The current network path
    private func handlePathUpdate(_ path: NWPath) {
        let newStatus = Self.status(from: path)
        if newStatus != currentStatus {
            currentStatus = newStatus
            statusChangeHandler?(newStatus)
        }
    }
    
    /// Derives a NetworkStatus from an NWPath
    private static func status(from path: NWPath) -> NetworkStatus {
        guard path.status == .satisfied else { return .unavailable }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wired }
        return .unknown
    }
    
    /// Checks if network is currently available
    /// - Returns: true if network is available (wifi/cellular/wired), false for unavailable or unknown
    func isNetworkAvailable() -> Bool {
        switch currentStatus {
        case .wifi, .cellular, .wired:
            return true
        case .unavailable, .unknown:
            return false
        }
    }
}
