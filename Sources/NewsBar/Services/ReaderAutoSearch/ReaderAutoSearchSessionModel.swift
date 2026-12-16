import Foundation
import Observation

/// Tab-scoped state for one automatic side-window search.
///
/// The view never reads the service stream directly. This model owns the
/// session generation, so a late event from a cancelled or replaced run is
/// dropped instead of landing under a newer query. Local rows stay in
/// `QuickSearchModel` and are shown immediately; only the web candidates,
/// reading progress and the transient summary live here.
///
/// Authorization and environment observation live on this tab-scoped object,
/// not on the short-lived rail view. Network changes arrive from the shared
/// read-only source; settings/private changes are re-checked before every
/// dispatch, event, delivery, retry and reopen.
@MainActor
@Observable
final class ReaderAutoSearchSessionModel {
    enum Phase: Equatable {
        case idle
        case running
        case completed
        case localOnly
        case cancelled
        case invalidated
        case failed
    }

    struct ReadingProgress: Equatable {
        var dispatched: Int
        var total: Int
    }

    private(set) var query = ""
    private(set) var phase: Phase = .idle
    private(set) var candidates: [QuickSearchWebCandidate] = []
    private(set) var providers: [SearchProviderID] = []
    private(set) var failures: [SearchProviderFailure] = []
    private(set) var readingProgress: ReadingProgress?
    private(set) var pages: [AISearchSource] = []
    private(set) var summary: ReaderAutoSearchSummary?
    /// Exact adopted evidence of this session. A retry may reuse only this.
    private(set) var summaryEvidence: ReaderAutoSearchEvidenceSnapshot?
    /// Structured summary state. `summary` remains the presentation value.
    private(set) var summaryOutcome: ReaderAutoSearchSummaryOutcome = .notAttempted
    private(set) var summaryFailure: ReaderAutoSearchSummaryFailure?
    /// Anonymous stage of the current session. Independent of the summary
    /// outcome; a web failure and a summary failure are never conflated.
    private(set) var stage: ReaderAutoSearchStage = .idle
    /// True while a same-session summary retry is in flight. It is separate
    /// from the web phase so the UI can keep showing the settled result list.
    private(set) var isRetryingSummary = false
    private(set) var notes: [ReaderAutoSearchNote] = []
    private(set) var intent: ReaderAutoSearchIntent?
    private(set) var localOnlyReason: ReaderAutoSearchLocalOnlyReason?
    private(set) var searchedWeb = false
    /// Typed H2 delivery/protocol failure for this session only. Never
    /// persisted or shown raw to the user; cleared on reset/revocation/new
    /// submission.
    private(set) var deliveryError: ReaderSearchDeliveryError?
    private(set) var candidatesAreFinal = false
    private(set) var summaryPossible = false
    private(set) var needsConsent = false
    private(set) var requestedExternal = false
    private(set) var failure: ReaderAutoSearchFailure?
    /// Bumped on every accepted event. The view validates keyboard selection
    /// against this instead of recomputing the candidate list.
    private(set) var revision = 0
    /// Proven, privacy-safe explanation for an empty or unanswered outcome.
    private(set) var reason: ReaderAutoSearchReason?
    /// Real stage reported by the H2 delivery stream. `nil` means no H2 stage
    /// is active; legacy events still drive `stage`.
    private(set) var deliveryStage: ReaderSearchDelivery.Stage?
    /// Verified complete sentences currently allowed in the AI card. Populated
    /// only by accepted `.summary` / H2 `.verifiedUnit` / `.complete`; an
    /// interrupted or invalidated run clears every unfinished point.
    private(set) var verifiedPoints: [ReaderAutoSearchSummary.Point] = []

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The runtime, service and settings that produced this session's
    /// evidence. Cleared by every stop/reset/invalidate, so a closed rail can
    /// show its old result list but can never retry from it.
    @ObservationIgnored private var sessionContext: SessionContext?
    /// Test seam: replace the production runtime with a deterministic service.
    @ObservationIgnored var makeService: (@MainActor (
        AppSettings,
        Bool,
        [ReaderAutoSearchLocalResult]
    ) -> ReaderAutoSearchService)?

    /// Injected read-only environment. Defaults to the shared production
    /// source and authorization center so production and existing tests keep
    /// one epoch and one network fact.
    @ObservationIgnored private let networkSource: ReaderAutoSearchNetworkSource
    @ObservationIgnored private let authorizationCenter: ReaderAutoSearchAuthorizationCenter
    @ObservationIgnored private var networkObservation: ReaderAutoSearchNetworkObservation?

    @ObservationIgnored private var observedSettings: AppSettings?
    @ObservationIgnored private var settingsObservationToken = 0
    @ObservationIgnored private var capturedSettings: AppSettings?
    @ObservationIgnored private var capturedConfigurationIdentity: ReaderAutoSearchRuntime.ConfigurationIdentity?
    @ObservationIgnored private var capturedConsentEpoch: Int?
    @ObservationIgnored private var pagePrivate = false
    @ObservationIgnored private var isReconciling = false

