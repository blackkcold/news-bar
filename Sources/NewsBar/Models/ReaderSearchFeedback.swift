import Foundation

/// Known summary problems the UI is allowed to explain. Raw provider error
/// strings never enter this type; the caller maps fixed codes to one of these
/// cases before resolving feedback.
enum SummaryIssue: Equatable, Sendable, CaseIterable {
    case missingCredential
    case missingModel
    case identityChanged
    case quota
    case dispatchLimit
    case httpRejected
    case requestRejected
    case protocolViolation
}

/// The single status slot for reader search.
///
/// `resolve` is a pure mapping from plain values to one render value. It never
/// reads settings, the network, the key vault, or session objects, and it never
/// localizes. Call `ReaderSearchFeedbackCopy` for the exact localized copy.
enum ReaderSearchFeedback: Equatable, Sendable {
    enum Hint: Equatable, Sendable, CaseIterable {
        case askPermission
        case web
        case webAndSummary
        case openSelection
    }

    enum Progress: Equatable, Sendable, CaseIterable {
        case search
        case read
        case summary
        case supplement
        case verify
        case retry
    }

    enum Action: Equatable, Sendable, CaseIterable {
        case retrySummary
        case searchAgain
        case settings
    }

    enum Message: Equatable, Sendable, CaseIterable {
        case privateReading
        case localOnlySearch
        case localSearchOnly
        case offline
        case stoppedKept
        case webStopped
        case accessChanged
        case conflictSources
        case metricMismatch
        case noHits
        case noRelevantHits
        case searchTimeout
        case searchUnavailable
        case searchRateLimited
        case searchRejected
        case providerQuota
        case partialSources
        case searchInterrupted
        case searchLimit
        case dailySearchQuota
        case searchQuotaUnavailable
        case noProvider
        case insufficientText
        case outsideWindow
        case textMismatch
        case readTimeout
        case noIncrement
        case notConfigured
        case missingModel
        case providerUnavailable
        case missingCredential
        case settingsChanged
        case aiQuota
        case summaryLimit
        case summaryDisabled
        case summarySkipped
        case summaryAuthFailed
        case summaryRateLimited
        case summaryConnectionFailed
        case summaryTimeout
        case summaryFormatInvalid
        case summaryRequestRejected
        case summaryProtocolError
        case verificationFailed
    }

    /// Plain snapshot of the current query and session. It holds no session,
    /// page text, URL, or raw query. Callers fill `restriction` and
    /// `canSummarize` from `ReaderAutoSearchIntentDetector.liveRestriction` and
    /// `ReaderAutoSearchRuntime.summaryBlock(for:)` so this resolver never
    /// touches settings or credentials itself.
    struct Input {
        var isEmpty = false
        var isComposing = false
        var isCurrent = true
        var isActive = true
        var hasSelection = false
        var isQuestion = false

        var consent: ReaderAutoSearchConsent = .granted
        var restriction: ReaderAutoSearchLocalOnlyReason?
        var needsConsent = false
        var canSummarize = true
        var isPrivateContext = false

        var phase: ReaderAutoSearchSessionModel.Phase = .idle
        var stage: ReaderAutoSearchStage = .idle
        var deliveryStage: ReaderSearchDelivery.Stage?
        var isRetrying = false
        var hasAnswer = false
        var hasWebRows = false
        var hasResults = false

        var outcome: ReaderAutoSearchSummaryOutcome = .notAttempted
        var reason: ReaderAutoSearchReason?
        var notes: [ReaderAutoSearchNote] = []
        /// Sanitized provider failures for this session (provider id + fixed
        /// failure reason only; never query text, URLs or raw responses).
        var providerFailures: [SearchProviderFailure] = []
        var canRetry = false
        var localOnlyReason: ReaderAutoSearchLocalOnlyReason?
        var failureCode: ReaderAutoSearchFailure.Code?
        var summaryIssue: SummaryIssue?
    }

    case none
    case hint(Hint)
    case consent
    case progress(Progress)
    case answer
    case notice(Message, Action?)

