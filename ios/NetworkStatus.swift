import Foundation
import Network

/// Knows whether the device has any network connection.
final class NetworkStatus {
    
    static let shared = NetworkStatus()
    
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var hasNoConnection = false
    
    /// `false` until the system has reported otherwise.
    var isOffline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasNoConnection
    }
    
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            self.lock.lock()
            self.hasNoConnection = path.status == .unsatisfied
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "com.videocache.network"))
    }
}