    @ObservationIgnored private var activeRunID: UUID?
    @ObservationIgnored private var activeRunAuthorizationEpoch: Int?
    @ObservationIgnored private var deliveryValidator: ReaderSearchDeliveryValidator?
    @ObservationIgnored private var pendingDeliveries: [ReaderSearchDelivery] = []
    @ObservationIgnored private var acceptingDeliveries = false
    @ObservationIgnored private var deliveryEvidenceSeen = false
    @ObservationIgnored private var deliveryFrozen = false

    private struct SessionContext {
        let runtime: ReaderAutoSearchRuntime
        let service: ReaderAutoSearchService
        let settings: AppSettings
        let isPrivate: Bool
        let configurationIdentity: ReaderAutoSearchRuntime.ConfigurationIdentity
    }

    init() {
        self.networkSource = ReaderAutoSearchNetworkMonitor.shared
        self.authorizationCenter = ReaderAutoSearchAuthorizationCenter.shared
        self.networkObservation = nil
        self.networkObservation = networkSource.observe { [weak self] in
            self?.networkDidChange()
        }
    }

    init(
        networkSource: ReaderAutoSearchNetworkSource,
        authorizationCenter: ReaderAutoSearchAuthorizationCenter? = nil
    ) {
        let center = authorizationCenter
            ?? ReaderAutoSearchAuthorizationCenter(networkSource: networkSource)
        self.authorizationCenter = center
        self.networkSource = center.networkSource
        self.networkObservation = nil
        self.networkObservation = self.networkSource.observe { [weak self] in
            self?.networkDidChange()
        }
    }

    var isRunning: Bool { phase == .running }

    var isReading: Bool { readingProgress != nil }

    /// True while the summary slot has something honest to show. Progress
    /// during the run belongs to the web section, so the slot appears only
    /// with a summary or with a completed run that still has web candidates.
    /// A deliberate `noInsight` abstention is not an empty AI panel.
    var showsSummarySlot: Bool {
        guard summaryPossible else { return false }
        if summary != nil { return true }
        if summaryOutcome == .noInsight { return false }
        guard phase != .idle, phase != .running else { return false }
        return !candidates.isEmpty
    }

    /// True only while the exact evidence of this open session can be retried.
    ///
    /// Closing the rail, changing the query, entering private reading,
    /// revoking consent, going offline, or changing the account invalidates
    /// the snapshot. A retry never reads a page or searches again.
    var canRetrySummary: Bool {
        guard phase == .completed,
              summary == nil,
              !isRunning,
              !isRetryingSummary,
              summaryOutcome.allowsEvidenceRetry,
              summaryFailure?.code != "protocol",
              let session = sessionContext,
              let snapshot = summaryEvidence,
              !snapshot.isEmpty,
              !session.isPrivate,
              !pagePrivate,
              !InterestController.shared.privateReading
        else { return false }
        guard isCurrentQuery(snapshot.originalQuery) else { return false }
        let online = networkSource.isOnline
        let effectivePrivate = session.isPrivate
            || pagePrivate
            || InterestController.shared.privateReading
        guard ReaderAutoSearchIntentDetector.liveRestriction(
            query: snapshot.originalQuery,
            isPrivate: effectivePrivate,
            isOnline: online
        ) == nil else { return false }
        guard ReaderAutoSearchRuntime.configurationIdentity(for: session.settings)
                == session.configurationIdentity,
              capturedConsentEpoch == session.settings.readerAutoSearchConsentEpoch,
              session.settings.readerAutoSearchConsent.allowsExternalDispatch,
              session.settings.aiSearchEnabled,
              session.settings.aiSearchUseWeb,
              session.runtime.summaryPossible,
              ReaderAutoSearchRuntime.summaryBlock(for: session.settings) == nil
        else { return false }
        if deliveryEvidenceSeen {
            guard deliveryFrozen,
                  let frozen = deliveryValidator?.frozenSnapshot,
                  summaryEvidence == frozen
            else { return false }
        }
        let authorization = authorizationCenter.authorization(
            settings: session.settings,
            extraPrivate: effectivePrivate
        )
        return authorization.isGranted && authorization.epoch == snapshot.authorizationEpoch
    }

    /// The visible web list for this query. A submitted, granted run always
    /// shows its section, including its "nothing found" explanation.
    func showsResults(for query: String) -> Bool {
        isCurrentQuery(query) && requestedExternal && phase != .idle
    }

