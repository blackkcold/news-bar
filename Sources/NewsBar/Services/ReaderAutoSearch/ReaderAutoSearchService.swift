import Foundation

/// Non-consuming budget check for the single summary call.
///
/// The metered chat client still reserves each dispatch in `AIQuotaStore`; this
/// gate only answers "is one more call payable" so the service can skip a
/// repair attempt instead of starting a request that the provider will refuse.
private final class ReaderSearchHarnessEndedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ended: ReaderAutoSearchEvent?

    func store(_ event: ReaderAutoSearchEvent) {
        lock.lock()
        ended = event
        lock.unlock()
    }

    func take() -> ReaderAutoSearchEvent? {
        lock.lock()
        defer { lock.unlock() }
        let value = ended
        ended = nil
        return value
    }
}

struct ReaderAutoSearchQuotaGate: Sendable {
    var policy: AIQuotaPolicy
    var reservedCostMicros: Int64
    var store: AIQuotaStore

    init(
        policy: AIQuotaPolicy = .unlimited,
        reservedCostMicros: Int64 = 0,
        store: AIQuotaStore = .shared
    ) {
        self.policy = policy
        self.reservedCostMicros = max(0, reservedCostMicros)
        self.store = store
    }

    func canDispatch(at date: Date = Date()) -> Bool {
        let snapshot = store.snapshot(at: date)
        guard snapshot.isUsable else { return false }
        return !policy.blocks(
            count: snapshot.count,
            costMicros: snapshot.costMicros + reservedCostMicros
        )
    }
}

/// Injected wiring for one side-window session.
///
/// The production graph is built by the reader UI layer from settings and the
/// shared `ResearchServiceAssembly`; nothing here reads a key, a settings store,
/// or the network by itself. In particular:
/// - `search` should call the shared router with `maxProviderAttempts: 1`,
///   `maxAttempts: 2`, `useCache: true`, `maxAge: SearchHitCache.aiSearchMaxAge`
///   and the ticket it receives. The aggregator already narrowed the
///   configuration to one provider.
/// - `read` should be `ReaderAutoSearchStrictFetcher.live().readHandler`.
///   That adapter proves at most one real HTTP request per read: inline and
///   cache are zero-dispatch, redirects are denied, and there is no Firecrawl
///   or MCP fallback. Five read dispatches therefore cost at most five real
///   requests.
/// - `summarize` should be a metered client (`origin: .aiSearch`) with
///   `thinking: nil`, so one service call is one HTTP dispatch and the
///   at-most-two rule stays honest.
/// - `canDispatchSummary` should be `ReaderAutoSearchQuotaGate(...).canDispatch`.
struct ReaderAutoSearchDependencies: Sendable {
    /// Current permission and its epoch. Re-read at every phase boundary.
    var authorize: @Sendable () async -> ReaderAutoSearchAuthorization
    /// False when the app is offline or the user disallowed network access.
    var networkAvailable: @Sendable () async -> Bool
    /// The same local rows the quick search already produces.
    var localSearch: @Sendable (String) async -> [ReaderAutoSearchLocalResult]
    var search: ReaderAutoSearchAggregator.SearchHandler
    var read: ReaderAutoSearchPageReader.ReadHandler
    /// Zero-dispatch inline/cache lookup used while aggregation is still
    /// running. The default returns nil, so a test or a caller without a
    /// strict fetcher never starts a second read path.
    var prefetch: @Sendable (SearchHit) async -> PageReadOutcome?
    var summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse
    /// Non-consuming quota check. Fail closed by default.
    var canDispatchSummary: @Sendable () async -> Bool
    var searchSettings: ReaderAutoSearchSearchSettings
    var language: AppLanguage
    var model: String
    var thinking: AIThinkingLevel
    var now: @Sendable () -> Date
    /// Original host-side reason the summary slot cannot run (AI off, web
    /// scope off, missing provider/model). `nil` means no known blocker.
    var summaryBlock: ReaderAutoSearchReason?
    /// Idempotent release hook supplied by Runtime to invalidate the per-run
    /// `SearchRunScope` (run-only search/page cache and dispatch barrier).
    var invalidateRun: @Sendable () -> Void
    /// Runtime used by the optional AI Core harness for atomic dispatch-pair
    /// reservation and live authorization before a real model transport.
    var summaryRuntime: ReaderAutoSearchRuntime? = nil

    init(
        authorize: @escaping @Sendable () async -> ReaderAutoSearchAuthorization = { .notGranted },
        networkAvailable: @escaping @Sendable () async -> Bool = { true },
        localSearch: @escaping @Sendable (String) async -> [ReaderAutoSearchLocalResult] = { _ in [] },
        search: @escaping ReaderAutoSearchAggregator.SearchHandler = { _, _, _ in
            throw SearchUnavailableError(failures: [])
        },
        read: @escaping ReaderAutoSearchPageReader.ReadHandler = { _ in .failed(.unknown) },
        prefetch: @escaping @Sendable (SearchHit) async -> PageReadOutcome? = { _ in nil },
        summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            throw AIChatError.emptyResponse
        },
        canDispatchSummary: @escaping @Sendable () async -> Bool = { false },
        searchSettings: ReaderAutoSearchSearchSettings = .none,
        language: AppLanguage = .zh,
        model: String = "",
        thinking: AIThinkingLevel = .providerDefault,
        now: @escaping @Sendable () -> Date = { Date() },
        summaryBlock: ReaderAutoSearchReason? = nil,
        invalidateRun: @escaping @Sendable () -> Void = {},
        summaryRuntime: ReaderAutoSearchRuntime? = nil
    ) {
        self.authorize = authorize
        self.networkAvailable = networkAvailable
        self.localSearch = localSearch
        self.search = search
        self.read = read
        self.prefetch = prefetch
        self.summarize = summarize
        self.canDispatchSummary = canDispatchSummary
        self.searchSettings = searchSettings
        self.language = language
        self.model = model
        self.thinking = thinking
        self.now = now
        self.summaryBlock = summaryBlock
        self.invalidateRun = invalidateRun
        self.summaryRuntime = summaryRuntime
    }
}

/// One evidence-only summary retry. No search or read handler is involved.
struct ReaderAutoSearchSummaryRetryResult: Sendable, Equatable {
    var summary: ReaderAutoSearchSummary?
    var failure: ReaderAutoSearchSummaryFailure?
    /// Structured result when no failure is reported. In particular
    /// `.noInsight` is a deliberate abstention: `failure` is nil, no retry is
    /// offered, and the UI must not show an error line.
    var outcome: ReaderAutoSearchSummaryOutcome = .notAttempted
    var dispatches: Int
    var authorizationLost: Bool
    var notes: [ReaderAutoSearchNote]
    var timings = ReaderAutoSearchTimings()
    /// Proven semantic cause only when the retry produced no summary; nil for
    /// transport/quota/config outcomes and for every successful summary.
    var reason: ReaderAutoSearchReason? = nil
}

/// Read-only snapshot of one bounded run ledger. It contains no raw page text
/// or query logs beyond the in-run candidate/pending slot handles the adapter
/// already owns.
struct ReaderAutoSearchRunSnapshot: Sendable, Equatable {
    let runID: UUID
    let authorizationEpoch: Int
    let stage: ReaderAutoSearchStage
    let invalidated: Bool
    let phaseDeadline: Date
    let absoluteDeadline: Date
    let search: ReaderAutoSearchSearchStats
    let read: ReaderAutoSearchReadStats
    let candidates: [ReaderAutoSearchCandidateEntry]
    let pendingQueries: [ReaderAutoSearchQuerySlot]
    let operationInProgress: Bool
}

struct ReaderAutoSearchSearchAndReadResult: Sendable, Equatable {
    let search: ReaderAutoSearchSearchOperationResult
    let read: ReaderAutoSearchReadOperationResult?
}

/// Per-run bounded context for H2 / adapter supplementation.
///
/// It owns no model loop and creates no new ticket/planner/coordinator. Search
/// and page operations reuse the exact ledgers created for the run, so every
/// supplement is bounded by what remains of the original limits. `invalidate`
/// flips a synchronous gate before any awaited cleanup, so late results and
/// old dispatches cannot write back after cancellation, revocation, privacy,
/// offline or session teardown.
final class ReaderAutoSearchRunContext: @unchecked Sendable {
    let runID: UUID
    let authorizationEpoch: Int
    let limits: ReaderAutoSearchLimits
    let phaseDeadline: Date
    let absoluteDeadline: Date

    private let gate: ReaderAutoSearchRunGate
    private let searchLedger: ReaderAutoSearchSearchLedger
    private let readLedger: ReaderAutoSearchReadLedger
    private let preReader: ReaderAutoSearchPreReader
    private let readHandler: ReaderAutoSearchPageReader.ReadHandler
    private let isAllowed: @Sendable () async -> Bool
    private let invalidateClosure: @Sendable () -> Void

    private let stageLock = NSLock()
    private var stageValue: ReaderAutoSearchStage = .search
    private let operationLock = NSLock()
    private var operationInProgress = false

