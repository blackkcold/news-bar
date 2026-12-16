import Foundation
import Network
import Observation

/// Cancellation handle for one network-source subscription. Cancelling is
/// idempotent and also happens on `deinit`, so a destroyed tab cannot leak an
/// observer.
final class ReaderAutoSearchNetworkObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?

    init(_ cancellation: @escaping @Sendable () -> Void) {
        self.cancellation = cancellation
    }

    func cancel() {
        lock.lock()
        let handler = cancellation
        cancellation = nil
        lock.unlock()
        handler?()
    }

    deinit {
        cancel()
    }
}

/// Main-thread, read-only network source shared by the authorization center,
/// the runtime and every tab-scoped session. Tests inject an in-memory source;
/// production defaults to `ReaderAutoSearchNetworkMonitor.shared`.
@MainActor
protocol ReaderAutoSearchNetworkSource: AnyObject {
    var isOnline: Bool { get }
    /// Monotonic change counter. It advances on every real state transition,
    /// even when the state returns to its previous value immediately after.
    var generation: Int { get }
    func observe(_ handler: @escaping @MainActor () -> Void) -> ReaderAutoSearchNetworkObservation
}

/// Runs a main-actor removal closure synchronously when already on the main
/// thread and cooperatively otherwise. Tokens may be cancelled from `deinit`.
func readerAutoSearchMainActorClosure(
    _ body: @escaping @MainActor @Sendable () -> Void
) -> @Sendable () -> Void {
    {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                body()
            }
        } else {
            Task { @MainActor in
                body()
            }
        }
    }
}

/// One process-wide path monitor for the side window.
///
/// The automatic search path must fail closed when the machine is offline: a
/// query that can only fail should not spend a search ticket or open a socket.
/// This monitor is intentionally separate from `ReaderProxyController`, whose
/// monitor belongs to a reader session and a proxy trust state.
@MainActor
@Observable
final class ReaderAutoSearchNetworkMonitor: ReaderAutoSearchNetworkSource {
    static let shared = ReaderAutoSearchNetworkMonitor()

    // Until the first path arrives, a submit stays local. A later path
    // update only reconciles state; it never resubmits the query.
    private(set) var isOnline = false
    /// Bumped on the main thread on every actual path transition, after
    /// `isOnline` has been updated and before observers are notified.
    private(set) var generation = 0

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let queue = DispatchQueue(
        label: "com.newsbar.reader.autoSearch.network",
        qos: .utility
    )
    @ObservationIgnored private var observers: [UUID: @MainActor () -> Void] = [:]

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            // Preserve offline → online ordering even for rapid transitions.
            DispatchQueue.main.async { [weak self] in
                self?.updateOnline(online)
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    func observe(
        _ handler: @escaping @MainActor () -> Void
    ) -> ReaderAutoSearchNetworkObservation {
        let id = UUID()
        observers[id] = handler
        let cancellation = readerAutoSearchMainActorClosure { [weak self] in
            self?.observers.removeValue(forKey: id)
        }
        return ReaderAutoSearchNetworkObservation(cancellation)
    }

    /// Updates value and generation first, then notifies every subscriber.
    func updateOnline(_ online: Bool) {
        guard isOnline != online else { return }
        isOnline = online
        generation &+= 1
        for handler in Array(observers.values) {
            handler()
        }
    }

}

/// In-memory network source for deterministic tests. It never starts an
/// `NWPathMonitor`; every transition uses the same value/generation/notify
/// ordering as the production monitor.
@MainActor
@Observable
final class ReaderAutoSearchInMemoryNetworkSource: ReaderAutoSearchNetworkSource {
    private(set) var isOnline: Bool
    private(set) var generation = 0

    @ObservationIgnored private var observers: [UUID: @MainActor () -> Void] = [:]

    init(isOnline: Bool = true) {
        self.isOnline = isOnline
    }

    func setOnline(_ online: Bool) {
        guard isOnline != online else { return }
        isOnline = online
        generation &+= 1
        for handler in Array(observers.values) {
            handler()
        }
    }

    func observe(
        _ handler: @escaping @MainActor () -> Void
    ) -> ReaderAutoSearchNetworkObservation {
        let id = UUID()
        observers[id] = handler
        let cancellation = readerAutoSearchMainActorClosure { [weak self] in
            self?.observers.removeValue(forKey: id)
        }
        return ReaderAutoSearchNetworkObservation(cancellation)
    }
}