    func isCurrentQuery(_ query: String) -> Bool {
        guard !self.query.isEmpty else { return false }
        if self.query == query { return true }
        // Only width/case/diacritics and runs of whitespace are folded here.
        // Punctuation and decimal points are part of the question: reusing
        // `QuickSearchText.normalized` would treat "10.5%" and "10 5%" as the
        // same text and could keep an old answer under an edited amount.
        return Self.queryIdentity(self.query) == Self.queryIdentity(query)
    }

    private static func queryIdentity(_ value: String) -> String {
        let folded = value
            .folding(
                options: [.widthInsensitive, .caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
        return folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - Environment handoff

    /// Receives the page's private-session flag from the tab view. The session
    /// itself is tab-scoped and outlives the collapsed rail, so this handoff
    /// is not tied to the rail's lifetime.
    func updatePagePrivacy(_ isPrivate: Bool) {
        if pagePrivate != isPrivate {
            pagePrivate = isPrivate
            revision &+= 1
        }
        recheckEnvironment()
    }

    /// Re-checks the current environment before a reopen/display. Pure
    /// reconciliation: it never submits or restarts a run.
    func revalidateEnvironment() {
        recheckEnvironment()
    }

    private func networkDidChange() {
        recheckEnvironment()
    }

    private func observeSettings(_ settings: AppSettings) {
        guard observedSettings !== settings else { return }
        observedSettings = settings
        settingsObservationToken &+= 1
        trackSettings(settings, token: settingsObservationToken)
    }

    private func trackSettings(_ settings: AppSettings, token: Int) {
        withObservationTracking {
            _ = settings.readerAutoSearchConsent
            _ = settings.aiProvider
            _ = settings.aiModel
            _ = settings.aiSearchModel
            _ = settings.aiSearchEnabled
            _ = settings.aiSearchUseWeb
            _ = settings.researchSearchProviders
            _ = settings.researchParallelMCPEnabled
            _ = settings.customAIProviders
            _ = InterestController.shared.privateReading
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.settingsObservationToken == token else { return }
                self.recheckEnvironment()
                self.trackSettings(settings, token: token)
            }
        }
    }

    private var hasRetainedExternalState: Bool {
        sessionContext != nil
            || phase == .running
            || phase == .completed
            || phase == .failed
            || phase == .cancelled
            || phase == .invalidated
            || searchedWeb
            || requestedExternal
            || !candidates.isEmpty
            || !pages.isEmpty
            || !verifiedPoints.isEmpty
            || summary != nil
            || summaryEvidence != nil
    }

    /// Reconsiders current privacy, connectivity, consent epoch and
    /// configuration identity. Called from observers and repeated before any
    /// dispatch, event, delivery, retry or reopen.
    private func recheckEnvironment() {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        let settings = sessionContext?.settings ?? capturedSettings ?? observedSettings
        let online = networkSource.isOnline
        let effectivePrivate = pagePrivate
            || InterestController.shared.privateReading
            || (sessionContext?.isPrivate ?? false)

        if needsConsent {
            if let settings {
                let restriction = ReaderAutoSearchIntentDetector.liveRestriction(
                    query: query,
                    isPrivate: pagePrivate || InterestController.shared.privateReading,
                    isOnline: online
                )
                if restriction != nil
                    || settings.readerAutoSearchConsent != .notAsked
                {
                    needsConsent = false
                    revision &+= 1
                }
            }
            return
        }

        guard hasRetainedExternalState else { return }

        let restriction = ReaderAutoSearchIntentDetector.liveRestriction(
            query: query,
            isPrivate: effectivePrivate,
            isOnline: online
        )
        if let restriction {
            applyLiveRestriction(restriction)
            return
        }

        if let capturedIdentity = capturedConfigurationIdentity,
           let settings {
            let currentIdentity = ReaderAutoSearchRuntime.configurationIdentity(
                for: settings
            )
            if currentIdentity != capturedIdentity {
                if phase == .invalidated, reason == .configurationChanged {
                    return
                }
                invalidateForConfigurationChange()
                return
            }
        }

        guard let settings else {
            if phase == .invalidated, localOnlyReason == .offline, online {
                restoreAfterOffline()
            }
            return
        }

        let authorization = authorizationCenter.authorization(
            settings: settings,
            extraPrivate: effectivePrivate
        )
        if !authorization.isGranted
            || !settings.readerAutoSearchConsent.allowsExternalDispatch
        {
            if phase == .localOnly, localOnlyReason == .notAuthorized { return }
            if phase == .invalidated,
               localOnlyReason == .notAuthorized,
               reason == nil {
                return
            }
            invalidateExternal(reason: .notAuthorized)
            return
        }
        if let capturedConsentEpoch,
           settings.readerAutoSearchConsentEpoch != capturedConsentEpoch {
            if phase == .localOnly, localOnlyReason == .notAuthorized { return }
            if phase == .invalidated,
               localOnlyReason == .notAuthorized,
               reason == nil {
                return
            }
            invalidateExternal(reason: .notAuthorized)
            return
        }
        if phase == .invalidated, reason == .configurationChanged {
            return
        }
        if phase == .invalidated, localOnlyReason == .offline {
            restoreAfterOffline()
            return
        }
        if phase == .localOnly, localOnlyReason == .offline {
            restoreAfterOffline()
            return
        }
    }

    private func applyLiveRestriction(_ restriction: ReaderAutoSearchLocalOnlyReason) {
        switch phase {
        case .idle:
            return
        case .localOnly:
            // A deliberate local-only consent is not replaced by a transient
            // network restriction.
            if localOnlyReason == .notAuthorized { return }
            if localOnlyReason != restriction {
                localOnlyReason = restriction
                notes = [note(for: restriction)]
                reason = nil
                revision &+= 1
            }
        case .invalidated:
            if localOnlyReason != restriction || reason != nil {
                localOnlyReason = restriction
                notes = [note(for: restriction)]
                reason = nil
                revision &+= 1
            }
        case .running, .completed, .cancelled, .failed:
            invalidateExternal(reason: restriction)
        }
    }

    private func restoreAfterOffline() {
        guard networkSource.isOnline else { return }
        let effectivePrivate = pagePrivate
            || InterestController.shared.privateReading
            || (sessionContext?.isPrivate ?? false)
        let restriction = ReaderAutoSearchIntentDetector.liveRestriction(
            query: query,
            isPrivate: effectivePrivate,
            isOnline: true
        )
        if let restriction {
            applyLiveRestriction(restriction)
            return
        }
        guard let settings = sessionContext?.settings ?? capturedSettings else { return }
        guard settings.readerAutoSearchConsent.allowsExternalDispatch else {
            invalidateExternal(reason: .notAuthorized)
            return
        }
        if let capturedConsentEpoch,
           settings.readerAutoSearchConsentEpoch != capturedConsentEpoch {
            invalidateExternal(reason: .notAuthorized)
            return
        }
        let authorization = authorizationCenter.authorization(
            settings: settings,
            extraPrivate: effectivePrivate
        )
        guard authorization.isGranted else {
            invalidateExternal(reason: .notAuthorized)
            return
        }
        if let capturedIdentity = capturedConfigurationIdentity {
            guard ReaderAutoSearchRuntime.configurationIdentity(for: settings)
                    == capturedIdentity
            else {
                invalidateForConfigurationChange()
                return
            }
        }
        phase = .idle
        stage = .idle
        localOnlyReason = nil
        notes = []
        reason = nil
        failure = nil
        searchedWeb = false
        requestedExternal = false
        summaryOutcome = .notAttempted
        summaryFailure = nil
        deliveryStage = nil
        verifiedPoints = []
        deliveryError = nil
        revision &+= 1
    }

    // MARK: - Actions

    func submit(
        query rawQuery: String,
        settings: AppSettings,
        isPrivate: Bool,
        localResults: [ReaderAutoSearchLocalResult]
    ) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        stop(preserveResults: false)
        query = trimmed
        capturedSettings = nil
        capturedConfigurationIdentity = nil
        capturedConsentEpoch = nil
        revision &+= 1
        guard !trimmed.isEmpty else { return }

        observeSettings(settings)
        capturedSettings = settings

        let effectivePrivate = isPrivate
            || InterestController.shared.privateReading
            || pagePrivate
        let online = networkSource.isOnline
        if let restriction = ReaderAutoSearchIntentDetector.liveRestriction(
            query: trimmed,
            isPrivate: effectivePrivate,
            isOnline: online
        ) {
            needsConsent = false
            let granted = settings.readerAutoSearchConsent == .granted
            requestedExternal = granted
            phase = .localOnly
            localOnlyReason = restriction
            notes = [note(for: restriction)]
            reason = nil
            searchedWeb = false
            summaryPossible = false
            return
        }

        switch settings.readerAutoSearchConsent {
        case .notAsked:
            // The first prompt is explicit and lives in the side window; no
            // dispatch happens until the reader answers it.
            needsConsent = true
            requestedExternal = false
            return
        case .off, .localOnly:
            // A deliberate local-only choice never starts a session and never
            // touches the key vault.
            needsConsent = false
            requestedExternal = false
            phase = .localOnly
            localOnlyReason = .notAuthorized
            notes = [.localOnly]
            return
        case .granted:
            requestedExternal = true
        }

        needsConsent = false
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: isPrivate,
            authorizationCenter: authorizationCenter
        )
        summaryPossible = runtime.summaryPossible
        let identity = ReaderAutoSearchRuntime.configurationIdentity(for: settings)
        capturedConfigurationIdentity = identity
        capturedConsentEpoch = settings.readerAutoSearchConsentEpoch
        let service = makeService?(settings, isPrivate, localResults)
            ?? runtime.makeService(localResults: localResults)
        sessionContext = SessionContext(
            runtime: runtime,
            service: service,
            settings: settings,
            isPrivate: isPrivate || InterestController.shared.privateReading,
            configurationIdentity: identity
        )
        summaryOutcome = .notAttempted
        summaryFailure = nil
        isRetryingSummary = false
        reason = nil
        deliveryStage = nil
        verifiedPoints = []

        phase = .running
        searchedWeb = true
        generation &+= 1
        let capturedGeneration = generation
        let token = trimmed
        let runID = UUID()
        activeRunID = runID
        activeRunAuthorizationEpoch = nil
        deliveryValidator = nil
        pendingDeliveries = []
        acceptingDeliveries = true
        deliveryEvidenceSeen = false
        deliveryFrozen = false

        task = Task { [weak self] in
            let events = service.run(
                query: token,
                runID: runID,
                onDelivery: { [weak self] delivery in
                    self?.receiveDelivery(
                        delivery,
                        generation: capturedGeneration,
                        runID: runID
                    )
                }
            )
            for await event in events {
                guard let self,
                      !Task.isCancelled,
                      self.generation == capturedGeneration
                else { return }
                self.recheckEnvironment()
                guard !Task.isCancelled, self.generation == capturedGeneration else {
                    return
                }
                self.apply(event)
            }
            guard let self,
                  !Task.isCancelled,
                  self.generation == capturedGeneration
            else { return }
            if self.phase == .running {
                // The stream closes without an `.ended` only when the consumer
                // was torn down; do not present that as a completed answer.
                self.phase = .cancelled
                self.readingProgress = nil
                self.deliveryStage = nil
                self.verifiedPoints = []
                self.acceptingDeliveries = false
                self.reason = nil
            }
        }
    }