    init(
        runID: UUID,
        authorizationEpoch: Int,
        limits: ReaderAutoSearchLimits,
        phaseDeadline: Date,
        absoluteDeadline: Date,
        gate: ReaderAutoSearchRunGate,
        searchLedger: ReaderAutoSearchSearchLedger,
        readLedger: ReaderAutoSearchReadLedger,
        preReader: ReaderAutoSearchPreReader,
        readHandler: @escaping ReaderAutoSearchPageReader.ReadHandler,
        isAllowed: @escaping @Sendable () async -> Bool,
        invalidateClosure: @escaping @Sendable () -> Void
    ) {
        self.runID = runID
        self.authorizationEpoch = authorizationEpoch
        self.limits = limits
        self.phaseDeadline = phaseDeadline
        self.absoluteDeadline = absoluteDeadline
        self.gate = gate
        self.searchLedger = searchLedger
        self.readLedger = readLedger
        self.preReader = preReader
        self.readHandler = readHandler
        self.isAllowed = isAllowed
        self.invalidateClosure = invalidateClosure
    }

    func recordStage(_ stage: ReaderAutoSearchStage) {
        stageLock.lock()
        stageValue = stage
        stageLock.unlock()
    }

    func currentStage() -> ReaderAutoSearchStage {
        stageLock.lock()
        defer { stageLock.unlock() }
        return stageValue
    }

    /// Synchronous invalidation barrier: gates late returns immediately, stops
    /// the pre-read task, drops the host run cache and clears ledger memory.
    func invalidate() {
        gate.invalidate()
        preReader.cancel()
        invalidateClosure()
        let searchLedger = self.searchLedger
        let readLedger = self.readLedger
        Task {
            await searchLedger.invalidate()
            await readLedger.invalidate()
        }
    }

    func isAuthorized() async -> Bool {
        if Task.isCancelled || gate.isInvalidated {
            invalidate()
            return false
        }
        let allowed = await isAllowed()
        if Task.isCancelled || !allowed || gate.isInvalidated {
            invalidate()
            return false
        }
        return true
    }

    func observe(_ batch: ReaderAutoSearchCandidateBatch) {
        preReader.observe(batch)
    }

    func waitForPreRead() async {
        await preReader.waitUntilFinished()
    }

    func candidateEntries() async -> [ReaderAutoSearchCandidateEntry] {
        await searchLedger.candidateEntries()
    }

    func pendingQuerySlots() async -> [ReaderAutoSearchQuerySlot] {
        await searchLedger.pendingQuerySlots()
    }

    /// Opens the bounded summary-stage window for a model-requested supplement
    /// search/read. The initial search/read phase deadline stays unchanged.
    func extendSupplementDeadlines(to deadline: Date) async {
        await searchLedger.setSupplementDeadline(deadline)
        await readLedger.setSupplementDeadline(deadline)
    }

    func snapshot() async -> ReaderAutoSearchRunSnapshot {
        let search = await searchLedger.stats()
        let read = await readLedger.stats()
        let candidates = await searchLedger.candidateEntries()
        let queries = await searchLedger.pendingQuerySlots()
        let busy = isOperationInProgress()
        return ReaderAutoSearchRunSnapshot(
            runID: runID,
            authorizationEpoch: authorizationEpoch,
            stage: currentStage(),
            invalidated: gate.isInvalidated,
            phaseDeadline: phaseDeadline,
            absoluteDeadline: absoluteDeadline,
            search: search,
            read: read,
            candidates: candidates,
            pendingQueries: queries,
            operationInProgress: busy
        )
    }

    /// One bounded search supplement. The query must match an unexecuted plan
    /// slot and the provider must already be allowed by automatic settings.
    func supplementSearch(
        query: EvidenceQuery,
        provider: SearchProviderID,
        onUpdate: @escaping @Sendable (ReaderAutoSearchCandidateBatch) async -> Void = { _ in }
    ) async -> ReaderAutoSearchSearchOperationResult {
        guard beginOperation() else { return .denied(.busy) }
        defer { endOperation() }
        let generation = gate.currentGeneration
        guard await isAuthorized() else { return .denied(.unauthorized) }
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return .denied(Task.isCancelled ? .cancelled : .stale)
        }
        let result = await searchLedger.supplementSearch(
            query: query,
            provider: provider,
            onUpdate: onUpdate
        )
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return .denied(Task.isCancelled ? .cancelled : .stale)
        }
        return result
    }

    /// One bounded supplement read for a candidate already admitted into this
    /// run's shared pool. A handle cannot name an arbitrary URL.
    func supplementRead(
        handle: ReaderAutoSearchCandidateHandle,
        onDispatch: @escaping @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async -> ReaderAutoSearchReadOperationResult {
        guard beginOperation() else { return .denied(.busy) }
        defer { endOperation() }
        let generation = gate.currentGeneration
        guard await isAuthorized() else { return .denied(.unauthorized) }
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return .denied(Task.isCancelled ? .cancelled : .stale)
        }
        guard let hit = await searchLedger.hit(for: handle) else {
            return .denied(.candidateUnavailable)
        }
        await preReader.waitUntilFinished()
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return .denied(Task.isCancelled ? .cancelled : .stale)
        }
        let result = await readLedger.readCandidate(
            hit,
            read: readHandler,
            onDispatch: onDispatch
        )
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return .denied(Task.isCancelled ? .cancelled : .stale)
        }
        return result
    }

    /// Atomic search tool operation: it starts only when both the remaining
    /// search ticket/plan slot and the remaining read dispatch/success budget
    /// exist, and performs at most one search plus at most one paired read of
    /// a newly admitted candidate. It never returns raw snippets as evidence.
    func supplementSearchAndRead(
        query: EvidenceQuery,
        provider: SearchProviderID,
        onUpdate: @escaping @Sendable (ReaderAutoSearchCandidateBatch) async -> Void = { _ in },
        onDispatch: @escaping @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async -> ReaderAutoSearchSearchAndReadResult {
        guard beginOperation() else {
            return ReaderAutoSearchSearchAndReadResult(search: .denied(.busy), read: nil)
        }
        defer { endOperation() }
        let generation = gate.currentGeneration
        guard await isAuthorized() else {
            return ReaderAutoSearchSearchAndReadResult(search: .denied(.unauthorized), read: nil)
        }
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return ReaderAutoSearchSearchAndReadResult(
                search: .denied(Task.isCancelled ? .cancelled : .stale),
                read: nil
            )
        }
        let searchStats = await searchLedger.stats()
        let readStats = await readLedger.stats()
        if searchStats.busy || readStats.busy {
            return ReaderAutoSearchSearchAndReadResult(search: .denied(.busy), read: nil)
        }
        if readStats.remainingDispatches <= 0 || readStats.remainingSupplementSuccesses <= 0 {
            return ReaderAutoSearchSearchAndReadResult(search: .denied(.readBudget), read: nil)
        }
        if searchStats.remainingQuerySlots <= 0 {
            return ReaderAutoSearchSearchAndReadResult(search: .denied(.queryLimit), read: nil)
        }
        if searchStats.remainingSearchDispatches <= 0 || searchStats.remainingTicket <= 0 {
            return ReaderAutoSearchSearchAndReadResult(search: .denied(.searchBudget), read: nil)
        }

        let searchResult = await searchLedger.supplementSearch(
            query: query,
            provider: provider,
            onUpdate: onUpdate
        )
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return ReaderAutoSearchSearchAndReadResult(
                search: .denied(Task.isCancelled ? .cancelled : .stale),
                read: nil
            )
        }
        guard case .completed(_, let added) = searchResult,
              let first = added.first else {
            return ReaderAutoSearchSearchAndReadResult(search: searchResult, read: nil)
        }
        let readResult = await readLedger.readCandidate(
            first.hit,
            read: readHandler,
            onDispatch: onDispatch
        )
        guard gate.isCurrent(generation), !Task.isCancelled else {
            invalidate()
            return ReaderAutoSearchSearchAndReadResult(
                search: .denied(Task.isCancelled ? .cancelled : .stale),
                read: nil
            )
        }
        return ReaderAutoSearchSearchAndReadResult(search: searchResult, read: readResult)
    }

    private func beginOperation() -> Bool {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard !operationInProgress else { return false }
        operationInProgress = true
        return true
    }

    private func endOperation() {
        operationLock.lock()
        operationInProgress = false
        operationLock.unlock()
    }

    private func isOperationInProgress() -> Bool {
        operationLock.lock()
        defer { operationLock.unlock() }
        return operationInProgress
    }
}

