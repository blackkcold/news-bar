import Foundation

/// Hard ceilings for one automatic side-window search session.
///
/// Every number is a ceiling, not a target: the run stops early when the
/// evidence is already good enough. `totalDeadline` covers search, page
/// fetching and summary generation. The summary is inside the same absolute
/// deadline; no page or model dispatch may start, and no late answer may be
/// admitted, after it.
struct ReaderAutoSearchLimits: Sendable, Equatable {
    /// Query variants, including the original wording and any gap query.
    var maxQueries: Int = 3
    /// HTTP dispatches shared by all queries and all provider retries.
    var maxSearchDispatches: Int = 6
    /// Results requested from one provider call. Kept separate from the
    /// 24-candidate pool so a single request does not ask providers for the
    /// whole pool while later variants still have room to supplement it.
    var maxResultsPerSearch: Int = 8
    /// Distinct canonical URLs kept for presentation and page reading.
    var maxCandidates: Int = 24
    /// A single query may try two independent providers, never more.
    var maxProvidersPerQuery: Int = 2
    /// Successful page reads the summary may use.
    var targetReadPages: Int = 3
    /// Fetch attempts, including ones that fail or time out.
    var maxReadDispatches: Int = 5
    /// Page reads in flight at once.
    var readConcurrency: Int = 2
    /// Search + fetch deadline. Whatever was already collected is kept.
    var totalDeadline: TimeInterval = 15
    /// Part of `totalDeadline` kept free for the summary model call. Search and
    /// page reads may not run into this reserve, so a run that spends its whole
    /// fetch budget still has time to ask the model. The absolute deadline is
    /// unchanged; this only moves the phase cutoff earlier.
    var summaryReserve: TimeInterval = 6
    /// Prompt-sized characters per read page.
    var pageTextCharacters: Int = 6_000
    /// Publisher diversity while ordering candidates.
    var maxPerDomain: Int = 2
    /// Model dispatches for the summary, including one repair/fallback call.
    var maxSummaryDispatches: Int = 2

    static let standard = ReaderAutoSearchLimits()

    /// Clamps every value so an injected test limit cannot produce an
    /// unbounded run. A zero query/fetch budget stays zero.
    var normalized: ReaderAutoSearchLimits {
        var copy = self
        copy.maxQueries = max(0, min(maxQueries, 3))
        copy.maxSearchDispatches = max(0, min(maxSearchDispatches, 6))
        copy.maxResultsPerSearch = max(1, min(maxResultsPerSearch, 8))
        copy.maxCandidates = max(0, min(maxCandidates, 24))
        copy.maxProvidersPerQuery = max(1, min(maxProvidersPerQuery, 2))
        copy.targetReadPages = max(0, min(targetReadPages, 3))
        copy.maxReadDispatches = max(0, min(maxReadDispatches, 5))
        copy.readConcurrency = max(1, min(readConcurrency, 2))
        copy.totalDeadline = min(max(0, totalDeadline), 15)
        copy.summaryReserve = min(max(0, summaryReserve), copy.totalDeadline)
        copy.pageTextCharacters = max(200, min(pageTextCharacters, 8_000))
        copy.maxPerDomain = max(1, maxPerDomain)
        copy.maxSummaryDispatches = max(0, min(maxSummaryDispatches, 2))
        return copy
    }
}

/// What the user has currently allowed the side window to do.
///
/// The epoch is the revocation seam: a run captures the epoch when it starts
/// and every later phase must still see the same granted epoch. Revoking and
/// granting again therefore does not resurrect a run that started before the
/// change. The UI owns the value; this service never reads settings itself.
struct ReaderAutoSearchAuthorization: Sendable, Equatable {
    enum Status: String, Sendable, Equatable {
        case granted
        case notGranted
    }

    var status: Status
    var epoch: Int

    init(status: Status = .notGranted, epoch: Int = 0) {
        self.status = status
        self.epoch = epoch
    }

    static let notGranted = ReaderAutoSearchAuthorization()

    static func granted(epoch: Int) -> ReaderAutoSearchAuthorization {
        ReaderAutoSearchAuthorization(status: .granted, epoch: epoch)
    }

    var isGranted: Bool { status == .granted }
}