    /// Starts an evidence-only summary retry for the current open session.
    ///
    /// Returns `false` without dispatching when anything invalidated the
    /// snapshot (closed rail, query change, privacy, consent epoch, offline,
    /// settings change, or an outcome that cannot improve without new pages).
    /// The UI may show the previous candidates and pages untouched.
    @discardableResult
    func retrySummary(settings: AppSettings, isPrivate: Bool) -> Bool {
        recheckEnvironment()
        guard canRetrySummary,
              let session = sessionContext,
              let snapshot = summaryEvidence,
              session.settings === settings,
              session.isPrivate == isPrivate,
              ReaderAutoSearchIntentDetector.liveRestriction(
                query: snapshot.originalQuery,
                isPrivate: isPrivate || pagePrivate || InterestController.shared.privateReading,
                isOnline: networkSource.isOnline
              ) == nil
        else { return false }

        isRetryingSummary = true
        readingProgress = nil
        stage = .summary
        reason = nil
        deliveryStage = nil
        verifiedPoints = []
        acceptingDeliveries = false
        pendingDeliveries = []
        // The web phase is already settled; only the summary slot is busy.
        // Keeping `.completed` lets the UI leave the candidate list untouched
        // and show a summary-specific progress state.
        generation &+= 1
        let capturedGeneration = generation
        let service = session.service
        revision &+= 1
        task = Task { [weak self] in
            let result = await service.retrySummary(snapshot: snapshot)
            guard let self,
                  !Task.isCancelled,
                  self.generation == capturedGeneration
            else { return }
            self.recheckEnvironment()
            guard !Task.isCancelled, self.generation == capturedGeneration else {
                return
            }
            self.applyRetry(result)
        }
        return true
    }