    static func resolve(_ input: Input) -> Self {
        if input.isEmpty || input.isComposing || !input.isActive {
            return .none
        }
        if !input.isCurrent {
            // A stale session's answer, progress, or error must never cover
            // the text the reader is typing now.
            var fresh = input
            fresh.hasSelection = false
            fresh.needsConsent = false
            fresh.phase = .idle
            fresh.stage = .idle
            fresh.deliveryStage = nil
            fresh.isRetrying = false
            fresh.hasAnswer = false
            fresh.hasWebRows = false
            fresh.hasResults = false
            fresh.outcome = .notAttempted
            fresh.reason = nil
            fresh.notes = []
            fresh.providerFailures = []
            fresh.canRetry = false
            fresh.localOnlyReason = nil
            fresh.failureCode = nil
            fresh.summaryIssue = nil
            return resolveCurrent(fresh)
        }
        return resolveCurrent(input)
    }

    private static func resolveCurrent(_ input: Input) -> Self {
        // 2. Privacy, sensitive terms, explicit local intent, or offline.
        // Live restrictions win over consent, hints, and stale session text.
        if let restriction = input.restriction {
            switch restriction {
            case .privateContent:
                return .notice(input.isPrivateContext ? .privateReading : .localOnlySearch, nil)
            case .obviouslyLocal:
                return .notice(.localOnlySearch, nil)
            case .offline:
                return .notice(.offline, nil)
            case .notAuthorized:
                return .notice(.localSearchOnly, localSettingsAction(input))
            case .automaticBudgetUnavailable:
                return .notice(.dailySearchQuota, nil)
            case .automaticQuotaUnavailable:
                return .notice(.searchQuotaUnavailable, nil)
            case .noProviders:
                return .notice(.noProvider, .settings)
            case .emptyQuery:
                return .none
            }
        }

        // 3. The reader deliberately chose local-only, or turned the feature off.
        if input.consent == .off {
            return .notice(.localSearchOnly, nil)
        }
        if input.consent == .localOnly {
            return .notice(.localSearchOnly, .settings)
        }

        // 5. First explicit consent prompt. Never reached while restricted,
        // local-only, offline, private, composing, or empty.
        if input.needsConsent {
            return .consent
        }

        if input.isRetrying {
            return .progress(.retry)
        }

        switch input.phase {
        case .idle:
            return resolveIdle(input)
        case .running:
            return resolveRunning(input)
        case .completed:
            if input.hasAnswer { return .answer }
            return resolveCompleted(input)
        case .cancelled:
            return input.hasResults
                ? .notice(.stoppedKept, nil)
                : .notice(.webStopped, nil)
        case .invalidated:
            if input.reason == .configurationChanged {
                return .notice(.settingsChanged, .searchAgain)
            }
            return .notice(.accessChanged, nil)
        case .failed:
            switch input.failureCode {
            case .emptyQuery:
                return .none
            case .unexpected:
                if input.summaryIssue == .protocolViolation {
                    return .notice(.summaryProtocolError, nil)
                }
                return .notice(.searchInterrupted, nil)
            case .searchUnavailable, .none:
                // Prefer a proven global timeout, then the existing precise
                // provider/notes classification instead of flattening a
                // failed search into "unavailable".
                if input.notes.contains(.deadlineReached) {
                    return .notice(.searchTimeout, .searchAgain)
                }
                if let failure = providerFailureNotice(input.providerFailures) {
                    return .notice(failure.message, failure.action)
                }
                if input.notes.contains(.automaticQuotaUnavailable) {
                    return .notice(.searchQuotaUnavailable, nil)
                }
                if input.notes.contains(.automaticBudgetUnavailable) {
                    return .notice(.dailySearchQuota, nil)
                }
                if input.notes.contains(.noProviders) {
                    return .notice(.noProvider, .settings)
                }
                if input.notes.contains(.budgetExhausted) {
                    return .notice(.searchLimit, nil)
                }
                return .notice(.searchUnavailable, .searchAgain)
            }
        case .localOnly:
            return resolveLocalOnly(input)
        }
    }

    private static func resolveIdle(_ input: Input) -> Self {
        if input.hasSelection {
            return .hint(.openSelection)
        }
        switch input.consent {
        case .notAsked:
            return .hint(.askPermission)
        case .granted:
            return .hint(input.canSummarize ? .webAndSummary : .web)
        case .off, .localOnly:
            return .notice(.localSearchOnly, input.consent == .localOnly ? .settings : nil)
        }
    }

