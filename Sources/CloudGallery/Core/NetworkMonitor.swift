import Foundation
import Network
import Observation

/// Tracks macOS network reachability, metered (hotspot), and Low Data Mode state via `NWPathMonitor`.
@MainActor
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private(set) var isConnected: Bool = true
    private(set) var isExpensive: Bool = false
    private(set) var isConstrained: Bool = false

    @ObservationIgnored private let monitor: NWPathMonitor
    @ObservationIgnored private let queue = DispatchQueue(label: "com.cloudgallery.network-monitor", qos: .utility)
    @ObservationIgnored private var observers: [UUID: @MainActor () -> Void] = [:]

    var isMeteredOrConstrained: Bool {
        isExpensive || isConstrained
    }

    init() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = (path.status == .satisfied)
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { @MainActor [weak self] in
                self?.apply(connected: connected, expensive: expensive, constrained: constrained)
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    @discardableResult
    func addObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func apply(connected: Bool, expensive: Bool, constrained: Bool) {
        guard isConnected != connected || isExpensive != expensive || isConstrained != constrained else {
            return
        }
        isConnected = connected
        isExpensive = expensive
        isConstrained = constrained
        for callback in observers.values {
            callback()
        }
    }
}
