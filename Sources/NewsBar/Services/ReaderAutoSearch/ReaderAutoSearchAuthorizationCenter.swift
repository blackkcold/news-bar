import Foundation
import Observation

/// One place that turns the current permission and environment into the
/// authorization value the service re-reads at every phase boundary.
///
/// The epoch is the strict revocation seam. It advances when
/// - the reader changes the consent (a separate, synchronous epoch in
///   `AppSettings`),
/// - private reading or the device's network path changes,
/// - the provider, model or provider set changes.
///
/// Consent is intentionally not observed through `Observation`: its persisted
/// epoch advances synchronously, and a delayed callback from the same grant
/// must never roll the environment epoch after a new session has started.
/// Network changes are recorded by the injected network source only.
///
/// A run captures the epoch once. Revoking and granting again therefore never
/// resurrects a run that started before the change, and a summary request that
/// was already prepared cannot reach a different endpoint.
@MainActor
@Observable
final class ReaderAutoSearchAuthorizationCenter {
    static let shared = ReaderAutoSearchAuthorizationCenter()

    /// Environment revision. Observation-tracked settings/private changes bump
    /// it, and the network source subscription bumps it once per real path
    /// transition. Consent is covered by its synchronous persisted epoch.
    private(set) var environmentRevision = 0

    @ObservationIgnored let networkSource: ReaderAutoSearchNetworkSource
    @ObservationIgnored private var networkObservation: ReaderAutoSearchNetworkObservation?
    @ObservationIgnored private var trackedSettings: AppSettings?
    @ObservationIgnored private var observationToken = 0

    convenience init() {
        self.init(networkSource: ReaderAutoSearchNetworkMonitor.shared)
    }

    init(networkSource: ReaderAutoSearchNetworkSource) {
        self.networkSource = networkSource
        self.networkObservation = nil
        self.networkObservation = networkSource.observe { [weak self] in
            self?.networkDidChange()
        }
    }

    /// Registers observation once per settings instance. Called on submit and
    /// by the runtime before a session starts.
    func track(settings: AppSettings) {
        guard trackedSettings !== settings else { return }
        trackedSettings = settings
        observationToken &+= 1
        observe(settings: settings, token: observationToken)
    }

    func authorization(
        settings: AppSettings,
        extraPrivate: Bool = false
    ) -> ReaderAutoSearchAuthorization {
        track(settings: settings)
        let privateReading = InterestController.shared.privateReading
        let online = networkSource.isOnline
        let epoch = epoch(settings: settings)
        guard settings.readerAutoSearchConsent.allowsExternalDispatch,
              !privateReading,
              !extraPrivate,
              online
        else {
            return ReaderAutoSearchAuthorization(status: .notGranted, epoch: epoch)
        }
        return ReaderAutoSearchAuthorization(status: .granted, epoch: epoch)
    }

    /// Composite epoch. The consent epoch is synchronous and persisted; the
    /// environment revision is process-local. Multiplying keeps the two spaces
    /// from aliasing for any realistic revision count.
    func epoch(settings: AppSettings) -> Int {
        let consent = settings.readerAutoSearchConsentEpoch
        return consent &* 1_000_003 &+ environmentRevision
    }

    private func networkDidChange() {
        // The network source already updated value and generation before
        // calling this observer. One revision bump per real transition.
        environmentRevision &+= 1
    }

    private func observe(settings: AppSettings, token: Int) {
        withObservationTracking {
            _ = settings.aiProvider
            _ = settings.aiModel
            _ = settings.aiSearchModel
            _ = settings.aiSearchEnabled
            _ = settings.aiSearchUseWeb
            _ = settings.researchSearchProviders
            _ = settings.researchParallelMCPEnabled
            _ = InterestController.shared.privateReading
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationToken == token else { return }
                self.environmentRevision &+= 1
                if let settings = self.trackedSettings {
                    self.observe(settings: settings, token: token)
                }
            }
        }
    }
}