    private static func resolveRunning(_ input: Input) -> Self {
        switch input.stage {
        case .authorization, .search, .idle:
            return .progress(.search)
        case .read:
            return .progress(.read)
        case .summary:
            if let deliveryStage = input.deliveryStage {
                switch deliveryStage {
                case .checking, .supplementing:
                    return .progress(.supplement)
                case .generating:
                    return .progress(.summary)
                case .verifying:
                    return .progress(.verify)
                }
            }
            return .progress(.summary)
        case .completed:
            return .progress(.summary)
        }
    }

    private static func resolveLocalOnly(_ input: Input) -> Self {
        let reason = input.localOnlyReason ?? input.restriction ?? .notAuthorized
        switch reason {
        case .emptyQuery:
            return .none
        case .privateContent:
            return .notice(input.isPrivateContext ? .privateReading : .localOnlySearch, nil)
        case .offline:
            return .notice(.offline, nil)
        case .obviouslyLocal:
            return .notice(.localOnlySearch, nil)
        case .notAuthorized:
            return .notice(.localSearchOnly, localSettingsAction(input))
        case .automaticBudgetUnavailable:
            return .notice(.dailySearchQuota, nil)
        case .automaticQuotaUnavailable:
            return .notice(.searchQuotaUnavailable, nil)
        case .noProviders:
            return .notice(.noProvider, .settings)
        }
    }

    private static func resolveCompleted(_ input: Input) -> Self {
        if !input.hasWebRows {
            return resolveCompletedWithoutWebRows(input)
        }

        // 8. Valid web rows without a usable answer: source conflicts and
        // metric mismatches are more specific than generic body reasons
        // (including `.unsupportedDetail` and `.noEvidence`) and never offer a
        // retry action.
        if input.notes.contains(.conflictingSources) {
            return .notice(.conflictSources, nil)
        }
        if input.notes.contains(.metricMismatch) {
            return .notice(.metricMismatch, nil)
        }

        // 11. Web candidates exist, but there is no usable body or no evidence.
        if let reason = input.reason {
            switch reason {
            case .readTimeout:
                return .notice(.readTimeout, nil)
            case .tooShort, .insufficientText:
                return .notice(.insufficientText, nil)
            case .outsideWindow:
                return .notice(.outsideWindow, nil)
            case .subjectMismatch:
                return .notice(.textMismatch, nil)
            case .unsupportedDetail:
                return input.isQuestion ? .notice(.noIncrement, nil) : .none
            default:
                break
            }
        }
        if input.outcome == .noEvidence {
            return .notice(.insufficientText, nil)
        }

        // 12. Intentional abstention is not an error. It is a line only for
        // an explicit question; an ordinary topic just keeps its results.
        if input.outcome == .noInsight {
            guard input.isQuestion else { return .none }
            return .notice(.noIncrement, nil)
        }

        // 13. Configuration, quota, identity, and summary capability.
        if let reason = input.reason {
            switch reason {
            case .missingModel:
                return .notice(.missingModel, .settings)
            case .missingProvider:
                return .notice(.providerUnavailable, .settings)
            case .aiDisabled, .webSummaryDisabled, .navigation:
                return .none
            case .summaryDisabled:
                return .notice(.summaryDisabled, nil)
            case .configurationChanged:
                return .notice(.settingsChanged, .searchAgain)
            default:
                break
            }
        }

        if let issue = input.summaryIssue {
            switch issue {
            case .missingCredential:
                return .notice(.missingCredential, .settings)
            case .missingModel:
                return .notice(.missingModel, .settings)
            case .identityChanged:
                return .notice(.settingsChanged, .searchAgain)
            case .quota:
                return .notice(.aiQuota, nil)
            case .dispatchLimit:
                return .notice(.summaryLimit, nil)
            case .httpRejected:
                return .notice(.summaryAuthFailed, input.canRetry ? .retrySummary : .settings)
            case .requestRejected:
                return .notice(.summaryRequestRejected, nil)
            case .protocolViolation:
                return .notice(.summaryProtocolError, nil)
            }
        }

        switch input.outcome {
        case .configuration:
            return .notice(.notConfigured, .settings)
        case .skip:
            if input.notes.contains(.summaryQuota) {
                return .notice(.aiQuota, nil)
            }
            return .notice(.summarySkipped, nil)
        case .auth:
            return .notice(.summaryAuthFailed, input.canRetry ? .retrySummary : nil)
        case .rateLimit:
            return .notice(.summaryRateLimited, input.canRetry ? .retrySummary : nil)
        case .transport:
            return .notice(.summaryConnectionFailed, input.canRetry ? .retrySummary : nil)
        case .timeout:
            return .notice(.summaryTimeout, input.canRetry ? .retrySummary : nil)
        case .parse:
            return .notice(.summaryFormatInvalid, input.canRetry ? .retrySummary : nil)
        case .validation:
            return .notice(.verificationFailed, input.canRetry ? .retrySummary : nil)
        case .success:
            // Success without a verified, quoted point must never render as a
            // confident answer.
            return .notice(.verificationFailed, input.canRetry ? .retrySummary : nil)
        case .notAttempted, .noEvidence, .noInsight:
            if !input.providerFailures.isEmpty {
                return .notice(.partialSources, nil)
            }
            return .none
        }
    }