/// The single entry point for automatic side-window search.
///
/// Order of work:
/// 1. authorize → local rows → rule-based intent;
/// 2. bounded aggregation (original wording first, first batch emitted early);
///    the first on-topic batch also starts a zero-dispatch inline/cache
///    pre-read that overlaps the remaining search;
/// 3. bounded page reads (3 successes, 5 dispatches, 2 concurrent), reusing
///    prefetched content and never fetching the same page twice;
/// 4. one evidence-bound summary from exactly the pages read in this run,
///    plus one bounded model-requested supplement search/read when the host
///    offers a pre-planned follow-up slot and the summary still lacks a
///    verifiable extension.
///
/// Search and page fetching share a 15-second absolute deadline with a
/// reserved summary slice; the AI Core harness summary stage then owns a
/// separate bounded 15-second window for its explain/expand turns and optional
/// supplemental tool round. The deadline race returns without waiting for an uncooperative
/// downstream call, so the stream always closes on time. Anything already
/// emitted stays valid and is never retracted; no late summary is emitted.
/// Authorization is checked at every phase boundary and is independent of the
/// deadline: revocation invalidates the run, the deadline only stops it.
struct ReaderAutoSearchService: Sendable {
    let dependencies: ReaderAutoSearchDependencies
    let limits: ReaderAutoSearchLimits

    init(
        dependencies: ReaderAutoSearchDependencies,
        limits: ReaderAutoSearchLimits = .standard
    ) {
        self.dependencies = dependencies
        self.limits = limits
    }

    /// Drops this run's retrieval cache/scope immediately. The hook is
    /// idempotent; callers may invoke it on tab teardown or environment loss.
    /// Retry uses its separately frozen evidence snapshot and never needs it.
    func invalidateRun() {
        dependencies.invalidateRun()
    }

    func run(query: String) -> AsyncStream<ReaderAutoSearchEvent> {
        run(query: query, onRunContext: { _ in })
    }

    /// Same session stream, plus the bounded per-run context handed to the
    /// adapter for later H2/tool supplements. The context is created once and
    /// shares the run's tickets, plan slots, candidate pool and read state.
    func run(
        query: String,
        onRunContext: @escaping @Sendable (ReaderAutoSearchRunContext) -> Void
    ) -> AsyncStream<ReaderAutoSearchEvent> {
        let dependencies = self.dependencies
        let limits = self.limits.normalized
        return AsyncStream { continuation in
            let task = Task {
                await Self.execute(
                    query: query,
                    dependencies: dependencies,
                    limits: limits,
                    onRunContext: onRunContext,
                    emit: { continuation.yield($0) }
                )
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                dependencies.invalidateRun()
            }
        }
    }

    /// H2-capable entry used by the session when AI Core is linked. Without
    /// the explicit local package/define this is exactly the original
    /// `run(query:)`. With it, summary publication flows only through the
    /// ordered `onDelivery` callback; the legacy outer stream still emits the
    /// non-summary events and the final `.ended` diagnostics.
    func run(
        query: String,
        runID: UUID,
        onDelivery: @escaping @MainActor @Sendable (ReaderSearchDelivery) -> Void
    ) -> AsyncStream<ReaderAutoSearchEvent> {
        guard ReaderSearchHarnessAdapter.isAvailable else {
            return run(query: query)
        }
        let dependencies = self.dependencies
        let limits = self.limits.normalized
        return AsyncStream { continuation in
            let task = Task {
                let sink = await MainActor.run {
                    ReaderSearchDeliverySink(runID: runID, onDelivery: onDelivery)
                }
                let endedBox = ReaderSearchHarnessEndedBox()
                await Self.execute(
                    query: query,
                    runID: runID,
                    dependencies: dependencies,
                    limits: limits,
                    h2Sink: sink,
                    onRunContext: { _ in },
                    emit: { event in
                        if case .ended = event {
                            endedBox.store(event)
                        } else {
                            continuation.yield(event)
                        }
                    }
                )
                if let ended = endedBox.take() {
                    if case .ended(let end) = ended {
                        await sink.deliver(.ended(end))
                    }
                    continuation.yield(ended)
                } else {
                    let alreadyEnded = await MainActor.run { sink.hasEnded }
                    if !alreadyEnded {
                        await sink.deliver(.ended(.cancelled))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                dependencies.invalidateRun()
            }
        }
    }

    // MARK: - Evidence-only retry

    /// Retries the summary from the exact evidence snapshot of this session.
    ///
    /// Contract:
    /// - zero search dispatches, zero page fetches;
    /// - the snapshot's consent/environment epoch must still be the current
    ///   granted one, so a revoked, private, offline or changed session cannot
    ///   reuse old evidence;
    /// - a fresh absolute deadline and the same two-dispatch ceiling apply;
    /// - no late summary is returned: the caller must still check its own
    ///   session generation before applying the result.
    func retrySummary(
        snapshot: ReaderAutoSearchEvidenceSnapshot
    ) async -> ReaderAutoSearchSummaryRetryResult {
        let startedAt = dependencies.now()
        guard !snapshot.isEmpty else {
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: ReaderAutoSearchSummaryFailure(outcome: .noEvidence, code: "no_evidence"),
                outcome: .noEvidence,
                dispatches: 0,
                authorizationLost: false,
                notes: [.insufficientEvidence]
            )
        }

        guard await dependencies.networkAvailable() else {
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: ReaderAutoSearchSummaryFailure(outcome: .skip, code: "offline"),
                outcome: .skip,
                dispatches: 0,
                authorizationLost: false,
                notes: [.offline]
            )
        }

        let authorization = await dependencies.authorize()
        guard authorization.isGranted,
              authorization.epoch == snapshot.authorizationEpoch
        else {
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: ReaderAutoSearchSummaryFailure(outcome: .configuration, code: "authorization_changed"),
                outcome: .configuration,
                dispatches: 0,
                authorizationLost: true,
                notes: [.notAuthorized]
            )
        }