    /// Stops the current run or summary retry. `preserveResults` keeps an
    /// authorized, already-arrived list when the rail merely closes or the
    /// reader stops the run; `false` returns to idle.
    func cancel(preserveResults: Bool = true) {
        if needsConsent {
            reset()
            return
        }
        let wasRunning = phase == .running
        let wasRetrying = isRetryingSummary
        let hadSummary = summary != nil
        stop(preserveResults: preserveResults)
        guard preserveResults else {
            capturedSettings = nil
            capturedConfigurationIdentity = nil
            capturedConsentEpoch = nil
            return
        }
        if wasRunning || wasRetrying {
            phase = .cancelled
            stage = .completed
            readingProgress = nil
            failure = nil
            reason = nil
            deliveryStage = nil
            summaryEvidence = nil
            if hadSummary, let summary {
                self.summary = summary
                verifiedPoints = summary.points
                summaryOutcome = .success
                summaryFailure = nil
            } else {
                summary = nil
                verifiedPoints = []
                summaryOutcome = .notAttempted
                summaryFailure = nil
            }
            revision &+= 1
        }
        // An ordinary close after completion keeps the completed display and
        // content, while `stop` already removed the retry snapshot/context.
    }

    /// Query edit: nothing from the old query may survive.
    func reset() {
        stop(preserveResults: false)
        query = ""
        needsConsent = false
        requestedExternal = false
        capturedSettings = nil
        capturedConfigurationIdentity = nil
        capturedConsentEpoch = nil
        reason = nil
        deliveryStage = nil
        verifiedPoints = []
        revision &+= 1
    }