/// Search wiring for automatic traffic.
///
/// An unattended side-window expansion follows the same rule as automatic
/// research: it may use providers that work without a key, and it never sends
/// a stored metered key. Manual research keeps its keyed routes.
struct ReaderAutoSearchSearchSettings: Sendable, Equatable {
    var enabledProviders: Set<SearchProviderID>
    /// Keys already loaded by the caller. Cleared unless `allowsKeyedDispatch`.
    var keys: [SearchProviderID: String]
    /// Off by default. Turning this on is a product decision, not something the
    /// automatic path infers.
    var allowsKeyedDispatch: Bool
    /// Local daily request guard, shared with the search router's ticket.
    var automaticDailyLimit: Int

    init(
        enabledProviders: Set<SearchProviderID> = [],
        keys: [SearchProviderID: String] = [:],
        allowsKeyedDispatch: Bool = false,
        automaticDailyLimit: Int = 20
    ) {
        self.enabledProviders = enabledProviders
        self.keys = keys
        self.allowsKeyedDispatch = allowsKeyedDispatch
        self.automaticDailyLimit = max(1, automaticDailyLimit)
    }

    static let none = ReaderAutoSearchSearchSettings()

    /// Fixed failover order, already filtered by the automatic-traffic rule.
    var dispatchableProviders: [SearchProviderID] {
        SearchProviderID.failoverOrder.filter { provider in
            guard enabledProviders.contains(provider) else { return false }
            switch provider.authMode {
            case .keyless, .optionalKey:
                return true
            case .requiredKey:
                return allowsKeyedDispatch && !key(for: provider).isEmpty
            }
        }
    }

    /// Keys handed to the router. Empty in the default automatic mode so a
    /// configured key can never leak into unattended traffic.
    var dispatchKeys: [SearchProviderID: String] {
        allowsKeyedDispatch ? keys : [:]
    }