    private static func resolveCompletedWithoutWebRows(_ input: Input) -> Self {
        if let reason = input.reason {
            switch reason {
            case .noHits:
                return .notice(.noHits, nil)
            case .noRelevantHits:
                return .notice(.noRelevantHits, nil)
            default:
                break
            }
        }

        // A proven global phase timeout is not hidden by historical provider
        // failures from an earlier query/provider in the same run.
        if input.reason == .searchTimeout || input.notes.contains(.deadlineReached) {
            return .notice(.searchTimeout, .searchAgain)
        }

        if let failure = providerFailureNotice(input.providerFailures) {
            return .notice(failure.message, failure.action)
        }

        if let reason = input.reason {
            switch reason {
            case .noHits, .noRelevantHits:
                break
            case .searchTimeout:
                return .notice(.searchTimeout, .searchAgain)
            case .missingModel:
                return .notice(.missingModel, .settings)
            case .missingProvider:
                return .notice(.providerUnavailable, .settings)
            case .configurationChanged:
                return .notice(.settingsChanged, .searchAgain)
            case .aiDisabled, .webSummaryDisabled, .navigation:
                return .none
            case .summaryDisabled:
                return .notice(.summaryDisabled, nil)
            case .readTimeout:
                return .notice(.readTimeout, nil)
            case .tooShort, .insufficientText:
                return .notice(.insufficientText, nil)
            case .outsideWindow:
                return .notice(.outsideWindow, nil)
            case .subjectMismatch:
                return .notice(.textMismatch, nil)
            case .unsupportedDetail:
                return input.isQuestion ? .notice(.noIncrement, nil) : .none
            }
        }

        if input.notes.contains(.automaticQuotaUnavailable) {
            return .notice(.searchQuotaUnavailable, nil)
        }
        if input.notes.contains(.automaticBudgetUnavailable) {
            return .notice(.dailySearchQuota, nil)
        }
        if input.notes.contains(.deadlineReached) {
            return .notice(.searchTimeout, .searchAgain)
        }
        if input.notes.contains(.noProviders) {
            return .notice(.noProvider, .settings)
        }
        if input.notes.contains(.budgetExhausted) {
            return .notice(.searchLimit, nil)
        }
        if input.notes.contains(.searchUnavailable) {
            return .notice(.searchUnavailable, .searchAgain)
        }

        if let issue = input.summaryIssue {
            switch issue {
            case .missingCredential:
                return .notice(.missingCredential, .settings)
            case .missingModel:
                return .notice(.missingModel, .settings)
            case .identityChanged:
                return .notice(.settingsChanged, .searchAgain)
            case .quota:
                return .notice(.aiQuota, nil)
            case .dispatchLimit:
                return .notice(.summaryLimit, nil)
            case .httpRejected:
                return .notice(.summaryAuthFailed, input.canRetry ? .retrySummary : .settings)
            case .requestRejected:
                return .notice(.summaryRequestRejected, nil)
            case .protocolViolation:
                return .notice(.summaryProtocolError, nil)
            }
        }

        switch input.outcome {
        case .auth:
            return .notice(.summaryAuthFailed, input.canRetry ? .retrySummary : nil)
        case .rateLimit:
            return .notice(.summaryRateLimited, input.canRetry ? .retrySummary : nil)
        case .transport:
            return .notice(.summaryConnectionFailed, input.canRetry ? .retrySummary : nil)
        case .timeout:
            return .notice(.summaryTimeout, input.canRetry ? .retrySummary : nil)
        case .parse:
            return .notice(.summaryFormatInvalid, input.canRetry ? .retrySummary : nil)
        case .validation:
            return .notice(.verificationFailed, input.canRetry ? .retrySummary : nil)
        case .configuration:
            return .notice(.notConfigured, .settings)
        case .skip:
            if input.notes.contains(.summaryQuota) {
                return .notice(.aiQuota, nil)
            }
            return .notice(.summarySkipped, nil)
        case .notAttempted, .noEvidence, .noInsight, .success:
            if input.notes.contains(.noResults) || input.outcome == .success {
                return .notice(.noHits, nil)
            }
            return .none
        }
    }