    /// Permission or privacy changed. External results and the summary are no
    /// longer valid, while the local rows live elsewhere and stay visible.
    func invalidateExternal() {
        invalidateExternal(reason: .notAuthorized)
    }

    /// Precise invalidation reason: `.offline`, `.privateContent`,
    /// `.notAuthorized`, etc. One-shot cancellation, generation advance,
    /// pending-consent clear and external-content removal.
    func invalidateExternal(reason: ReaderAutoSearchLocalOnlyReason) {
        stop(preserveResults: false)
        needsConsent = false
        requestedExternal = false
        phase = .invalidated
        localOnlyReason = reason
        notes = [note(for: reason)]
        self.reason = nil
        deliveryStage = nil
        verifiedPoints = []
        summaryOutcome = .notAttempted
        summaryFailure = nil
        failure = nil
        revision &+= 1
    }

    private func invalidateForConfigurationChange() {
        guard hasRetainedExternalState else { return }
        stop(preserveResults: false)
        needsConsent = false
        requestedExternal = false
        phase = .invalidated
        reason = .configurationChanged
        localOnlyReason = nil
        notes = []
        deliveryStage = nil
        verifiedPoints = []
        summaryOutcome = .notAttempted
        summaryFailure = nil
        failure = nil
        revision &+= 1
    }

    // MARK: - H2 delivery

    private func bindDeliveryEpoch(_ epoch: Int) {
        guard acceptingDeliveries,
              let runID = activeRunID,
              activeRunAuthorizationEpoch == nil
        else { return }
        activeRunAuthorizationEpoch = epoch
        deliveryValidator = ReaderSearchDeliveryValidator(
            runID: runID,
            authorizationEpoch: epoch
        )
        let buffered = pendingDeliveries
        pendingDeliveries = []
        for delivery in buffered {
            receiveDelivery(delivery, generation: generation, runID: runID)
        }
    }

    private func receiveDelivery(
        _ delivery: ReaderSearchDelivery,
        generation captured: Int,
        runID: UUID
    ) {
        guard !Task.isCancelled,
              captured == generation,
              acceptingDeliveries,
              activeRunID == runID,
              delivery.runID == runID
        else { return }
        recheckEnvironment()
        guard !Task.isCancelled, captured == generation, acceptingDeliveries else {
            return
        }
        guard let epoch = activeRunAuthorizationEpoch else {
            guard pendingDeliveries.count < 16 else {
                terminateForProtocolError(.frameTooLarge)
                return
            }
            pendingDeliveries.append(delivery)
            return
        }
        guard delivery.authorizationEpoch == epoch else { return }
        guard var validator = deliveryValidator else { return }
        let outcome = validator.receive(delivery)
        deliveryValidator = validator
        switch outcome {
        case .ignored:
            return
        case .rejected(let error):
            terminateForProtocolError(error)
        case .accepted:
            applyAcceptedDelivery(delivery, validator: validator)
        }
    }

    private func applyAcceptedDelivery(
        _ delivery: ReaderSearchDelivery,
        validator: ReaderSearchDeliveryValidator
    ) {
        var changed = false
        switch delivery.kind {
        case .stage(let stage):
            deliveryStage = stage
            self.stage = .summary
            changed = true
        case .candidatePatch(let batch):
            candidates = batch.candidates
            providers = batch.providers
            failures = batch.failures
            searchedWeb = true
            if self.stage == .idle
                || self.stage == .authorization
                || self.stage == .search {
                self.stage = .search
            }
            changed = true
        case .evidenceReplaced(_):
            deliveryEvidenceSeen = true
            deliveryFrozen = false
            summaryEvidence = nil
            stage = .summary
            changed = true
        case .evidenceFrozen:
            deliveryEvidenceSeen = true
            deliveryFrozen = true
            summaryEvidence = validator.frozenSnapshot
            stage = .summary
            changed = true
        case .verifiedUnit(_):
            deliveryStage = .verifying
            verifiedPoints = validator.verifiedPoints
            stage = .summary
            changed = true
        case .complete(let summary):
            stage = .summary
            deliveryStage = nil
            let previousSummary = self.summary
            let previousPoints = verifiedPoints
            self.summary = summary
            verifiedPoints = summary.points
            summaryOutcome = .success
            summaryFailure = nil
            reason = nil
            if let frozen = validator.frozenSnapshot {
                summaryEvidence = frozen
            }
            changed = previousSummary != summary || previousPoints != verifiedPoints
        case .ended(_):
            acceptingDeliveries = false
            pendingDeliveries = []
            deliveryStage = nil
            if let summary = summary {
                verifiedPoints = summary.points
            } else {
                verifiedPoints = []
            }
            changed = true
        }
        if changed {
            revision &+= 1
        }
    }