        let deadline = startedAt.addingTimeInterval(limits.normalized.totalDeadline)
        guard dependencies.now() < deadline else {
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline"),
                outcome: .timeout,
                dispatches: 0,
                authorizationLost: false,
                notes: [.deadlineReached]
            )
        }

        let epoch = authorization.epoch
        let authorize = dependencies.authorize
        let stillAuthorized: @Sendable () async -> Bool = {
            let current = await authorize()
            return current.isGranted && current.epoch == epoch
        }

        if ReaderSearchHarnessAdapter.isAvailable,
           let visible = snapshot.visibleEvidence {
            let summaryStartedAt = dependencies.now()
            let harnessContext = ReaderSearchHarnessContext(
                runID: UUID(),
                authorizationEpoch: epoch,
                operation: .summaryRetry,
                protocolMode: .h1Bridge,
                question: snapshot.question,
                originalQuery: snapshot.originalQuery,
                intent: snapshot.intent,
                sources: snapshot.sources,
                leadTitle: snapshot.leadTitle,
                candidateCount: snapshot.candidateCount,
                readCount: snapshot.readCount,
                language: dependencies.language,
                model: dependencies.model,
                thinking: dependencies.thinking,
                limits: limits.normalized,
                searchSettings: dependencies.searchSettings,
                absoluteDeadline: deadline,
                phaseDeadline: deadline,
                now: dependencies.now,
                existingUsage: ReaderSearchHarnessExistingUsage(),
                candidateBatch: nil,
                runContext: nil,
                visibleEvidenceOverride: visible,
                dependencies: dependencies,
                capabilities: .default
            )
            let outcome = await ReaderSearchHarnessAdapter.run(
                context: harnessContext,
                sink: nil,
                stillAuthorized: stillAuthorized
            )
            var timings = ReaderAutoSearchTimings()
            timings.summaryMilliseconds = Self.milliseconds(
                since: summaryStartedAt,
                now: dependencies.now
            )
            if outcome.cancelled || Task.isCancelled {
                return ReaderAutoSearchSummaryRetryResult(
                    summary: nil,
                    failure: nil,
                    outcome: .notAttempted,
                    dispatches: max(0, outcome.dispatches),
                    authorizationLost: false,
                    notes: [],
                    timings: timings
                )
            }
            if outcome.authorizationLost {
                return ReaderAutoSearchSummaryRetryResult(
                    summary: nil,
                    failure: outcome.failure,
                    outcome: outcome.outcome,
                    dispatches: outcome.dispatches,
                    authorizationLost: true,
                    notes: Self.uniqueNotes(outcome.notes + [.notAuthorized]),
                    timings: timings,
                    reason: nil
                )
            }
            guard await stillAuthorized() else {
                return ReaderAutoSearchSummaryRetryResult(
                    summary: nil,
                    failure: ReaderAutoSearchSummaryFailure(
                        outcome: .configuration,
                        code: "authorization_changed"
                    ),
                    outcome: .configuration,
                    dispatches: outcome.dispatches,
                    authorizationLost: true,
                    notes: Self.uniqueNotes(outcome.notes + [.notAuthorized]),
                    timings: timings
                )
            }
            if outcome.summary != nil || outcome.outcome == .noInsight,
               dependencies.now() >= deadline {
                return ReaderAutoSearchSummaryRetryResult(
                    summary: nil,
                    failure: ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline"),
                    outcome: .timeout,
                    dispatches: outcome.dispatches,
                    authorizationLost: false,
                    notes: [.deadlineReached],
                    timings: timings
                )
            }
            return ReaderAutoSearchSummaryRetryResult(
                summary: outcome.summary,
                failure: outcome.failure,
                outcome: outcome.outcome,
                dispatches: outcome.dispatches,
                authorizationLost: false,
                notes: Self.uniqueNotes(outcome.notes),
                timings: timings,
                reason: outcome.summary == nil ? outcome.reason : nil
            )
        }

        let summaryStartedAt = dependencies.now()
        let attempt: SummaryAttempt
        do {
            attempt = try await Self.makeSummary(
                question: snapshot.question,
                leadTitle: snapshot.leadTitle,
                intent: snapshot.intent,
                sources: snapshot.sources,
                candidateCount: snapshot.candidateCount,
                readCount: snapshot.readCount,
                dependencies: dependencies,
                limits: limits.normalized,
                deadline: deadline,
                stillAuthorized: stillAuthorized
            )
        } catch let cancelled as SummaryCancelled {
            var timings = ReaderAutoSearchTimings()
            timings.summaryMilliseconds = Self.milliseconds(since: summaryStartedAt, now: dependencies.now)
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: nil,
                dispatches: max(0, cancelled.dispatches),
                authorizationLost: false,
                notes: [],
                timings: timings
            )
        } catch is CancellationError {
            var timings = ReaderAutoSearchTimings()
            timings.summaryMilliseconds = Self.milliseconds(since: summaryStartedAt, now: dependencies.now)
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: nil,
                dispatches: 0,
                authorizationLost: false,
                notes: [],
                timings: timings
            )
        } catch {
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: ReaderAutoSearchSummaryFailure(outcome: .transport, code: "request_failed"),
                outcome: .transport,
                dispatches: 0,
                authorizationLost: false,
                notes: [.summaryFailed]
            )
        }

        var notes = attempt.notes
        if attempt.authorizationLost {
            notes.append(.notAuthorized)
        }
        var timings = ReaderAutoSearchTimings()
        timings.summaryMilliseconds = Self.milliseconds(since: summaryStartedAt, now: dependencies.now)
        // Check cancellation after the final suspension, including revocation.
        if !attempt.authorizationLost {
            guard await stillAuthorized() else {
                return ReaderAutoSearchSummaryRetryResult(
                    summary: nil,
                    failure: ReaderAutoSearchSummaryFailure(
                        outcome: .configuration,
                        code: "authorization_changed"
                    ),
                    outcome: .configuration,
                    dispatches: attempt.dispatches,
                    authorizationLost: true,
                    notes: Self.uniqueNotes(notes + [.notAuthorized]),
                    timings: timings
                )
            }
        }
        guard !Task.isCancelled else {
            return ReaderAutoSearchSummaryRetryResult(
                summary: nil,
                failure: nil,
                dispatches: attempt.dispatches,
                authorizationLost: false,
                notes: [],
                timings: timings
            )
        }
        if attempt.summary != nil || attempt.outcome == .noInsight {
            // A response that validates after the deadline is late; it must not
            // be written back into this session.
            guard dependencies.now() < deadline else {
                return ReaderAutoSearchSummaryRetryResult(
                    summary: nil,
                    failure: ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline"),
                    outcome: .timeout,
                    dispatches: attempt.dispatches,
                    authorizationLost: false,
                    notes: [.deadlineReached],
                    timings: timings
                )
            }
        }
        return ReaderAutoSearchSummaryRetryResult(
            summary: attempt.summary,
            failure: attempt.failure,
            outcome: attempt.outcome,
            dispatches: attempt.dispatches,
            authorizationLost: attempt.authorizationLost,
            notes: Self.uniqueNotes(notes),
            timings: timings,
            reason: attempt.summary == nil ? attempt.reason : nil
        )
    }

    // MARK: - Session

    private static func execute(
        query: String,
        runID: UUID? = nil,
        dependencies: ReaderAutoSearchDependencies,
        limits: ReaderAutoSearchLimits,
        h2Sink: ReaderSearchDeliverySink? = nil,
        onRunContext: @escaping @Sendable (ReaderAutoSearchRunContext) -> Void = { _ in },
        emit: @escaping @Sendable (ReaderAutoSearchEvent) -> Void
    ) async {
        // Every exit path (normal completion, exhausted budget, cancellation,
        // invalidation) releases this run's isolated retrieval cache. The
        // provided hook is idempotent; retrySummary never calls it.
        defer { dependencies.invalidateRun() }
        let sanitized = SecurityPolicies.sanitizeUserInput(query)
        let authorization = await dependencies.authorize()
        emit(.authorization(authorization))
        if let h2Sink {
            await MainActor.run {
                h2Sink.setAuthorizationEpoch(authorization.epoch)
            }
        }

        let intent = ReaderAutoSearchIntentDetector.analyze(
            query: sanitized,
            networkAllowed: await dependencies.networkAvailable(),
            authorization: authorization
        )
        emit(.intent(intent))

        guard !intent.query.isEmpty else {
            emit(.local(.empty))
            emit(.ended(.localOnly(.emptyQuery)))
            return
        }

        let localItems = await dependencies.localSearch(intent.query)
        let localBatch = ReaderAutoSearchLocalBatch(query: intent.query, items: localItems)
        emit(.local(localBatch))

        var diagnostics = ReaderAutoSearchDiagnostics()
        diagnostics.stage = .search
        if let reason = intent.localOnlyReason {
            diagnostics.add(localOnlyNote(reason))
            emit(.ended(.localOnly(reason)))
            return
        }

        guard !Task.isCancelled else { return }
        if !authorization.isGranted {
            emit(.ended(.localOnly(.notAuthorized)))
            return
        }

        let capturedEpoch = authorization.epoch
        let authorize = dependencies.authorize
        let stillAuthorized: @Sendable () async -> Bool = {
            let current = await authorize()
            return current.isGranted && current.epoch == capturedEpoch
        }
        guard await stillAuthorized() else {
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }

        let now = dependencies.now
        let runStartedAt = now()
        let absoluteDeadline = runStartedAt.addingTimeInterval(limits.totalDeadline)
        // Choose the model path once, before any model dispatch. A missing
        // local package always keeps the legacy loop; with the package linked
        // the H2 session callback and the production runtime use AI Core as the
        // single model loop. Test-injected dependencies without a runtime keep
        // the legacy runner unless they use the H2 entry point.
        let useHarness = ReaderSearchHarnessAdapter.isAvailable
            && (h2Sink != nil || dependencies.summaryRuntime != nil)
        // Keep part of the absolute deadline free for the model. Search and
        // page reads stop at the earlier phase cutoff, so a run that uses its
        // whole fetch budget still has time to generate an evidence-bound
        // summary. The absolute deadline itself is unchanged. A run that can
        // never summarise (no model / no read target) must not lose this time.
        let model = dependencies.model.trimmingCharacters(in: .whitespacesAndNewlines)
        // An explicit navigation destination ("苹果 官网", "official website")
        // wants the link, not an AI reading of the landing page. A content
        // query that merely mentions official documentation ("官方文档 更新")
        // must still be read. A zero summary-dispatch budget likewise keeps
        // the web list but never fetches a page or asks a model.
        let navigational = Self.isNavigationalQuery(intent.query)
        let summaryBlock = dependencies.summaryBlock
        let reservesSummaryTime = !model.isEmpty
            && limits.targetReadPages > 0
            && limits.maxReadDispatches > 0
            && limits.maxSummaryDispatches > 0
            && !navigational
            && summaryBlock == nil
        let phaseDeadline = absoluteDeadline.addingTimeInterval(
            reservesSummaryTime ? -limits.summaryReserve : 0
        )
        let settings = dependencies.searchSettings
        let ticket = SearchAttemptTicket(
            limit: limits.maxSearchDispatches,
            trafficClass: .automaticSearch,
            automaticDailyLimit: settings.automaticDailyLimit
        )
        let localURLs = Set(localItems.map(\.canonicalURL).filter { !$0.isEmpty })

        // Zero-dispatch pre-read. It starts from the first on-topic batch and
        // runs while the aggregator continues its bounded completion checks.
        // A run without a summary has no reason to prepare page text, so its
        // pre-read budget is zero even if a caller passed standard limits.
        var preReadLimits = limits
        if !reservesSummaryTime {
            preReadLimits.targetReadPages = 0
            preReadLimits.maxReadDispatches = 0
        }
        let preReader = ReaderAutoSearchPreReader(
            prefetch: dependencies.prefetch,
            limits: preReadLimits,
            deadline: phaseDeadline,
            now: now,
            isAllowed: stillAuthorized
        )
        defer { preReader.cancel() }

        // Keep the user's original wording; derived variants carry the same
        // recency so no phase can widen the window on its own.
        let planned = QueryPlanner.plan(
            question: intent.query,
            scope: .web,
            page: nil,
            language: dependencies.language
        )
        let basePlan = EvidenceQueryPlan(
            queries: planned.queries.map {
                EvidenceQuery(text: $0.text, recency: intent.recency, role: $0.role)
            },
            recency: intent.recency
        )
        let plan = ReaderAutoSearchResearchPlanner.plan(
            base: basePlan,
            question: intent.query,
            intent: intent,
            language: dependencies.language,
            maxQueries: limits.maxQueries
        )

        let runGate = ReaderAutoSearchRunGate()
        let searchLedger = ReaderAutoSearchSearchLedger(
            plan: plan,
            intent: intent,
            language: dependencies.language,
            settings: settings,
            localURLs: localURLs,
            search: dependencies.search,
            ticket: ticket,
            limits: limits,
            deadline: phaseDeadline,
            now: now,
            isAllowed: stillAuthorized,
            gate: runGate
        )
        let readLedger = ReaderAutoSearchReadLedger(
            limits: limits,
            deadline: phaseDeadline,
            now: now,
            isAllowed: stillAuthorized,
            gate: runGate
        )
        let readHandler: ReaderAutoSearchPageReader.ReadHandler = { hit in
            if let prefetched = preReader.document(for: hit.url) {
                return .document(prefetched)
            }
            return try await dependencies.read(hit)
        }
        let runContext = ReaderAutoSearchRunContext(
            runID: runID ?? UUID(),
            authorizationEpoch: capturedEpoch,
            limits: limits,
            phaseDeadline: phaseDeadline,
            absoluteDeadline: absoluteDeadline,
            gate: runGate,
            searchLedger: searchLedger,
            readLedger: readLedger,
            preReader: preReader,
            readHandler: readHandler,
            isAllowed: stillAuthorized,
            invalidateClosure: dependencies.invalidateRun
        )
        defer {
            runContext.recordStage(.completed)
            runContext.invalidate()
        }
        onRunContext(runContext)

        let aggregation = await searchLedger.runInitial(onUpdate: { batch in
            preReader.observe(batch)
            emit(.candidates(batch))
        })
        diagnostics.timings.searchMilliseconds = Self.milliseconds(since: runStartedAt, now: now)

        if aggregation.aborted {
            if Task.isCancelled { return }
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }

        diagnostics.queryCount = aggregation.queries.count
        diagnostics.searchDispatches = aggregation.dispatchCount
        diagnostics.candidateCount = aggregation.candidates.count
        if aggregation.reachedDeadline, aggregation.candidates.isEmpty {
            // No candidate can reach the model, so the earlier phase cutoff is
            // the honest explanation for an empty web section.
            diagnostics.add(.deadlineReached)
        }
        if aggregation.noProviders {
            diagnostics.add(.noProviders)
            emit(.ended(.localOnly(.noProviders)))
            return
        }

        // One final snapshot, so the UI knows the search stage is over even
        // when the last update was the first one.
        let finalBatch = ReaderAutoSearchCandidateBatch(
            revision: aggregation.revision + 1,
            query: intent.query,
            candidates: aggregation.candidates,
            providers: aggregation.providers,
            queryCount: aggregation.queries.count,
            dispatchCount: aggregation.dispatchCount,
            failovers: aggregation.failovers,
            failures: aggregation.failures,
            isFinal: true
        )
        emit(.candidates(finalBatch))

        if aggregation.stoppedByAutomaticQuotaUnavailable {
            diagnostics.add(.automaticQuotaUnavailable)
            if aggregation.candidates.isEmpty {
                emit(.ended(.localOnly(.automaticQuotaUnavailable)))
                return
            }
        }
        if aggregation.stoppedByAutomaticCap {
            diagnostics.add(.automaticBudgetUnavailable)
            if aggregation.candidates.isEmpty {
                emit(.ended(.localOnly(.automaticBudgetUnavailable)))
                return
            }
        }
        if aggregation.failures.contains(where: { $0.reason == .budgetExhausted }) {
            diagnostics.add(.budgetExhausted)
        }
        if aggregation.candidates.isEmpty {
            diagnostics.add(aggregation.anySucceeded ? .noResults : .searchUnavailable)
            if aggregation.failures.contains(where: { $0.reason == .automaticDailyCap }) {
                diagnostics.add(.automaticBudgetUnavailable)
            }
        } else if !aggregation.failures.isEmpty {
            diagnostics.add(.partialProviders)
        }
        if aggregation.partiallySatisfied {
            diagnostics.add(.partialResults)
        }
        if now() >= absoluteDeadline {
            diagnostics.add(.deadlineReached)
        }
        if aggregation.candidates.isEmpty {
            // Zero-candidate causes are known before any read/summary policy
            // decision. A quota refusal is carried by localOnly/diagnostics
            // notes; provider failure stays neutral rather than "no hits".
            if diagnostics.notes.contains(.automaticBudgetUnavailable)
                || diagnostics.notes.contains(.automaticQuotaUnavailable) {
                diagnostics.reason = nil
            } else if aggregation.reachedDeadline {
                diagnostics.reason = .searchTimeout
            } else if diagnostics.notes.contains(.searchUnavailable) || !aggregation.anySucceeded {
                diagnostics.reason = nil
            } else if navigational {
                // A navigation request stays navigation even when its web
                // rows were filtered out; the candidate list being empty is
                // not a relevance mismatch in that case.
                diagnostics.reason = .navigation
            } else {
                diagnostics.reason = aggregation.receivedHits ? .noRelevantHits : .noHits
            }
        }

        // Only an admitted, on-topic row may cost a page read. Task 1 already
        // filters every published batch; this guard keeps the read stage honest
        // if a caller ever hands back the unfiltered ranking.
        let admittedCandidates = aggregation.candidates.filter {
            $0.isOnTopic && $0.duplicateOf == nil
        }
        // The leading *public web* candidate title is only a short, untrusted
        // reference for "what the user can already see". It is never a local
        // result title, never evidence, and is kept only in this transient
        // snapshot (and as a labelled non-evidence line in the prompt).
        let leadTitle = ReaderAutoSearchSummaryBuilder.promptReference(
            admittedCandidates.first?.hit.title ?? ""
        )

        guard !Task.isCancelled else { return }
        guard await stillAuthorized() else {
            runContext.invalidate()
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }

        if !aggregation.candidates.isEmpty {
            if navigational {
                diagnostics.reason = .navigation
            } else if let summaryBlock {
                diagnostics.reason = summaryBlock
            } else if model.isEmpty {
                diagnostics.reason = .missingModel
            } else if limits.targetReadPages <= 0
                || limits.maxReadDispatches <= 0
                || limits.maxSummaryDispatches <= 0 {
                diagnostics.reason = .summaryDisabled
            }
        }

        // A run that can never summarise (no model, no remaining dispatch
        // budget, or an explicit navigation target) has no reason to fetch a
        // page: the web result list is already complete and the AI slot does
        // not exist. This keeps the search results and the session lifecycle
        // unchanged; it is not a failure.
        guard reservesSummaryTime else {
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: false,
                diagnostics: diagnostics
            ))))
            return
        }

        // Nothing on-topic reached the session, so there is nothing worth
        // reading and nothing to ask a model about. The web section still shows
        // its own honest explanation; this is not a provider failure.
        guard !admittedCandidates.isEmpty else {
            emit(.pages([]))
            diagnostics.add(.noReadablePages)
            diagnostics.add(.insufficientEvidence)
            diagnostics.summaryOutcome = .noEvidence
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: false,
                diagnostics: diagnostics
            ))))
            return
        }

        let readStartedAt = now()
        diagnostics.stage = .read
        runContext.recordStage(.read)
        // The prefetch opens no socket; this wait only bounds inline/cache
        // lookups and is itself raced against the phase deadline by the
        // pre-reader. Reusing these documents below means a prefetched page is
        // never fetched a second time.
        await preReader.waitUntilFinished()
        guard !Task.isCancelled else { return }
        let hits = admittedCandidates.map(\.hit)
        let readResult = await ReaderAutoSearchPageReader.read(
            candidates: hits,
            read: readHandler,
            ledger: readLedger,
            onDispatch: { index, total in
                emit(.reading(dispatched: index, total: total))
            }
        )
        diagnostics.timings.readMilliseconds = Self.milliseconds(since: readStartedAt, now: now)
        diagnostics.readDispatches = readResult.dispatches
        diagnostics.pageCount = readResult.pages.count

        if readResult.aborted {
            if Task.isCancelled { return }
            runContext.invalidate()
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }
        guard !Task.isCancelled else { return }
        if now() >= absoluteDeadline {
            diagnostics.add(.deadlineReached)
        }
        if readResult.pages.contains(where: { $0.duplicateOf != nil }) {
            diagnostics.add(.duplicatePages)
        }

        // The only source assessment in the automatic path is the app's
        // readability heuristic: no extra model call, no "verification" claim.
        let assessed = EvidenceAssessor.heuristic(
            question: intent.query,
            sources: readResult.pages
        )
        // A strict relative window ("today", "this week") means only a page
        // with a known date inside that window may support the conclusion.
        // A provider can ignore its own recency parameter; a stale page must
        // not be re-labelled as current, and an undated page must not stand in
        // for one. Both stay in the page event so the UI can still explain
        // them, but they never enter the summary's source list.
        //
        // Admission was decided on the search hit. Before an excerpt reaches a
        // model, the same classifier is applied once more to the actual text
        // that would be sent. The prompt only carries
        // `ReaderAutoSearchSummaryBuilder.maxSourceCharacters` per page, so
        // that is the entire scope for admission, quote checks and the
        // retry snapshot. A page title is never a substitute for its body.
        let windowDays = intent.hasStrictTimeWindow ? intent.recency.days : nil
        let windowCutoff = windowDays.map {
            now().addingTimeInterval(-Double($0) * 86_400)
        }
        let relevance = ReaderAutoSearchRelevance(query: intent.query)
        let excerptLimit = ReaderAutoSearchSummaryBuilder.maxSourceCharacters
        var sawMetricMismatch = false
        var remaining = ReaderAutoSearchSummaryBuilder.maxTotalCharacters
        var summarySources: [AISearchSource] = []
        for source in assessed.sources {
            guard remaining > 0 else { break }
            guard source.duplicateOf == nil,
                  source.assessment?.adoption != .rejected else { continue }
            if let windowCutoff {
                guard let published = source.publishedAt, published >= windowCutoff else {
                    continue
                }
            }
            let excerpt = AISearchPrompts.sanitize(source.text, limit: min(excerptLimit, remaining))
            guard !excerpt.isEmpty else { continue }
            switch relevance.classify(excerpt) {
            case .relevant:
                remaining -= excerpt.count
                summarySources.append(AISearchSource(
                    index: summarySources.count + 1,
                    url: source.url,
                    title: source.title,
                    text: excerpt,
                    textLimit: excerptLimit,
                    publishedAt: source.publishedAt,
                    fetchedAt: source.fetchedAt,
                    origin: source.origin,
                    provider: source.provider,
                    assessment: source.assessment
                ))
            case .metricMismatch:
                // Same-topic text that states a different amount. Remember it
                // even if another page is merely off topic: when no usable
                // source remains, the metric hint is the honest explanation.
                sawMetricMismatch = true
            case .offTopic:
                continue
            }
        }
        diagnostics.adoptedCount = summarySources.count
        guard await stillAuthorized() else {
            runContext.invalidate()
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }
        guard !Task.isCancelled else { return }
        emit(.pages(assessed.sources))

        guard !summarySources.isEmpty else {
            if sawMetricMismatch {
                // Readable, same-topic pages state another amount and no other
                // page survived. Keep the list, skip the model, and leave one
                // honest line to the UI.
                diagnostics.add(.metricMismatch)
                diagnostics.summaryOutcome = .noInsight
                diagnostics.reason = nil
            } else {
                diagnostics.reason = Self.unadoptedPageReason(
                    readResult: readResult,
                    assessedSources: assessed.sources,
                    relevance: relevance,
                    windowCutoff: windowCutoff
                )
                diagnostics.add(.noReadablePages)
                diagnostics.add(.insufficientEvidence)
                diagnostics.summaryOutcome = .noEvidence
            }
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: false,
                diagnostics: diagnostics
            ))))
            return
        }

        if useHarness {
            let summaryStartedAt = now()
            diagnostics.stage = .summary
            runContext.recordStage(.summary)
            // The model/tool loop owns a bounded window from this point so a
            // pre-planned expansion and one optional second-round search can
            // finish without borrowing time that search/read already spent.
            let summaryDeadline: Date
            if limits.totalDeadline > 0 {
                let window = min(15, max(6, limits.totalDeadline))
                summaryDeadline = max(
                    absoluteDeadline,
                    summaryStartedAt.addingTimeInterval(window)
                )
            } else {
                summaryDeadline = absoluteDeadline
            }
            await runContext.extendSupplementDeadlines(to: summaryDeadline)
            let harnessContext = ReaderSearchHarnessContext(
                runID: runContext.runID,
                authorizationEpoch: capturedEpoch,
                operation: .initial,
                protocolMode: h2Sink != nil ? .h2Incremental : .h1Bridge,
                question: intent.query,
                originalQuery: query,
                intent: intent,
                sources: summarySources,
                leadTitle: leadTitle,
                candidateCount: aggregation.candidates.count,
                readCount: readResult.pages.count,
                language: dependencies.language,
                model: dependencies.model,
                thinking: dependencies.thinking,
                limits: limits,
                searchSettings: dependencies.searchSettings,
                absoluteDeadline: summaryDeadline,
                phaseDeadline: phaseDeadline,
                now: now,
                existingUsage: ReaderSearchHarnessExistingUsage(
                    queryCount: aggregation.queries.count,
                    searchDispatches: aggregation.dispatchCount,
                    candidateCount: aggregation.candidates.count,
                    readDispatches: readResult.dispatches,
                    pageCount: readResult.pages.count
                ),
                candidateBatch: finalBatch,
                runContext: runContext,
                visibleEvidenceOverride: nil,
                dependencies: dependencies,
                capabilities: .lightResearch
            )
            let outcome = await ReaderSearchHarnessAdapter.run(
                context: harnessContext,
                sink: h2Sink,
                stillAuthorized: stillAuthorized
            )
            diagnostics.timings.summaryMilliseconds = Self.milliseconds(
                since: summaryStartedAt,
                now: now
            )
            if Task.isCancelled || outcome.cancelled {
                return
            }
            let stillAllowed = await stillAuthorized()
            if outcome.authorizationLost || !stillAllowed {
                runContext.invalidate()
                emit(.authorizationLost)
                emit(.ended(.invalidated))
                return
            }
            var finalOutcome = outcome
            if h2Sink == nil,
               finalOutcome.summary != nil || finalOutcome.outcome == .noInsight,
               now() >= summaryDeadline {
                finalOutcome.summary = nil
                finalOutcome.failure = ReaderAutoSearchSummaryFailure(
                    outcome: .timeout,
                    code: "deadline"
                )
                finalOutcome.outcome = .timeout
                finalOutcome.notes = [.deadlineReached]
                finalOutcome.reason = nil
            }
            diagnostics.summaryDispatches = finalOutcome.dispatches
            if h2Sink == nil, let snapshot = finalOutcome.summaryEvidence {
                emit(.summaryEvidence(snapshot))
            }
            for note in finalOutcome.notes {
                diagnostics.add(note)
            }
            diagnostics.summaryOutcome = finalOutcome.outcome
            diagnostics.summaryFailure = finalOutcome.failure
            if let summary = finalOutcome.summary {
                diagnostics.recordSummarySuccess()
                diagnostics.reason = nil
                if h2Sink == nil {
                    emit(.summary(summary))
                }
            } else if let reason = finalOutcome.reason {
                diagnostics.reason = reason
            }
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: finalOutcome.summary != nil,
                diagnostics: diagnostics
            ))))
            return
        }

        let evidence = ReaderAutoSearchEvidenceSnapshot(
            question: intent.query,
            originalQuery: query,
            intent: intent,
            sources: summarySources,
            leadTitle: leadTitle,
            candidateCount: aggregation.candidates.count,
            readCount: readResult.pages.count,
            authorizationEpoch: capturedEpoch,
            createdAt: now(),
            model: dependencies.model,
            thinking: dependencies.thinking
        )
        // The snapshot is the only thing a retry may reuse. It is emitted only
        // after the run has decided these pages are adopted, so the UI cannot
        // retry from a page that was rejected or read outside the window.
        guard !Task.isCancelled else { return }
        emit(.summaryEvidence(evidence))

        // The absolute deadline covers model generation too. Once it is past,
        // no model dispatch may start and no late summary may be emitted;
        // candidates and pages already emitted stay valid.
        guard now() < absoluteDeadline else {
            diagnostics.add(.deadlineReached)
            diagnostics.recordSummaryFailure(
                ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline")
            )
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: false,
                diagnostics: diagnostics
            ))))
            return
        }

        let summaryStartedAt = now()
        diagnostics.stage = .summary
        runContext.recordStage(.summary)
        let attempt: SummaryAttempt
        do {
            attempt = try await makeSummary(
                question: intent.query,
                leadTitle: leadTitle,
                intent: intent,
                sources: summarySources,
                candidateCount: aggregation.candidates.count,
                readCount: readResult.pages.count,
                dependencies: dependencies,
                limits: limits,
                deadline: absoluteDeadline,
                stillAuthorized: stillAuthorized
            )
        } catch is SummaryCancelled {
            return
        } catch is CancellationError {
            return
        } catch {
            diagnostics.add(.summaryFailed)
            diagnostics.recordSummaryFailure(
                ReaderAutoSearchSummaryFailure(outcome: .transport, code: "unexpected")
            )
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: false,
                diagnostics: diagnostics
            ))))
            return
        }
        diagnostics.timings.summaryMilliseconds = Self.milliseconds(since: summaryStartedAt, now: now)

        diagnostics.summaryDispatches = attempt.dispatches
        if attempt.authorizationLost {
            runContext.invalidate()
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }
        // Validation runs after the last response check. Re-check cancellation
        // and authorization before any decision from this attempt is published.
        guard !Task.isCancelled else { return }
        guard await stillAuthorized() else {
            runContext.invalidate()
            emit(.authorizationLost)
            emit(.ended(.invalidated))
            return
        }
        guard !Task.isCancelled else { return }
        if (attempt.summary != nil || attempt.outcome == .noInsight), now() >= absoluteDeadline {
            diagnostics.add(.deadlineReached)
            diagnostics.recordSummaryFailure(
                ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline")
            )
            emit(.ended(.completed(ReaderAutoSearchCompletion(
                searchedWeb: true,
                producedSummary: false,
                diagnostics: diagnostics
            ))))
            return
        }
        for note in attempt.notes { diagnostics.add(note) }
        diagnostics.summaryOutcome = attempt.outcome
        diagnostics.summaryFailure = attempt.failure
        if let summary = attempt.summary {
            diagnostics.recordSummarySuccess()
            diagnostics.reason = nil
            emit(.summary(summary))
        } else if let reason = attempt.reason {
            diagnostics.reason = reason
        }
        emit(.ended(.completed(ReaderAutoSearchCompletion(
            searchedWeb: true,
            producedSummary: attempt.summary != nil,
            diagnostics: diagnostics
        ))))
    }

    // MARK: - Summary

    private struct SummaryAttempt: Sendable {
        var summary: ReaderAutoSearchSummary?
        /// The honest end state of this attempt. `.noInsight` is a deliberate
        /// abstention, not a failure; `.success` only appears with a summary.
        var outcome: ReaderAutoSearchSummaryOutcome
        /// Only a real failure. Abstention never fabricates one.
        var failure: ReaderAutoSearchSummaryFailure?
        var notes: [ReaderAutoSearchNote]
        var dispatches: Int
        var authorizationLost: Bool
        var reason: ReaderAutoSearchReason? = nil
    }

    /// Cancellation while a retry/initial summary loop is unwinding carries
    /// the already-counted dispatches so the cancellation branch cannot erase
    /// them. It is not reported as a transport failure.
    private struct SummaryCancelled: Error, Sendable {
        let dispatches: Int
    }

    /// The model call is mapped to plain data inside the deadline race; the
    /// race never carries an `Error` across its continuation.
    private enum SummaryCall: Sendable {
        case response(AIChatResponse)
        case quota
        case failed(ReaderAutoSearchSummaryFailure)
        case cancelled
    }

    private static func makeSummary(
        question: String,
        leadTitle: String,
        intent: ReaderAutoSearchIntent,
        sources: [AISearchSource],
        candidateCount: Int,
        readCount: Int,
        dependencies: ReaderAutoSearchDependencies,
        limits: ReaderAutoSearchLimits,
        deadline: Date,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async throws -> SummaryAttempt {
        var transientNotes: [ReaderAutoSearchNote] = []
        var dispatches = 0
        var lastFailure: ReaderAutoSearchSummaryFailure?
        let maxDispatches = max(0, min(limits.maxSummaryDispatches, 2))
        guard maxDispatches > 0 else {
            transientNotes.append(.summarySkipped)
            return SummaryAttempt(
                summary: nil,
                outcome: .skip,
                failure: ReaderAutoSearchSummaryFailure(outcome: .skip, code: "dispatch_ceiling"),
                notes: transientNotes,
                dispatches: 0,
                authorizationLost: false
            )
        }

        let system = ReaderAutoSearchSummaryBuilder.systemPrompt(dependencies.language)
        let user = ReaderAutoSearchSummaryBuilder.userPrompt(
            question: question,
            intent: intent,
            sources: sources,
            language: dependencies.language,
            leadTitle: leadTitle
        )

        var validationResult: ReaderAutoSearchSummaryBuilder.Validation?
        var truncated = false

        summaryLoop: for attempt in 0..<maxDispatches {
            if Task.isCancelled {
                throw SummaryCancelled(dispatches: dispatches)
            }
            guard dependencies.now() < deadline else {
                transientNotes.append(.deadlineReached)
                lastFailure = ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline")
                break summaryLoop
            }
            guard await dependencies.canDispatchSummary() else {
                transientNotes.append(.summaryQuota)
                lastFailure = ReaderAutoSearchSummaryFailure(outcome: .skip, code: "quota")
                break summaryLoop
            }
            // Quota lookup can suspend across a consent change. Check the
            // captured epoch last, before starting the deadline race.
            guard await stillAuthorized() else {
                return SummaryAttempt(
                    summary: nil,
                    outcome: lastFailure?.outcome ?? .notAttempted,
                    failure: lastFailure,
                    notes: transientNotes,
                    dispatches: dispatches,
                    authorizationLost: true
                )
            }
            if Task.isCancelled {
                throw SummaryCancelled(dispatches: dispatches)
            }
            guard dependencies.now() < deadline else {
                transientNotes.append(.deadlineReached)
                lastFailure = ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline")
                break summaryLoop
            }

            var messages = [
                AIChatMessage(role: .system, content: system),
                AIChatMessage(role: .user, content: user),
            ]
            if attempt > 0 {
                messages.append(
                    AIChatMessage(
                        role: .user,
                        content: ReaderAutoSearchSummaryBuilder.repairSuffix(dependencies.language)
                    )
                )
            }
            let request = AIChatRequest(
                messages: messages,
                maxTokens: attempt == 0 ? 1_200 : 1_600,
                temperature: attempt == 0 ? 0.2 : 0.0
            )

            let call = await ReaderAutoSearchDeadline.run(
                deadline: deadline,
                now: dependencies.now
            ) {
                do {
                    return SummaryCall.response(try await dependencies.summarize(request))
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    let failure = classifySummaryFailure(error)
                    if failure.outcome == .skip {
                        return .quota
                    }
                    return .failed(failure)
                }
            }

            switch call {
            case .deadline:
                // The request may already have left the device and be billed.
                dispatches += 1
                transientNotes.append(.deadlineReached)
                lastFailure = ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline")
                break summaryLoop
            case .cancelled:
                throw SummaryCancelled(dispatches: dispatches)
            case .value(.cancelled):
                throw SummaryCancelled(dispatches: dispatches)
            case .value(.quota):
                // A quota refusal happens before an HTTP dispatch.
                transientNotes.append(.summaryQuota)
                lastFailure = ReaderAutoSearchSummaryFailure(outcome: .skip, code: "quota")
                break summaryLoop
            case .value(.failed(let failure)):
                if failure.dispatchedBeforeFailure {
                    dispatches += 1
                }
                transientNotes.append(.summaryFailed)
                lastFailure = failure
                // HTTP request rejection can also be classified as validation.
                // Only the response path below can repair invalid citations.
                if failure.outcome == .parse {
                    continue summaryLoop
                }
                break summaryLoop
            case .value(.response(let response)):
                // The call returned, so it was dispatched.
                dispatches += 1
                // Belt and braces: if scheduling let a late value win the race,
                // it is not a summary for this session.
                guard dependencies.now() < deadline else {
                    transientNotes.append(.deadlineReached)
                    lastFailure = ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "deadline")
                    break summaryLoop
                }
                guard await stillAuthorized() else {
                    return SummaryAttempt(
                        summary: nil,
                        outcome: lastFailure?.outcome ?? .notAttempted,
                        failure: lastFailure,
                        notes: transientNotes,
                        dispatches: dispatches,
                        authorizationLost: true
                    )
                }
                truncated = truncated || response.truncated

                guard let payload = ReaderAutoSearchSummaryBuilder.parse(response.text) else {
                    transientNotes.append(.summaryFailed)
                    lastFailure = ReaderAutoSearchSummaryFailure(outcome: .parse, code: "parse")
                    continue summaryLoop
                }
                let validation = ReaderAutoSearchSummaryBuilder.validate(
                    payload: payload,
                    sources: sources,
                    language: dependencies.language,
                    question: question,
                    leadTitle: leadTitle
                )
                validationResult = validation

                // An explicit [] is a valid abstention. Missing/null points
                // and malformed evidence still get the bounded format repair.
                var notes = validation.notes
                if payload.points?.isEmpty == true, validation.rejectedPoints == 0,
                   !notes.contains(.conflictingSources) {
                    notes.append(.noIncrement)
                }
                if notes.contains(.conflictingSources) ||
                    (validation.points.isEmpty &&
                        (notes.contains(.noIncrement) || notes.contains(.metricMismatch))) {
                    return SummaryAttempt(
                        summary: nil,
                        outcome: .noInsight,
                        failure: nil,
                        notes: resolvedNotes(transientNotes + notes),
                        dispatches: dispatches,
                        authorizationLost: false,
                        reason: validation.reason
                    )
                }
                if validation.points.isEmpty {
                    // Malformed quotes still get the existing one bounded
                    // repair attempt.
                    lastFailure = ReaderAutoSearchSummaryFailure(
                        outcome: .validation,
                        code: "validation"
                    )
                    continue summaryLoop
                }
                break summaryLoop
            }
        }

        guard let validation = validationResult, !validation.points.isEmpty else {
            let notes = transientNotes + (validationResult?.notes ?? [])
            return SummaryAttempt(
                summary: nil,
                outcome: lastFailure?.outcome ?? .notAttempted,
                failure: lastFailure,
                notes: uniqueNotes(notes),
                dispatches: dispatches,
                authorizationLost: false,
                reason: validationResult?.reason
            )
        }

        if truncated { transientNotes.append(.truncatedSummary) }
        let notes = Self.resolvedNotes(transientNotes + validation.notes)
        let summary = ReaderAutoSearchSummary(
            question: question,
            kind: intent.kind,
            points: validation.points,
            sources: sources,
            conflicts: validation.conflicts,
            notes: notes,
            // The heuristic reader never establishes a primary source, so the
            // honest ceiling is "external, limited" even when every point has
            // an exact quote. A verified quote is not a verified publisher.
            basis: .externalLimited,
            candidateCount: candidateCount,
            readCount: readCount,
            model: dependencies.model,
            thinking: dependencies.thinking,
            generatedAt: dependencies.now(),
            truncated: truncated
        )
        return SummaryAttempt(
            summary: summary,
            outcome: .success,
            failure: nil,
            notes: notes,
            dispatches: dispatches,
            authorizationLost: false
        )
    }

    /// A resolved outcome must not keep an error note from an earlier attempt.
    /// Parse/validation failures are still reported when the final result is a
    /// real failure, not when the same run later succeeds or abstains.
    private static func resolvedNotes(
        _ notes: [ReaderAutoSearchNote]
    ) -> [ReaderAutoSearchNote] {
        uniqueNotes(notes.filter { $0 != .summaryFailed })
    }

    private enum UnadoptedPageOutcome: Sendable, Equatable {
        case short
        case duplicate
        case outsideWindow
        case undated
        case subjectMismatch
        case metricMismatch
        case noText
        case unusable
        case relevant
        case timeout
        case failure
    }

    /// Converts the page-reader statuses and prompt-visible page outcomes into
    /// one proven non-adoption reason. Mixed evidence stays neutral
    /// (`.insufficientText`) instead of guessing timeout/staleness/subject.
    private static func unadoptedPageReason(
        readResult: ReaderAutoSearchReadResult,
        assessedSources: [AISearchSource],
        relevance: ReaderAutoSearchRelevance,
        windowCutoff: Date?
    ) -> ReaderAutoSearchReason {
        let attemptedStatuses = readResult.statuses.filter { status in
            if case .skipped = status { return false }
            return true
        }
        if readResult.pages.isEmpty {
            let allSkipped = attemptedStatuses.isEmpty
            let allTimedOut = !attemptedStatuses.isEmpty && attemptedStatuses.allSatisfy { status in
                if case .failed(.timeout) = status { return true }
                return false
            }
            if (readResult.reachedDeadline && allSkipped) || allTimedOut {
                return .readTimeout
            }
        }

        var outcomes: [UnadoptedPageOutcome] = []
        var sourceIndex = 0
        for status in readResult.statuses {
            switch status {
            case .skipped:
                continue
            case .tooShort:
                outcomes.append(.short)
            case .failed(let failure):
                outcomes.append(failure == .timeout ? .timeout : .failure)
            case .read:
                guard sourceIndex < assessedSources.count else {
                    outcomes.append(.unusable)
                    continue
                }
                let source = assessedSources[sourceIndex]
                sourceIndex += 1
                outcomes.append(
                    classifyPageOutcome(source, relevance: relevance, windowCutoff: windowCutoff)
                )
            }
        }
        guard !outcomes.isEmpty else { return .insufficientText }
        if outcomes.allSatisfy({ $0 == .short }) { return .tooShort }
        if outcomes.allSatisfy({ $0 == .outsideWindow }) { return .outsideWindow }
        if outcomes.allSatisfy({ $0 == .subjectMismatch }) { return .subjectMismatch }
        return .insufficientText
    }

    private static func classifyPageOutcome(
        _ source: AISearchSource,
        relevance: ReaderAutoSearchRelevance,
        windowCutoff: Date?
    ) -> UnadoptedPageOutcome {
        if source.duplicateOf != nil { return .duplicate }
        if let assessment = source.assessment, assessment.adoption == .rejected {
            switch assessment.reason {
            case .noMaterial: return .short
            case .duplicate: return .duplicate
            default: return .unusable
            }
        }
        if let windowCutoff {
            guard let published = source.publishedAt else { return .undated }
            if published < windowCutoff { return .outsideWindow }
        }
        let excerpt = AISearchPrompts.sanitize(
            source.text,
            limit: ReaderAutoSearchSummaryBuilder.maxSourceCharacters
        )
        guard !excerpt.isEmpty else { return .noText }
        switch relevance.classify(excerpt) {
        case .relevant: return .relevant
        case .offTopic: return .subjectMismatch
        case .metricMismatch: return .metricMismatch
        }
    }

    // MARK: - Failure classification

    /// Maps the client's typed errors to the side window's small, stable
    /// vocabulary. The raw error text is never carried: a transport error can
    /// contain a URL and a server error can echo part of the request.
    static func classifySummaryFailure(_ error: Error) -> ReaderAutoSearchSummaryFailure {
        if let error = error as? AIChatError {
            switch error {
            case .invalidURL:
                return ReaderAutoSearchSummaryFailure(outcome: .configuration, code: "invalid_endpoint")
            case .unauthorized:
                return ReaderAutoSearchSummaryFailure(outcome: .auth, code: "http_401")
            case .rateLimited:
                return ReaderAutoSearchSummaryFailure(outcome: .rateLimit, code: "http_429")
            case .server(let status):
                switch status {
                case 401, 403:
                    return ReaderAutoSearchSummaryFailure(outcome: .auth, code: "http_\(status)")
                case 429:
                    return ReaderAutoSearchSummaryFailure(outcome: .rateLimit, code: "http_429")
                case 400, 404, 405, 415, 422:
                    return ReaderAutoSearchSummaryFailure(outcome: .validation, code: "http_\(status)")
                case 500...599:
                    return ReaderAutoSearchSummaryFailure(outcome: .transport, code: "http_\(status)")
                default:
                    return ReaderAutoSearchSummaryFailure(outcome: .transport, code: "http")
                }
            case .timeout:
                return ReaderAutoSearchSummaryFailure(outcome: .timeout, code: "timeout")
            case .transport:
                return ReaderAutoSearchSummaryFailure(outcome: .transport, code: "transport")
            case .malformedResponse, .emptyResponse:
                return ReaderAutoSearchSummaryFailure(outcome: .parse, code: "parse")
            case .quotaUnavailable:
                return ReaderAutoSearchSummaryFailure(outcome: .skip, code: "quota")
            }
        }
        if let error = error as? AISearchError {
            switch error {
            case .configurationChanged:
                return ReaderAutoSearchSummaryFailure(outcome: .configuration, code: "configuration_changed")
            case .noKey, .keyReadFailed:
                return ReaderAutoSearchSummaryFailure(outcome: .auth, code: "no_key")
            case .noModel:
                return ReaderAutoSearchSummaryFailure(outcome: .configuration, code: "no_model")
            case .quotaUnavailable:
                return ReaderAutoSearchSummaryFailure(outcome: .skip, code: "quota")
            case .noPageText, .noSourcesReadable:
                return ReaderAutoSearchSummaryFailure(outcome: .noEvidence, code: "no_evidence")
            case .emptyQuestion, .searchFailed, .modelFailed:
                return ReaderAutoSearchSummaryFailure(outcome: .transport, code: "request_failed")
            }
        }
        return ReaderAutoSearchSummaryFailure(outcome: .transport, code: "request_failed")
    }

    /// True for an explicit navigation destination, not for a content query
    /// that happens to mention official material. Only a trailing brand/home
    /// marker counts: "苹果 官网" and "Apple official website" navigate, while
    /// "Swift 官方文档 更新" asks for the document's content.
    private static func isNavigationalQuery(_ query: String) -> Bool {
        let folded = query
            .folding(
                options: [.widthInsensitive, .caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。．.!！?？,，;；:："))
        guard !folded.isEmpty else { return false }
        if folded.hasSuffix("官网") || folded.hasSuffix("官方网站") { return true }
        let words = folded.split(whereSeparator: \.isWhitespace)
        return words.suffix(2).elementsEqual(["official", "website"])
            || words.suffix(2).elementsEqual(["official", "site"])
    }

    private static func milliseconds(
        since start: Date,
        now: @escaping @Sendable () -> Date
    ) -> Int {
        max(0, Int((now().timeIntervalSince(start) * 1_000).rounded()))
    }

    // MARK: - Helpers

    private static func uniqueNotes(_ notes: [ReaderAutoSearchNote]) -> [ReaderAutoSearchNote] {
        var result: [ReaderAutoSearchNote] = []
        for note in notes where !result.contains(note) {
            result.append(note)
        }
        return result
    }

    private static func localOnlyNote(_ reason: ReaderAutoSearchLocalOnlyReason) -> ReaderAutoSearchNote {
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