    private static func localSettingsAction(_ input: Input) -> Action? {
        input.consent == .localOnly ? .settings : nil
    }

    /// Maps typed provider failures to one sanitized, actionable status.
    /// Temporary failures offer a retry; cooldown/quota/rejection do not
    /// invite an immediate repeat; an unfilled provider configuration points
    /// to the real search settings.
    private static func providerFailureNotice(
        _ failures: [SearchProviderFailure]
    ) -> (message: Message, action: Action?)? {
        guard !failures.isEmpty else { return nil }
        let reasons = failures.map(\.reason)
        if reasons.contains(.automaticDailyCap) {
            return (.dailySearchQuota, nil)
        }
        if reasons.contains(.automaticQuotaUnavailable) {
            return (.searchQuotaUnavailable, nil)
        }
        if reasons.contains(.budgetExhausted) || reasons.contains(.attemptLimit) {
            return (.searchLimit, nil)
        }
        if reasons.allSatisfy({ $0 == .disabled || $0 == .missingKey }) {
            return (.noProvider, .settings)
        }
        if reasons.allSatisfy({ $0 == .emptyResults }) {
            return (.noHits, nil)
        }
        let temporary: (SearchFailureReason) -> Bool = { reason in
            switch reason {
            case .server(let status):
                return (500...599).contains(status)
            case .timeout, .transport, .malformedResponse:
                return true
            default:
                return false
            }
        }
        if reasons.contains(where: temporary) {
            if reasons.allSatisfy({ $0 == .timeout }) {
                return (.searchTimeout, .searchAgain)
            }
            return (.searchUnavailable, .searchAgain)
        }
        if reasons.contains(.quotaExhausted) {
            return (.providerQuota, nil)
        }
        let rateLimited: (SearchFailureReason) -> Bool = { reason in
            switch reason {
            case .rateLimited, .coolingDown:
                return true
            default:
                return false
            }
        }
        if reasons.contains(where: rateLimited) {
            return (.searchRateLimited, nil)
        }
        let rejected: (SearchFailureReason) -> Bool = { reason in
            switch reason {
            case .authRejected, .forbidden, .missingKey, .disabled,
                 .emptyQuery, .server:
                return true
            default:
                return false
            }
        }
        if reasons.contains(where: rejected) {
            return (.searchRejected, nil)
        }
        return (.searchUnavailable, .searchAgain)
    }
}

/// Localized copy and action labels for `ReaderSearchFeedback`. Keeping the
/// text beside the resolver makes every enum case reachable from both language
/// tables and easy to test without constructing a view.
enum ReaderSearchFeedbackCopy {
    static func placeholder(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.query", language: language)
    }