    private func terminateForProtocolError(_ error: ReaderSearchDeliveryError) {
        task?.cancel()
        task = nil
        generation &+= 1
        sessionContext?.service.invalidateRun()
        sessionContext = nil
        acceptingDeliveries = false
        pendingDeliveries = []
        deliveryValidator = nil
        activeRunID = nil
        activeRunAuthorizationEpoch = nil
        deliveryStage = nil
        verifiedPoints = []
        summary = nil
        summaryEvidence = nil
        readingProgress = nil
        isRetryingSummary = false
        // A protocol/delivery failure stops only the summary. Keep the real
        // failure category in memory and keep the web candidates/pages that
        // were already valid; feedback must not misreport the web search.
        summaryOutcome = .validation
        summaryFailure = ReaderAutoSearchSummaryFailure(
            outcome: .validation,
            code: "protocol"
        )
        reason = nil
        deliveryEvidenceSeen = false
        deliveryFrozen = false
        deliveryError = error
        failure = ReaderAutoSearchFailure(.unexpected)
        phase = .failed
        stage = .completed
        revision &+= 1
    }

    // MARK: - Events

    private func apply(_ event: ReaderAutoSearchEvent) {
        switch event {
        case .authorization(let authorization):
            stage = .authorization
            bindDeliveryEpoch(authorization.epoch)
        case .authorizationLost:
            dropExternalResults()
            notes = unique(notes + [.notAuthorized])
            reason = nil
            deliveryStage = nil
            verifiedPoints = []
        case .intent(let intent):
            self.intent = intent
        case .local:
            break
        case .candidates(let batch):
            stage = .search
            candidates = batch.candidates
            providers = batch.providers
            failures = batch.failures
            candidatesAreFinal = batch.isFinal
            searchedWeb = true
        case .reading(let dispatched, let total):
            stage = .read
            readingProgress = ReadingProgress(dispatched: dispatched, total: total)
        case .pages(let pages):
            stage = .read
            self.pages = pages
            readingProgress = nil
            if let validator = deliveryValidator, deliveryEvidenceSeen {
                summaryEvidence = validator.frozenSnapshot
            } else {
                summaryEvidence = nil
            }
        case .summaryEvidence(let evidence):
            stage = .summary
            if let validator = deliveryValidator, deliveryEvidenceSeen {
                summaryEvidence = validator.frozenSnapshot
            } else {
                summaryEvidence = evidence
            }
        case .summary(let summary):
            stage = .summary
            if self.summary == summary, verifiedPoints == summary.points {
                return
            }
            self.summary = summary
            verifiedPoints = summary.points
            summaryOutcome = .success
            summaryFailure = nil
            reason = nil
            deliveryStage = nil
        case .ended(let end):
            let changed = apply(end)
            if changed { revision &+= 1 }
            return
        }
        revision &+= 1
    }

    private func applyRetry(_ result: ReaderAutoSearchSummaryRetryResult) {
        isRetryingSummary = false
        readingProgress = nil
        stage = .summary
        deliveryStage = nil
        reason = result.summary == nil ? result.reason : nil
        if result.authorizationLost {
            dropExternalResults()
            notes = [.notAuthorized]
            localOnlyReason = .notAuthorized
            phase = .invalidated
            self.reason = nil
            revision &+= 1
            return
        }
        if result.summary != nil || result.outcome == .noInsight {
            summary = result.summary
            verifiedPoints = result.summary?.points ?? []
            summaryOutcome = result.summary == nil ? .noInsight : .success
            summaryFailure = nil
            if result.summary != nil { reason = nil }
            notes = resolvedNotes(notes + result.notes)
        } else {
            verifiedPoints = []
            if let failure = result.failure {
                summaryOutcome = failure.outcome
                summaryFailure = failure
            } else if result.outcome != .notAttempted {
                summaryOutcome = result.outcome
            }
            notes = unique(notes + result.notes)
        }
        phase = .completed
        stage = .completed
        revision &+= 1
    }

    /// An abstention or a successful retry resolves any earlier transient
    /// summary error; it must not stay visible as the current problem.
    private func resolvedNotes(_ notes: [ReaderAutoSearchNote]) -> [ReaderAutoSearchNote] {
        unique(notes.filter { $0 != .summaryFailed })
    }

