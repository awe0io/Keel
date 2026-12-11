import Foundation
import Network
import Observation

/// Tracks whether the system gives this app a usable network path (including
/// per-app wireless data permission on iOS). Starts optimistic so launch never
/// flashes an offline bar before the first path report arrives.
@Observable
@MainActor
final class NetworkMonitor {
    private(set) var isOnline = true
    private nonisolated let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "one.darker.keel.network")

    init() {
        #if DEBUG
        if UITestLaunch.current?.startsOffline == true {
            isOnline = false
            return
        }
        #endif
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self, self.isOnline != online else { return }
                self.isOnline = online
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}