    static func messageKey(for message: ReaderSearchFeedback.Message) -> String {
        switch message {
        case .privateReading: return "reader.quickSearch.auto.private"
        case .localOnlySearch: return "reader.quickSearch.auto.localIntent"
        case .localSearchOnly: return "reader.quickSearch.auto.localOnlyKept"
        case .offline: return "reader.quickSearch.auto.offline"
        case .stoppedKept: return "reader.quickSearch.auto.summary.cancelled"
        case .webStopped: return "reader.quickSearch.auto.feedback.webStopped"
        case .accessChanged: return "reader.quickSearch.auto.invalidated"
        case .conflictSources: return "reader.quickSearch.auto.insight.conflict"
        case .metricMismatch: return "reader.quickSearch.auto.insight.metricMismatch"
        case .noHits: return "reader.quickSearch.auto.feedback.noHits"
        case .noRelevantHits: return "reader.quickSearch.auto.empty"
        case .searchTimeout: return "reader.quickSearch.auto.feedback.searchTimeout"
        case .searchUnavailable: return "reader.quickSearch.auto.unavailable"
        case .searchRateLimited: return "reader.quickSearch.auto.feedback.searchRateLimited"
        case .searchRejected: return "reader.quickSearch.auto.feedback.searchRejected"
        case .providerQuota: return "reader.quickSearch.auto.feedback.providerQuota"
        case .partialSources: return "reader.quickSearch.auto.partial"
        case .searchInterrupted: return "reader.quickSearch.auto.feedback.searchInterrupted"
        case .searchLimit: return "reader.quickSearch.auto.feedback.searchLimit"
        case .dailySearchQuota: return "reader.quickSearch.auto.feedback.searchQuota"
        case .searchQuotaUnavailable: return "reader.quickSearch.auto.feedback.searchQuotaUnavailable"
        case .noProvider: return "reader.quickSearch.auto.noProviders"
        case .insufficientText: return "reader.quickSearch.auto.noEvidence"
        case .outsideWindow: return "reader.quickSearch.auto.feedback.outsideWindow"
        case .textMismatch: return "reader.quickSearch.auto.feedback.textMismatch"
        case .readTimeout: return "reader.quickSearch.auto.feedback.readTimeout"
        case .noIncrement: return "reader.quickSearch.auto.feedback.noIncrement"
        case .notConfigured: return "reader.quickSearch.auto.feedback.notConfigured"
        case .missingModel: return "reader.quickSearch.auto.feedback.missingModel"
        case .providerUnavailable: return "reader.quickSearch.auto.summary.settingsNeeded"
        case .missingCredential: return "reader.quickSearch.auto.summary.noKey"
        case .settingsChanged: return "reader.quickSearch.auto.feedback.settingsChanged"
        case .aiQuota: return "reader.quickSearch.auto.summaryQuota"
        case .summaryLimit: return "reader.quickSearch.auto.feedback.summaryLimit"
        case .summaryDisabled: return "reader.quickSearch.auto.feedback.summaryDisabled"
        case .summarySkipped: return "reader.quickSearch.auto.summary.skipped"
        case .summaryAuthFailed: return "reader.quickSearch.auto.feedback.authFailed"
        case .summaryRateLimited: return "reader.quickSearch.auto.summary.rateLimited"
        case .summaryConnectionFailed: return "reader.quickSearch.auto.summary.networkFailed"
        case .summaryTimeout: return "reader.quickSearch.auto.summary.timedOut"
        case .summaryFormatInvalid: return "reader.quickSearch.auto.summary.invalidReply"
        case .summaryRequestRejected: return "reader.quickSearch.auto.feedback.summaryRejected"
        case .summaryProtocolError: return "reader.quickSearch.auto.feedback.summaryProtocol"
        case .verificationFailed: return "reader.quickSearch.auto.feedback.verificationFailed"
        }
    }

    static func text(
        for message: ReaderSearchFeedback.Message,
        input: ReaderSearchFeedback.Input = ReaderSearchFeedback.Input(),
        language: AppLanguage
    ) -> String {
        if message == .summaryProtocolError {
            let key = input.hasWebRows
                ? "reader.quickSearch.auto.feedback.summaryProtocolKept"
                : "reader.quickSearch.auto.feedback.summaryProtocol"
            return L10n.string(key, language: language)
        }
        return L10n.string(messageKey(for: message), language: language)
    }