    private func apply(_ end: ReaderAutoSearchEnd) -> Bool {
        readingProgress = nil
        stage = .completed
        acceptingDeliveries = false
        pendingDeliveries = []
        switch end {
        case .completed(let completion):
            deliveryStage = nil
            searchedWeb = completion.searchedWeb
            notes = completion.diagnostics.notes
            if let summary {
                self.summary = summary
                verifiedPoints = summary.points
                summaryOutcome = .success
                summaryFailure = nil
                reason = nil
            } else {
                verifiedPoints = []
                summaryOutcome = completion.diagnostics.summaryOutcome
                summaryFailure = completion.diagnostics.summaryFailure
                reason = completion.diagnostics.reason
            }
            phase = .completed
            return true
        case .localOnly(let localReason):
            reason = nil
            localOnlyReason = localReason
            notes = unique(notes + [note(for: localReason)])
            phase = .localOnly
            verifiedPoints = []
            deliveryStage = nil
            if localReason == .notAuthorized
                || localReason == .privateContent
                || localReason == .offline {
                searchedWeb = false
            }
            resetDeliveryState()
            return true
        case .cancelled:
            reason = nil
            phase = .cancelled
            deliveryStage = nil
            verifiedPoints = summary?.points ?? []
            acceptingDeliveries = false
            pendingDeliveries = []
            deliveryValidator = nil
            activeRunID = nil
            activeRunAuthorizationEpoch = nil
            deliveryEvidenceSeen = false
            deliveryFrozen = false
            return true
        case .invalidated:
            if phase == .invalidated,
               reason == .configurationChanged
                || localOnlyReason == .privateContent
                || localOnlyReason == .offline {
                return false
            }
            dropExternalResults()
            notes = [.notAuthorized]
            localOnlyReason = .notAuthorized
            reason = nil
            phase = .invalidated
            return true
        case .failed(let failure):
            reason = nil
            self.failure = failure
            phase = .failed
            deliveryStage = nil
            if summary == nil { verifiedPoints = [] }
            acceptingDeliveries = false
            pendingDeliveries = []
            deliveryValidator = nil
            activeRunID = nil
            activeRunAuthorizationEpoch = nil
            deliveryEvidenceSeen = false
            deliveryFrozen = false
            return true
        }
    }

    private func resetDeliveryState() {
        acceptingDeliveries = false
        pendingDeliveries = []
        deliveryValidator = nil
        activeRunID = nil
        activeRunAuthorizationEpoch = nil
        deliveryEvidenceSeen = false
        deliveryFrozen = false
        deliveryStage = nil
        verifiedPoints = []
    }

    private func dropExternalResults() {
        sessionContext?.service.invalidateRun()
        candidates = []
        providers = []
        failures = []
        pages = []
        summary = nil
        summaryEvidence = nil
        summaryOutcome = .notAttempted
        summaryFailure = nil
        isRetryingSummary = false
        sessionContext = nil
        stage = .idle
        candidatesAreFinal = true
        searchedWeb = false
        deliveryError = nil
        readingProgress = nil
        failure = nil
        reason = nil
        resetDeliveryState()
    }

    private func stop(preserveResults: Bool) {
        task?.cancel()
        task = nil
        generation &+= 1
        sessionContext?.service.invalidateRun()
        // A stopped session is closed for retry even when its visible results
        // are preserved for the reopened rail.
        sessionContext = nil
        summaryEvidence = nil
        isRetryingSummary = false
        acceptingDeliveries = false
        pendingDeliveries = []
        deliveryValidator = nil
        activeRunID = nil
        activeRunAuthorizationEpoch = nil
        deliveryEvidenceSeen = false
        deliveryFrozen = false
        deliveryStage = nil
        if !preserveResults {
            clearContent()
        }
    }

    private func clearContent() {
        phase = .idle
        candidates = []
        providers = []
        failures = []
        readingProgress = nil
        pages = []
        summary = nil
        summaryEvidence = nil
        summaryOutcome = .notAttempted
        summaryFailure = nil
        isRetryingSummary = false
        sessionContext = nil
        stage = .idle
        notes = []
        intent = nil
        localOnlyReason = nil
        searchedWeb = false
        deliveryError = nil
        candidatesAreFinal = false
        summaryPossible = false
        failure = nil
        needsConsent = false
        requestedExternal = false
        reason = nil
        deliveryStage = nil
        verifiedPoints = []
        resetDeliveryState()
    }

    private func unique(_ notes: [ReaderAutoSearchNote]) -> [ReaderAutoSearchNote] {
        var result: [ReaderAutoSearchNote] = []
        for note in notes where !result.contains(note) {
            result.append(note)
        }
        return result
    }

    private func note(for reason: ReaderAutoSearchLocalOnlyReason) -> ReaderAutoSearchNote {
        switch reason {
        case .emptyQuery: return .localOnly
        case .privateContent: return .privateContent
        case .offline: return .offline
        case .notAuthorized: return .notAuthorized
        case .obviouslyLocal: return .localOnly
        case .automaticBudgetUnavailable: return .automaticBudgetUnavailable
        case .automaticQuotaUnavailable: return .automaticQuotaUnavailable
        case .noProviders: return .noProviders
        }
    }
}