    func key(for provider: SearchProviderID) -> String {
        (keys[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Rule-based intent for the side window. No model call: the decision to spend
/// a search dispatch must be explainable before anything leaves the device.
struct ReaderAutoSearchIntent: Sendable, Equatable {
    enum Route: String, Sendable, Equatable {
        /// Local results only; zero network dispatch.
        case localOnly
        case web
    }

    /// Sanitized original wording. Never rewritten by the aggregator.
    let query: String
    let route: Route
    let localOnlyReason: ReaderAutoSearchLocalOnlyReason?
    /// The window every query in this run must use. Strict intent windows are
    /// never widened or replaced by the default month.
    let recency: SearchRecency
    /// Encyclopedia/definition intent: no fixed 30-day window.
    let isEncyclopedic: Bool
    /// True when the user named a relative window (today/week/year). The
    /// recency gap check only runs for these.
    let hasStrictTimeWindow: Bool
    let isComparison: Bool
    /// Product/model tokens found in the original words, in order.
    let models: [String]
    /// The two sides of a comparison, when the wording exposes them.
    let comparisonSides: [String]
    /// Answer scaffold hint for the summary. Derived from wording, not a model.
    let kind: AnswerKind
}

enum ReaderAutoSearchLocalOnlyReason: String, Sendable, Equatable, CaseIterable {
    case emptyQuery
    case privateContent
    case offline
    case notAuthorized
    case obviouslyLocal
    case automaticBudgetUnavailable
    case automaticQuotaUnavailable
    case noProviders
}

/// One row the host app already has locally. The service never builds its own
/// local index; the caller supplies the same rows the quick search shows.
struct ReaderAutoSearchLocalResult: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case news
        case history
        case archive
        case workspace
        case other
    }

    let id: String
    let title: String
    let url: String?
    let subtitle: String?
    let kind: Kind

    init(id: String, title: String, url: String? = nil, subtitle: String? = nil, kind: Kind = .other) {
        self.id = id
        self.title = title
        self.url = url
        self.subtitle = subtitle
        self.kind = kind
    }

    var canonicalURL: String {
        guard let url, !url.isEmpty else { return "" }
        return ContentIdentity.canonicalURL(url)
    }
}

struct ReaderAutoSearchLocalBatch: Sendable, Equatable {
    let query: String
    let items: [ReaderAutoSearchLocalResult]

    static let empty = ReaderAutoSearchLocalBatch(query: "", items: [])
}

/// One ranked snapshot of the web candidates collected so far.
///
/// A run emits the first snapshot as soon as the first provider answers and a
/// final snapshot with `isFinal == true` when the search stage ends. Revisions
/// increase monotonically; the UI replaces the list instead of appending.
struct ReaderAutoSearchCandidateBatch: Sendable, Equatable {
    let revision: Int
    let query: String
    let candidates: [QuickSearchWebCandidate]
    let providers: [SearchProviderID]
    let queryCount: Int
    let dispatchCount: Int
    let failovers: Int
    let failures: [SearchProviderFailure]
    let isFinal: Bool
}

/// App-owned diagnostic codes. Localized text is the UI's job; the service
/// never reuses a `RetrievalNote` case it did not define.
enum ReaderAutoSearchNote: String, Sendable, Equatable, CaseIterable {
    case localOnly
    case privateContent
    case offline
    case notAuthorized
    case automaticBudgetUnavailable
    case automaticQuotaUnavailable
    case noProviders
    case searchUnavailable
    case noResults
    case partialProviders
    case partialResults
    case budgetExhausted
    case deadlineReached
    case noReadablePages
    case duplicatePages
    case insufficientEvidence
    /// The model's answer was valid but only restated the question or the lead
    /// result, so it adds nothing. Intentional abstention, not a failure.
    case noIncrement
    /// A grounded explanation exists, but no verifiable extension was found
    /// within the available evidence/tool budget.
    case missingExtension
    /// A source excerpt disagrees with a number the user explicitly asked
    /// about. The source list stays; no definite answer is shown.
    case metricMismatch
    case quotesRejected
    case attributionRejected
    case conflictingSources
    case summarySkipped
    case summaryQuota
    case summaryFailed
    case truncatedSummary
}

/// Anonymous stage labels for diagnostics and status. They never encode a
/// query, a page, or a provider response.
enum ReaderAutoSearchStage: String, Sendable, Equatable {
    case idle
    case authorization
    case search
    case read
    case summary
    case completed
}

/// The honest end state of the summary slot. Fixed strings only: the UI maps
/// them to localized text, and diagnostics never carry a query, a URL, page
/// text, or a provider response.
enum ReaderAutoSearchSummaryOutcome: String, Sendable, Equatable {
    /// The run never reached the summary stage.
    case notAttempted
    /// No adopted page had usable text, so no model call was made.
    case noEvidence
    /// Provider/account/endpoint/model/credential changed, or no key/model.
    case configuration
    /// The provider rejected the credential (401/403) or the key was missing.
    case auth
    /// The provider asked the caller to slow down (429).
    case rateLimit
    /// A request left the app and the connection or provider failed.
    case transport
    /// A dispatched request did not answer in time.
    case timeout
    /// The provider answered, but the reply was not a usable JSON document.
    case parse
    /// The reply parsed, but no point survived the quote/structure checks.
    case validation
    /// The run deliberately shows no AI addition: the model offered nothing
    /// beyond the question and lead result, the evidence contradicted the
    /// amount the user named, or two sources were in conflict. This is a
    /// normal result, not a failure, and repeating the same call cannot help.
    case noInsight
    /// Nothing was dispatched: quota gate, dispatch ceiling, or no API key.
    case skip
    case success

    /// A user-initiated retry of the same evidence snapshot can help only for
    /// transient provider or format outcomes. `noEvidence` cannot improve
    /// without another read, and `skip`/`configuration` need a settings change
    /// that invalidates this session anyway.
    var allowsEvidenceRetry: Bool {
        switch self {
        case .auth, .rateLimit, .transport, .timeout, .parse, .validation:
            return true
        case .notAttempted, .noEvidence, .noInsight, .configuration, .skip, .success:
            return false
        }
    }
}

/// A structured, privacy-safe summary failure.
///
/// `code` is an app-owned token such as `http_401`, `timeout`, or `parse`. It
/// never contains a URL, a query, a page title, or a provider's raw message,
/// so it is safe to show in diagnostics.
struct ReaderAutoSearchSummaryFailure: Sendable, Equatable {
    let outcome: ReaderAutoSearchSummaryOutcome
    let code: String

    var allowsEvidenceRetry: Bool { outcome.allowsEvidenceRetry }

    /// True when the outcome can only be observed after an HTTP dispatch. A
    /// missing key or a local configuration refusal never left the device and
    /// must not inflate the dispatch count.
    var dispatchedBeforeFailure: Bool {
        switch outcome {
        case .rateLimit, .transport, .timeout, .parse, .validation:
            return true
        case .auth:
            return code != "no_key"
        case .notAttempted, .noEvidence, .noInsight, .configuration, .skip, .success:
            return false
        }
    }
}

/// Anonymous stage timings in whole milliseconds. Durations never identify a
/// page or a query; they only explain where a run spent its bounded time.
struct ReaderAutoSearchTimings: Sendable, Equatable {
    var searchMilliseconds = 0
    var readMilliseconds = 0
    var summaryMilliseconds = 0

    mutating func clampNegativeToZero() {
        searchMilliseconds = max(0, searchMilliseconds)
        readMilliseconds = max(0, readMilliseconds)
        summaryMilliseconds = max(0, summaryMilliseconds)
    }
}

/// The exact adopted evidence a summary was, or would be, generated from.
///
/// It is emitted after the pages event so the session can retry the summary
/// without searching or fetching again. `sources` is already re-numbered
/// 1...n and each `AISearchSource.excerpt` is the real opening text of the
/// page that was read; the UI must not build an excerpt from a title.
struct ReaderAutoSearchEvidenceSnapshot: Sendable, Equatable {
    let question: String
    /// The user's submitted wording before rule-based sanitizing. The session
    /// compares this to its current query before allowing a retry.
    let originalQuery: String
    let intent: ReaderAutoSearchIntent
    let sources: [AISearchSource]
    /// Title of the leading *public web* candidate of this run: a short,
    /// untrusted reference used only to judge whether an answer adds anything
    /// beyond what is already on screen. It is never a local result title,
    /// never evidence, and lives only in this transient snapshot. Defaults to
    /// empty for callers that do not have a web lead title.
    let leadTitle: String
    let candidateCount: Int
    let readCount: Int
    /// Consent/environment epoch captured when the evidence was adopted.
    let authorizationEpoch: Int
    let createdAt: Date
    /// Model id only, for the summary's own "model" label.
    let model: String
    let thinking: AIThinkingLevel
    /// Final visible sentence window per source index. Set by the H2 adapter
    /// when it freezes the view; exact retry validation uses this view instead
    /// of re-reading a larger page or regenerating the window.
    var visibleEvidence: [Int: String]? = nil

    init(
        question: String,
        originalQuery: String? = nil,
        intent: ReaderAutoSearchIntent,
        sources: [AISearchSource],
        leadTitle: String = "",
        candidateCount: Int,
        readCount: Int,
        authorizationEpoch: Int,
        createdAt: Date,
        model: String,
        thinking: AIThinkingLevel,
        visibleEvidence: [Int: String]? = nil
    ) {
        self.question = question
        self.originalQuery = originalQuery ?? question
        self.intent = intent
        self.sources = sources
        self.leadTitle = leadTitle
        self.candidateCount = candidateCount
        self.readCount = readCount
        self.authorizationEpoch = authorizationEpoch
        self.createdAt = createdAt
        self.model = model
        self.thinking = thinking
        self.visibleEvidence = visibleEvidence
    }

    var isEmpty: Bool { sources.isEmpty }

    func excerpt(for index: Int) -> String? {
        sources.first { $0.index == index }?.excerpt
    }

    /// Non-AI excerpts the UI may show when no summary is available. Each one
    /// is the real opening text of a page read in this run, never a title or a
    /// search snippet. The list is already 1...n and bounded by the sources.
    var publicExcerpts: [ReaderAutoSearchEvidenceExcerpt] {
        sources.map {
            ReaderAutoSearchEvidenceExcerpt(
                index: $0.index,
                title: $0.title,
                text: $0.excerpt
            )
        }
    }
}

struct ReaderAutoSearchEvidenceExcerpt: Identifiable, Sendable, Equatable {
    let index: Int
    let title: String
    let text: String

    var id: Int { index }
}

struct ReaderAutoSearchFailure: Error, Equatable, Sendable, LocalizedError {
    enum Code: String, Sendable, Equatable {
        case emptyQuery
        case searchUnavailable
        case unexpected
    }

    let code: Code
    let detail: String

    init(_ code: Code, detail: String = "") {
        self.code = code
        self.detail = detail
    }

    var errorDescription: String? {
        switch code {
        case .emptyQuery:
            return detail.isEmpty ? "Question is empty" : detail
        case .searchUnavailable:
            return detail.isEmpty ? "Web search is unavailable" : "Web search is unavailable: \(detail)"
        case .unexpected:
            return detail.isEmpty ? "The automatic search failed" : detail
        }
    }

    func message(_ language: AppLanguage) -> String {
        let english = language == .en
        switch code {
        case .emptyQuery:
            return english ? "Type something to search." : "请输入要搜索的内容。"
        case .searchUnavailable:
            return english
                ? "Web search is unavailable. Local results are still shown."
                : "全网搜索暂不可用，已保留本地结果。"
        case .unexpected:
            return english
                ? "The side search stopped unexpectedly."
                : "侧窗搜索意外停止。"
        }
    }
}

/// Fixed, app-owned explanation for a state that existing outcomes and notes
/// cannot distinguish. It never carries prose, a query, a URL or a provider
/// message; the UI maps each case to localized copy.
enum ReaderAutoSearchReason: String, Sendable, Equatable, CaseIterable {
    case navigation
    case aiDisabled
    case webSummaryDisabled
    case summaryDisabled
    case missingModel
    case missingProvider
    case configurationChanged
    case noHits
    case noRelevantHits
    case searchTimeout
    case readTimeout
    case tooShort
    case outsideWindow
    case subjectMismatch
    case insufficientText
    case unsupportedDetail
}

/// Counts the app can verify without trusting any model. Shown in diagnostics,
/// never in the prose.
struct ReaderAutoSearchDiagnostics: Sendable, Equatable {
    var queryCount = 0
    var searchDispatches = 0
    var candidateCount = 0
    var readDispatches = 0
    var pageCount = 0
    var adoptedCount = 0
    /// Real model dispatches, including a repair attempt. A pre-dispatch
    /// configuration/auth/quota error is not counted.
    var summaryDispatches = 0
    /// Structured, app-owned summary result. Never derived from prose.
    var summaryOutcome: ReaderAutoSearchSummaryOutcome = .notAttempted
    var summaryFailure: ReaderAutoSearchSummaryFailure?
    /// The stage this run last worked in. Anonymous: useful for diagnostics,
    /// never identifying.
    var stage: ReaderAutoSearchStage = .authorization
    var timings = ReaderAutoSearchTimings()
    var notes: [ReaderAutoSearchNote] = []
    /// Proven explanation for an empty or unanswered outcome. Only set when
    /// the host can prove the cause; `nil` means neutral copy.
    var reason: ReaderAutoSearchReason? = nil

    mutating func add(_ note: ReaderAutoSearchNote) {
        guard !notes.contains(note) else { return }
        notes.append(note)
    }

    mutating func recordSummaryFailure(_ failure: ReaderAutoSearchSummaryFailure) {
        summaryOutcome = failure.outcome
        summaryFailure = failure
        reason = nil
    }

    mutating func recordSummarySuccess() {
        summaryOutcome = .success
        summaryFailure = nil
        reason = nil
    }
}

/// Automatic side-window summaries are transient by contract. There is no
/// archive call in this feature and no store dependency to accidentally use.
enum ReaderAutoSearchArchivePolicy: String, Sendable, Equatable {
    case never
}

/// One verified summary point. The app, not the model, attaches the citation
/// markers from `evidence`; every index here passed an exact-quote check.
struct ReaderAutoSearchSummary: Sendable, Equatable {
    struct Point: Identifiable, Sendable, Equatable {
        enum Role: String, Sendable, Equatable {
            case explain
            case expand
            /// Legacy replies without a role keep the original increment rules.
            case detail
        }

        let id: Int
        let text: String
        /// Source numbers from `sources`, in the order they should be shown.
        let evidence: [Int]
        /// Exact excerpts verified against the fetched page text.
        let quotes: [String]
        let support: SupportLevel
        let role: Role

        init(
            id: Int,
            text: String,
            evidence: [Int],
            quotes: [String],
            support: SupportLevel,
            role: Role = .detail
        ) {
            self.id = id
            self.text = text
            self.evidence = evidence
            self.quotes = quotes
            self.support = support
            self.role = role
        }

        /// Display body: the model's text plus the app-verified citation
        /// markers. Model-written bracket numbers are stripped before this.
        var body: String {
            let markers = evidence.map { "[\($0)]" }.joined()
            return markers.isEmpty ? text : "\(text) \(markers)"
        }
    }

    let question: String
    let kind: AnswerKind
    let points: [Point]
    /// Only pages read in this run that passed the adoption heuristic.
    let sources: [AISearchSource]
    let conflicts: [EvidenceConflict]
    let notes: [ReaderAutoSearchNote]
    let basis: AnswerBasis
    let candidateCount: Int
    let readCount: Int
    let model: String
    let thinking: AIThinkingLevel
    let generatedAt: Date
    let truncated: Bool

    /// Automatic summaries are never written to the AI search archive.
    static let archivePolicy: ReaderAutoSearchArchivePolicy = .never

    /// Always false. Exposed so the UI cannot misread the archive policy.
    var isArchived: Bool { false }

    /// The existing answer canvas can render this directly. It is still not an
    /// archived `AnswerDocument`: the caller keeps it in side-window state only.
    func answerDocument() -> AnswerDocument {
        let blocks = points.map { point in
            AnswerBlock(id: point.id, heading: nil, body: point.body)
        }
        var retrieval = RetrievalEvidence()
        retrieval.foundCount = candidateCount
        retrieval.readCount = readCount
        retrieval.adoptedCount = sources.count
        retrieval.rejectedCount = max(0, readCount - sources.count)
        retrieval.queryCount = 0
        retrieval.basis = basis
        return AnswerDocument(
            kind: kind,
            oneLine: points.first?.text ?? "",
            blocks: blocks,
            sources: sources,
            mode: .web,
            model: model,
            thinking: thinking,
            generatedAt: generatedAt,
            question: question,
            truncated: truncated,
            retrieval: retrieval
        )
    }
}

struct ReaderAutoSearchCompletion: Sendable, Equatable {
    var searchedWeb: Bool
    var producedSummary: Bool
    var diagnostics: ReaderAutoSearchDiagnostics
}

enum ReaderAutoSearchEnd: Sendable, Equatable {
    /// The web stage ran (possibly with zero results) and the run reached its
    /// bounded end. Everything already emitted stays valid.
    case completed(ReaderAutoSearchCompletion)
    /// Intent or policy forbade any external dispatch.
    case localOnly(ReaderAutoSearchLocalOnlyReason)
    case cancelled
    /// Authorization was revoked or its epoch changed mid-run. External
    /// results and any summary from this run are no longer valid.
    case invalidated
    case failed(ReaderAutoSearchFailure)
}

/// Ordered session output.
///
/// Contract:
/// 1. `.authorization` exactly once, first.
/// 2. `.intent` exactly once, second.
/// 3. `.local` exactly once, third (empty batch allowed).
/// 4. For a web run: one or more `.candidates` (the first one as soon as a
///    provider answers), then exactly one `.candidates` with `isFinal == true`.
/// 5. `.reading` before each page fetch; `.pages` once after the read stage.
/// 6. `.summaryEvidence` once after `.pages`, when at least one page was
///    adopted. It is the exact snapshot a summary retry may reuse.
/// 7. `.summary` at most once, only when at least one point passed validation.
/// 8. `.ended` exactly once, last.
///
/// `.authorizationLost` may appear immediately before `.ended(.invalidated)`.
/// Cancellation ends the stream; the UI already knows it cancelled.
enum ReaderAutoSearchEvent: Sendable, Equatable {
    case authorization(ReaderAutoSearchAuthorization)
    case authorizationLost
    case intent(ReaderAutoSearchIntent)
    case local(ReaderAutoSearchLocalBatch)
    case candidates(ReaderAutoSearchCandidateBatch)
    case reading(dispatched: Int, total: Int)
    case pages([AISearchSource])
    /// Adopted, re-numbered evidence for a same-session summary retry. Carries
    /// no new network access; every source here was already read in this run.
    case summaryEvidence(ReaderAutoSearchEvidenceSnapshot)
    case summary(ReaderAutoSearchSummary)
    case ended(ReaderAutoSearchEnd)
}