    static func actionTitle(for action: ReaderSearchFeedback.Action, language: AppLanguage) -> String {
        switch action {
        case .retrySummary:
            return L10n.string("reader.quickSearch.auto.summary.retry", language: language)
        case .searchAgain:
            return L10n.string("reader.quickSearch.retry", language: language)
        case .settings:
            return L10n.string("reader.quickSearch.auto.summary.settings", language: language)
        }
    }

    static func text(
        for feedback: ReaderSearchFeedback,
        input: ReaderSearchFeedback.Input = ReaderSearchFeedback.Input(),
        language: AppLanguage
    ) -> String {
        switch feedback {
        case .none, .answer:
            return ""
        case .hint(let hint):
            return hintText(hint, input: input, language: language)
        case .consent:
            return consentTitle(language)
        case .progress(let progress):
            return progressText(progress, input: input, language: language)
        case .notice(let message, _):
            return text(for: message, input: input, language: language)
        }
    }

    static func hintText(
        _ hint: ReaderSearchFeedback.Hint,
        input: ReaderSearchFeedback.Input,
        language: AppLanguage
    ) -> String {
        switch hint {
        case .askPermission:
            return L10n.string("reader.quickSearch.auto.hint.ask", language: language)
        case .web:
            return L10n.string("reader.quickSearch.auto.hint.web", language: language)
        case .webAndSummary:
            return L10n.string("reader.quickSearch.auto.hint", language: language)
        case .openSelection:
            if input.consent == .notAsked {
                return L10n.string("reader.quickSearch.auto.hint.openChoose", language: language)
            }
            return L10n.string("reader.quickSearch.auto.hint.open", language: language)
        }
    }

    static func progressText(
        _ progress: ReaderSearchFeedback.Progress,
        input: ReaderSearchFeedback.Input,
        language: AppLanguage
    ) -> String {
        switch progress {
        case .search:
            return L10n.string("reader.quickSearch.auto.searching", language: language)
        case .read:
            return L10n.string("reader.quickSearch.auto.reading", language: language)
        case .summary:
            return L10n.string("reader.quickSearch.auto.summarizing", language: language)
        case .supplement:
            if let stage = input.deliveryStage {
                switch stage {
                case .checking:
                    return L10n.string("reader.quickSearch.auto.progress.checking", language: language)
                case .supplementing, .generating, .verifying:
                    return L10n.string("reader.quickSearch.auto.progress.supplement", language: language)
                }
            }
            return L10n.string("reader.quickSearch.auto.progress.supplement", language: language)
        case .verify:
            return L10n.string("reader.quickSearch.auto.progress.verify", language: language)
        case .retry:
            return L10n.string("reader.quickSearch.auto.summary.retrying", language: language)
        }
    }

    static func consentTitle(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.consent.title", language: language)
    }

    static func consentBody(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.consent.body", language: language)
    }

    static func consentAllowTitle(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.consent.allow", language: language)
    }

    static func consentLocalOnlyTitle(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.consent.localOnly", language: language)
    }

    static func cancelTitle(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.cancel", language: language)
    }

    /// Help text and accessibility label for the submit/stop circle. When
    /// consent is still `.notAsked`, both say "Choose whether to search the
    /// web", never that a web search has already started.
    static func submitHelp(
        input: ReaderSearchFeedback.Input,
        language: AppLanguage
    ) -> String {
        if input.isRetrying || input.phase == .running {
            return L10n.string("reader.quickSearch.auto.cancel", language: language)
        }
        if input.restriction != nil {
            return L10n.string("reader.quickSearch.auto.submit.localOnly", language: language)
        }
        switch input.consent {
        case .notAsked:
            return L10n.string("reader.quickSearch.auto.submit.choose", language: language)
        case .off, .localOnly:
            return L10n.string("reader.quickSearch.auto.submit.localOnly", language: language)
        case .granted:
            if input.isEmpty || input.isComposing {
                return L10n.string("reader.quickSearch.auto.submit.empty", language: language)
            }
            return L10n.string("reader.quickSearch.auto.submitHelp", language: language)
        }
    }

    static func returnToSummaryShort(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.return.short", language: language)
    }

    static func returnToSummaryLabel(_ language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.auto.return.label", language: language)
    }
}
