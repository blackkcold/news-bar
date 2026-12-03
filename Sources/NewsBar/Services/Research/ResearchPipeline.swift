import Foundation

struct ResearchPipelineConfiguration: Sendable {
    var record: ResearchRecord
    var depth: ResearchDepth
    var language: AppLanguage
    var trendContext: String
    var defaultRecency: ResearchDefaultRecency
    var searchConfiguration: SearchRouterConfiguration
    /// Firecrawl key used only for the page-reading fallback; may be empty.
    var firecrawlAPIKey: String
    /// The app-wide AI limit captured at task creation. The quota ledger is the
    /// only gate; the research ledger keeps per-origin counts for display.
    var quotaPolicy: AIQuotaPolicy
    var taskDailyCap: Int
    /// Request-count cap for automatic search dispatches. This is independent
    /// of the currency-based AI quota policy.
    var automaticSearchDailyLimit: Int
    var seedSourceName: String?
    /// Re-checked at every phase boundary so a cancelled or superseded run
    /// stops before spending another network request.
    var isAllowed: @Sendable () async -> Bool
    /// When present, the run re-analyses a previous report instead of doing a
    /// full plan/search/extract pass. New materials are the only new inputs.
    var incremental: ResearchIncrementalContext?
    /// Explicit full re-research: bypass the page cache as well as the report
    /// reuse path.
    var forceRefresh: Bool

    init(
        record: ResearchRecord,
        depth: ResearchDepth,
        language: AppLanguage,
        trendContext: String,
        defaultRecency: ResearchDefaultRecency,
        searchConfiguration: SearchRouterConfiguration,
        firecrawlAPIKey: String,
        quotaPolicy: AIQuotaPolicy,
        taskDailyCap: Int,
        automaticSearchDailyLimit: Int = 20,
        seedSourceName: String? = nil,
        incremental: ResearchIncrementalContext? = nil,
        forceRefresh: Bool = false,
        isAllowed: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.record = record
        self.depth = depth
        self.language = language
        self.trendContext = trendContext
        self.defaultRecency = defaultRecency
        self.searchConfiguration = searchConfiguration
        self.firecrawlAPIKey = firecrawlAPIKey
        self.quotaPolicy = quotaPolicy
        self.taskDailyCap = taskDailyCap
        self.automaticSearchDailyLimit = AppSettings.validResearchAutoSearchDailyLimits
            .contains(automaticSearchDailyLimit) ? automaticSearchDailyLimit : 20
        self.seedSourceName = seedSourceName
        self.incremental = incremental
        self.forceRefresh = forceRefresh
        self.isAllowed = isAllowed
    }
}

private final class ResearchRunState {
    var aiCalls = 0
    var searchCalls = 0
    var pagesRead = 0
    var queriesCompleted = 0
    var failovers = 0
    var budgetExhausted = false
    var aiLimitReached = false
    var truncated = false
    var partial = false
    var usedProviders: Set<SearchProviderID> = []
}

/// The eight-stage evidence-backed pipeline. All side effects are injected so
/// the pipeline itself stays deterministic and testable: no URLSession, no
/// Keychain, no singleton reads.
struct ResearchPipeline: Sendable {
    typealias ProgressHandler = @Sendable (ResearchRun) async -> Void

    // MARK: - Gap round

    /// Angles that still need work after the first extraction pass. A partial
    /// angle (one verified fact) and an uncovered angle (none) are both gaps;
    /// the difference only decides how badly they are needed, not whether the
    /// question is worth asking.
    static func gapAngles(
        covered: Set<ResearchAngle>,
        partial: Set<ResearchAngle>,
        topicKind: ResearchTopicKind = .general
    ) -> [ResearchAngle] {
        ResearchAngle.allCases.filter {
            (!covered.contains($0) || partial.contains($0)) && topicKind.supports($0)
        }
    }

    /// One query per missing question, phrased as the question rather than as a
    /// paraphrase of the event. A query naming the same question as an earlier
    /// one would buy the same pages again, so it is dropped.
    static func gapQueries(
        title: String,
        angles: [ResearchAngle],
        language: AppLanguage,
        excluding earlierQueries: [String],
        excludingAngles: Set<ResearchAngle> = [],
        limit: Int
    ) -> [PlannedQuery] {
        guard limit > 0 else { return [] }
        var used = Set(earlierQueries.map(normalizeQuery))
        var queries: [PlannedQuery] = []

        for angle in angles where queries.count < limit {
            // A plan that already declared this angle is a plan that already
            // searched for it. Text comparison alone misses the paraphrase case
            // ("去年 同比 对比" versus "去年同期 数据"), which buys the same pages
            // a second time.
            guard !excludingAngles.contains(angle) else { continue }
            let text = gapQueryText(title: title, angle: angle, language: language)
            let key = normalizeQuery(text)
            guard !key.isEmpty, used.insert(key).inserted else { continue }
            queries.append(PlannedQuery(text: text, recency: nil, angle: angle))
        }
        return queries
    }

    /// Whitespace- and case-insensitive comparison of two query strings.
    /// Punctuation is kept: "销量 排名" and "销量  排名" are the same request,
    /// while "份额" and "占比" are legitimately different phrasings.
    static func normalizeQuery(_ text: String) -> String {
        text
            .folding(
                options: [.widthInsensitive, .caseInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }

    /// The question itself, in the search language. These are the same five
    /// questions the extraction prompt labels, so a gap query and an angle label
    /// cannot drift apart.
    static func gapQueryText(
        title: String,
        angle: ResearchAngle,
        language: AppLanguage
    ) -> String {
        if language == .en {
            switch angle {
            case .time: return "\(title) last year comparison"
            case .compare: return "\(title) compare other markets competitors"
            case .structure: return "\(title) rankings market share breakdown"
            case .cause: return "\(title) why cause policy impact"
            case .next: return "\(title) what happens next outlook"
            }
        }
        switch angle {
        case .time: return "\(title) 去年 同比 对比"
        case .compare: return "\(title) 其他市场 同行 对比"
        case .structure: return "\(title) 排名 份额 占比"
        case .cause: return "\(title) 原因 政策 影响"
        case .next: return "\(title) 接下来 预计 展望"
        }
    }

    /// One call is reserved for synthesis and one for a single remedy after it.
    /// The gap round only runs when a call remains beyond those two: a thin
    /// report beats no report.
    static let reservedAICallsForSynthesis = 2

    /// What to do when the synthesis response was not usable.
    ///
    /// Exactly one remedy is allowed, so that the worst case is the attempt plus
    /// one call — the two that `reservedAICallsForSynthesis` actually reserves.
    /// Before this was bounded, a truncated response used the enlarged-budget
    /// retry and then asked for a repair as well: three calls against two
    /// reserved, so the third was refused and the pass failed with "AI request
    /// failed" after every page had already been read and paid for.
    enum SynthesisRemedy: Equatable {
        /// Re-ask with a larger token budget. Truncation is a length problem, so
        /// more room is the remedy that can actually fix it.
        case enlargeBudget
        /// Re-emit from the broken text. Complete but unparseable output needs a
        /// second attempt at the same length, not more room.
        case repair
        /// The response is usable as it stands.
        case none
    }

    /// One attempt plus one remedy is the whole budget for writing a report.
    static let maxSynthesisAICalls = 1 + 1

    static func synthesisRemedy(truncated: Bool, parsed: Bool) -> SynthesisRemedy {
        // Truncation wins over parseability. A response can parse and still have
        // had content cut off the end, and the enlarged-budget retry is the only
        // thing that can recover it — skipping it would ship a silently
        // incomplete report as a limitation.
        if truncated { return .enlargeBudget }
        if parsed { return .none }
        return .repair
    }

    static func canAffordGapRound(aiCalls: Int, aiCallLimit: Int) -> Bool {
        gapRoundAllowance(aiCalls: aiCalls, aiCallLimit: aiCallLimit) > 0
    }

    /// How many AI calls the gap round may actually spend.
    ///
    /// `canAffordGapRound` only answered yes/no, and the round then derived its
    /// own page budget from `pageCount` — so a deep run with one spare call could
    /// still read eight pages, which is four extraction batches. Measured on a
    /// real deep run: planning plus four batches spent five of eight calls, the
    /// round passed the yes/no check, spent the remaining three, and synthesis
    /// failed with no report. The allowance is therefore an amount, not a flag.
    static func gapRoundAllowance(aiCalls: Int, aiCallLimit: Int) -> Int {
        max(0, aiCallLimit - aiCalls - reservedAICallsForSynthesis)
    }

    /// How many gap pages may be read, given the call allowance.
    ///
    /// One extraction batch is two pages and one AI call, so the page budget is
    /// the allowance times two. The profile's `gapPageCount` stays the hard
    /// ceiling: the round adds to the report, and it must not read more pages
    /// than the profile budgeted for it.
    static func gapPageBudget(allowance: Int, pageLimit: Int) -> Int {
        max(0, min(pageLimit, allowance * 2))
    }

    /// How many stage-2 queries may be in flight at once. Search providers
    /// rate-limit per account, and a burst that trips 429s costs more wall clock
    /// than the queue it replaced, so this stays small: three is enough to turn
    /// six serial dispatches into two waves.
    static let searchConcurrencyLimit = 3

    /// What one concurrent query reports back. A wave collects these instead of
    /// mutating the run counters from inside the task group, which keeps the
    /// accounting single-threaded and the hit order identical to planned order.
    private struct SearchWaveOutcome: Sendable {
        let offset: Int
        let batch: SearchBatch?
        let failed: Bool
        let forbiddenProviders: [SearchProviderID]
    }

    /// One dispatch inside a wave. Provider errors are answers, not failures: a
    /// query that exhausted every provider must not cancel its siblings, so
    /// only cancellation escapes.
    private static func dispatchSearch(
        router: SearchRouter,
        query: SearchQuery,
        configuration: SearchRouterConfiguration,
        forceRefresh: Bool,
        ticket: SearchAttemptTicket,
        offset: Int
    ) async throws -> SearchWaveOutcome {
        do {
            let batch = try await router.search(
                query,
                configuration: configuration,
                useCache: !forceRefresh,
                ticket: ticket
            )
            let forbidden = batch.failures.compactMap { failure -> SearchProviderID? in
                failure.reason == .forbidden ? failure.provider : nil
            }
            return SearchWaveOutcome(
                offset: offset,
                batch: batch,
                failed: false,
                forbiddenProviders: forbidden
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let unavailable as SearchUnavailableError {
            let forbidden = unavailable.failures.compactMap { failure -> SearchProviderID? in
                failure.reason == .forbidden ? failure.provider : nil
            }
            return SearchWaveOutcome(
                offset: offset,
                batch: nil,
                failed: true,
                forbiddenProviders: forbidden
            )
        } catch {
            return SearchWaveOutcome(
                offset: offset,
                batch: nil,
                failed: true,
                forbiddenProviders: []
            )
        }
    }

    // MARK: - Search rounds

    /// Why a pass stopped early.
    enum StopKind: Equatable, Sendable {
        /// The user or the session ended the pass. Nothing more may be spent.
        case cancelled
        /// The task's wall clock ran out. What has already been gathered stays
        /// usable: dropping it turns a recoverable pass into a lost one.
        case timeout
    }

    /// Why a search round stopped before its plan was exhausted.
    private enum SearchRoundAbort: Error {
        case cancelled
        case stopped(StopKind)
        /// The ledger could not record the spent requests. Continuing would
        /// spend budget the app cannot account for.
        case ledger
    }

    /// Everything one round reports back. The caller applies it to the run
    /// state so the accounting stays in one place, and both the event round and
    /// the gap round feed it the same way.
    private struct SearchWaveResult: Sendable {
        var hits: [SearchHit] = []
        var forbidden: Set<SearchProviderID> = []
        var failovers = 0
        var providers: Set<SearchProviderID> = []
        var anySucceeded = false
        var anyFailed = false
        var completed = 0
        var budgetExhausted = false
        /// Canonical URLs returned by a `site:`-restricted query that passed
        /// every gate. This is the only record of what the guided query itself
        /// produced: matching the target host alone cannot distinguish a guided
        /// hit from an ordinary query's hit on the same publisher.
        var targetedGatedURLs: Set<String> = []
    }

    /// Runs a plan through bounded-concurrency waves against one shared budget
    /// ticket. Extracted from stage 2 because the gap round issues its own plan
    /// and must behave identically: same cap, same budget, same planned-order
    /// hit list, same cancellation and ledger semantics.
    private func runSearchWaves(
        _ plan: [PlannedQuery],
        ticket: SearchAttemptTicket,
        blockedProviders: inout Set<SearchProviderID>,
        configuration: ResearchPipelineConfiguration,
        recency: SearchRecency,
        language: AppLanguage,
        /// The run's topic, used only to reject off-topic hits of a `site:`
        /// query. A strong domain still publishes its own home page, section
        /// pages and articles about other stories.
        topic: String,
        /// Evaluated between waves, never inside one. Returning true stops
        /// dispatching the remaining queries; pages already found are kept.
        /// The gap round does not pass this: its whole job is to chase the
        /// questions the first round could not answer.
        stopWhen: (([SearchHit]) -> Bool)? = nil,
        settle: () -> Bool,
        onWave: (_ completedInWave: Int) async -> Void,
        stopReason: () async -> StopKind?
    ) async throws -> SearchWaveResult {
        var result = SearchWaveResult()
        var offset = 0

        while offset < plan.count {
            // Between waves only. A wave in flight is three concurrent
            // dispatches; cancelling it would waste the requests already sent
            // and make the same plan come out differently under load. The
            // second wave is where the marginal queries live, so this is the
            // only place the check can save anything.
            if offset > 0, let stopWhen, stopWhen(result.hits) {
                break
            }
            if let kind = await stopReason() { throw SearchRoundAbort.stopped(kind) }
            // A query needs at least one dispatch, so a wave wider than the
            // remaining budget would only manufacture budget-exhausted failures
            // that say nothing about the providers.
            let waveSize = min(
                Self.searchConcurrencyLimit,
                ticket.remaining,
                plan.count - offset
            )
            guard waveSize > 0 else {
                result.budgetExhausted = true
                break
            }

            var queryConfiguration = configuration.searchConfiguration
            queryConfiguration.enabled.subtract(blockedProviders)
            let wave = Array(plan[offset..<(offset + waveSize)])
            let queries = wave.map { planned in
                SearchQuery(
                    text: planned.text,
                    recency: planned.recency ?? recency,
                    language: language.bcp47,
                    maxResults: 6
                )
            }

            let outcomes: [SearchWaveOutcome]
            do {
                outcomes = try await withThrowingTaskGroup(
                    of: SearchWaveOutcome.self
                ) { group in
                    for (index, query) in queries.enumerated() {
                        group.addTask {
                            try await Self.dispatchSearch(
                                router: searchRouter,
                                query: query,
                                configuration: queryConfiguration,
                                forceRefresh: configuration.forceRefresh,
                                ticket: ticket,
                                offset: offset + index
                            )
                        }
                    }
                    var collected: [SearchWaveOutcome] = []
                    collected.reserveCapacity(queries.count)
                    for try await outcome in group {
                        collected.append(outcome)
                    }
                    return collected
                }
            } catch is CancellationError {
                throw SearchRoundAbort.cancelled
            }

            guard settle() else { throw SearchRoundAbort.ledger }
            // Apply in planned order, not completion order: the hit list feeds
            // ranking, and a completion-order list would make the same report
            // come out differently on every run.
            for outcome in outcomes.sorted(by: { $0.offset < $1.offset }) {
                if let batch = outcome.batch {
                    result.anySucceeded = true
                    result.failovers += batch.failovers
                    result.providers.formUnion(batch.providers)
                    let gated = Self.gatedHits(
                        batch.hits,
                        for: plan[outcome.offset],
                        topic: topic
                    )
                    result.hits.append(contentsOf: gated)
                    if plan[outcome.offset].siteDomain != nil {
                        result.targetedGatedURLs.formUnion(gated.map(\.canonicalURL))
                    }
                } else if outcome.failed {
                    result.anyFailed = true
                }
                result.forbidden.formUnion(outcome.forbiddenProviders)
            }
            blockedProviders.formUnion(result.forbidden)
            result.completed += outcomes.count
            await onWave(outcomes.count)
            offset += waveSize
            if ticket.remaining <= 0, offset < plan.count {
                result.budgetExhausted = true
                break
            }
        }
        return result
    }

    let ai: any AIChatClienting
    let searchRouter: SearchRouter
    let pageReader: PageReader
    let ledger: ResearchLedger
    let quota: AIQuotaStore
    let now: @Sendable () -> Date

    init(
        ai: any AIChatClienting,
        searchRouter: SearchRouter,
        pageReader: PageReader,
        ledger: ResearchLedger = .shared,
        quota: AIQuotaStore = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.ai = ai
        self.searchRouter = searchRouter
        self.pageReader = pageReader
        self.ledger = ledger
        self.quota = quota
        self.now = now
    }

    func run(
        configuration: ResearchPipelineConfiguration,
        progress: @escaping ProgressHandler
    ) async -> ResearchExecution {
        let depth = configuration.depth
        let origin = configuration.record.run.origin
        let profile = DepthProfile.profile(for: depth, isAutomatic: origin.isAutomatic)
        let language = configuration.language
        let startedAt = now()
        let state = ResearchRunState()
        let incremental = configuration.incremental
        var progressFacts: [ResearchRunFact] = []

        var plannedQueries: [PlannedQuery] = []
        var plannedQueryCount = 0

        func snapshot(
            _ phase: ResearchRun.Phase,
            error: String? = nil,
            finished: Bool = false
        ) -> ResearchRun {
            ResearchRun(
                phase: phase,
                depth: depth,
                origin: origin,
                queriesPlanned: plannedQueryCount,
                queriesCompleted: state.queriesCompleted,
                pagesRead: state.pagesRead,
                aiCalls: state.aiCalls,
                searchCalls: state.searchCalls,
                progressFacts: progressFacts.isEmpty ? nil : progressFacts,
                startedAt: configuration.record.run.startedAt ?? startedAt,
                finishedAt: finished ? now() : nil,
                lastError: error
            )
        }

        func appendProgressFact(_ fact: ResearchRunFact) {
            guard !progressFacts.contains(where: { $0.id == fact.id }) else { return }
            progressFacts.append(fact)
            if progressFacts.count > 30 {
                progressFacts.removeFirst(progressFacts.count - 30)
            }
        }

        func fail(_ message: String) async -> ResearchExecution {
            await progress(snapshot(.done, error: message, finished: true))
            return .failure(message)
        }

        /// Why the pass must stop. Callers that only need to abort use
        /// `checkStop()`; the gap round needs the distinction, because a
        /// timeout there should cost the follow-up round, not the report the
        /// first round already built.
        func checkStopKind() async -> StopKind? {
            if Task.isCancelled { return .cancelled }
            if await configuration.isAllowed() == false { return .cancelled }
            if now().timeIntervalSince(startedAt) > DepthProfile.taskTimeout {
                return .timeout
            }
            return nil
        }

        func checkStop() async -> String? {
            switch await checkStopKind() {
            case .cancelled: return L10n.string("research.error.cancelled", language: language)
            case .timeout: return L10n.string("research.error.timeout", language: language)
            case nil: return nil
            }
        }

        func callAI(_ request: AIChatRequest) async -> AIChatResponse? {
            guard !Task.isCancelled else { return nil }
            guard state.aiCalls < profile.aiCallLimit else {
                state.aiLimitReached = true
                return nil
            }
            let price = ai.price
            let system = request.messages
                .filter { $0.role == .system }
                .map(\.content)
                .joined(separator: "\n\n")
            let user = request.messages
                .filter { $0.role != .system }
                .map(\.content)
                .joined(separator: "\n\n")
            let estimatedInput = AICostEstimator.estimateInputTokens(system: system, user: user)
            let reserved = price.map {
                AICostEstimator.reserveMicros(
                    inputTokens: estimatedInput,
                    maxOutputTokens: request.maxTokens,
                    price: $0
                )
            } ?? 0

            guard let reservation = quota.reserveTracked(
                .research,
                policy: configuration.quotaPolicy,
                reservedCostMicros: reserved
            ) else {
                state.budgetExhausted = true
                return nil
            }
            if Task.isCancelled {
                quota.settle(
                    reservation, actualCostMicros: 0,
                    inputTokens: 0, outputTokens: 0, priced: true
                )
                return nil
            }
            _ = ledger.recordAICalls(1, origin: origin)
            state.aiCalls += 1
            do {
                let response = try await ai.complete(request)
                quota.settle(
                    reservation,
                    usage: response.usage,
                    price: price
                )
                return response
            } catch {
                // Once the client has been called, cancellation and errors do
                // not prove that the provider failed to bill the request.
                quota.settle(reservation, usage: nil, price: price)
                return nil
            }
        }

        func budgetMessage() -> String {
            let quotaSnapshot = quota.snapshot()
            guard ledger.snapshot().availability.isUsable, quotaSnapshot.isUsable else {
                return L10n.string("research.error.ledger", language: language)
            }
            if configuration.quotaPolicy.mode == .cost {
                return L10n.string(
                    "research.error.costBudget",
                    language: language,
                    AICostFormat.yuan(quotaSnapshot.costMicros),
                    AICostFormat.yuan(configuration.quotaPolicy.costCapMicros ?? 0)
                )
            }
            return L10n.string("research.error.budget", language: language)
        }

        // Stage 0 — seed.
        let title = configuration.record.seed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return await fail(L10n.string("research.error.empty", language: language))
        }
        guard ledger.reserve(.task, origin: origin, cap: configuration.taskDailyCap) else {
            return await fail(budgetMessage())
        }

        let seed = ResearchPrompts.SeedContext(
            record: configuration.record,
            sourceName: configuration.seedSourceName
        )
        let recency = Self.resolveRecency(
            configuration.defaultRecency,
            publishedAt: configuration.record.seed.publishedAt,
            profile: profile,
            now: now()
        )

        // Stage 1 — plan.
        await progress(snapshot(.planning))
        if let reason = await checkStop() { return await fail(reason) }

        var plan = ResearchPlan(claims: [], queries: [])
        var plannedClaims: [String] = []
        /// The guide's target for this topic. Declared outside the branch so the
        /// diagnostics line can name the domain this pass spent its guided
        /// query on; an incremental pass issues none and leaves it nil.
        var sourceTarget: ResearchSourceGuide.Target?
        if let incremental {
            // Incremental runs reuse the prior claims/queries instead of
            // spending an AI call to re-plan the same subject.
            plannedClaims = Array(
                (incremental.priorReport.verification?.claims.map(\.claim) ?? []).prefix(5)
            )
            plannedQueries = Array(
                (incremental.priorReport.method?.queries ?? [])
                    .map { PlannedQuery(text: $0, recency: nil) }
                    // A prior deep report carries six queries. Replaying all of
                    // them on a standard run bypassed the depth limit entirely —
                    // the record said standard and the pass still spent six
                    // searches. The current depth is the ceiling, not the prior
                    // report's shape.
                    .prefix(profile.queryCount)
            )
            plannedQueryCount = plannedQueries.count
        } else {
            // Computed once: the planner needs to know that this topic's
            // first-hand source publishes in English, and the same target
            // reserves the guided slot below.
            sourceTarget = depth == .quick
                ? nil
                : ResearchSourceGuide.target(for: title)
            if let response = await callAI(
                AIChatRequest(
                    messages: [
                        AIChatMessage(
                            role: .system,
                            content: ResearchPrompts.planningSystemPrompt(language: language)
                        ),
                        AIChatMessage(
                            role: .user,
                            content: ResearchPrompts.planningUserPrompt(
                                seed: seed,
                                trendContext: configuration.trendContext,
                                depth: depth,
                                recency: recency,
                                language: language,
                                needsEnglishQuery: sourceTarget?.language == .en
                            )
                        ),
                    ],
                    maxTokens: 1_500,
                    temperature: 0.2
                )
            ) {
                plan = ResearchReportParser.plan(from: response.text) ?? plan
            }
            if state.budgetExhausted {
                return await fail(budgetMessage())
            }

            plannedQueries = Self.resolvedQueries(
                plan: plan,
                title: title,
                language: language,
                recency: recency,
                limit: profile.queryCount,
                // Quick is a two-page glance: a targeted hit would consume one
                // of its two read slots, leaving no room to compare it with
                // anything. The guide stays out of that depth entirely.
                sourceTarget: sourceTarget
            )
            plannedQueryCount = plannedQueries.count
            plannedClaims = Array(plan.claims.prefix(5))
        }

        // Stage 2 — search.
        await progress(snapshot(.searching))
        var hits: [SearchHit] = []
        var anySearchSucceeded = false
        var anySearchFailed = false
        var ledgerWriteFailed = false
        /// How many first-round queries were actually dispatched. The demand
        /// gate can stop after a wave, and the method list must report what was
        /// searched, not what was planned.
        var eventQueriesCompleted = 0
        /// Canonical URLs the guided query itself produced and every gate
        /// accepted. A page on the same host found by an ordinary query is not a
        /// guided hit.
        var targetedGatedURLs: Set<String> = []
        /// A 403 is not retried for the rest of this research pass, but it is
        /// not remembered across passes either.
        var blockedProviders: Set<SearchProviderID> = []

        // One ticket for the whole pass — not one per query, and not one per
        // round. The budget is global: per-query tickets would each read the
        // same unspent balance and collectively overspend the moment they run
        // at once, and a per-round ticket would hand the gap round a second
        // full ceiling on top of the first.
        let searchTicket = SearchAttemptTicket(
            limit: DepthProfile.maxSearchHTTPCallsPerTask,
            trafficClass: origin.isAutomatic ? .automaticSearch : .manual,
            automaticDailyLimit: origin.isAutomatic
                ? configuration.automaticSearchDailyLimit : nil
        )
        var settledSearchCalls = 0
        /// Records what the ticket consumed since the last settle. `false` means
        /// the ledger could not write, and the pass must stop: continuing would
        /// spend budget the app cannot account for.
        func settleSearchCalls() -> Bool {
            let total = searchTicket.used
            let used = total - settledSearchCalls
            guard used > 0 else { return !ledgerWriteFailed }
            settledSearchCalls = total
            state.searchCalls += used
            if !ledger.recordSearchCalls(used, origin: origin) {
                ledgerWriteFailed = true
            }
            return !ledgerWriteFailed
        }

        if incremental == nil {
            do {
                let round = try await runSearchWaves(
                    plannedQueries,
                    ticket: searchTicket,
                    blockedProviders: &blockedProviders,
                    configuration: configuration,
                    recency: recency,
                    language: language,
                    topic: title,
                    stopWhen: { hits in
                        Self.shouldStopFirstRound(
                            hits,
                            topic: title,
                            pageCount: profile.pageCount
                        )
                    },
                    settle: settleSearchCalls,
                    onWave: { completed in
                        state.queriesCompleted += completed
                        await progress(snapshot(.searching))
                    },
                    stopReason: checkStopKind
                )
                anySearchSucceeded = round.anySucceeded
                anySearchFailed = round.anyFailed
                eventQueriesCompleted = round.completed
                targetedGatedURLs = round.targetedGatedURLs
                // The reader-facing counter must agree with `method.queries`.
                // A demand stop means fewer queries were sent, not that the run
                // is incomplete; leaving the original ceiling would print
                // "3 of 6" next to a finished report.
                plannedQueryCount = eventQueriesCompleted
                hits.append(contentsOf: round.hits)
                state.failovers += round.failovers
                state.usedProviders.formUnion(round.providers)
                if round.budgetExhausted { state.partial = true }
            } catch SearchRoundAbort.cancelled {
                _ = settleSearchCalls()
                return await fail(L10n.string("research.error.cancelled", language: language))
            } catch let SearchRoundAbort.stopped(kind) {
                _ = settleSearchCalls()
                switch kind {
                case .cancelled:
                    return await fail(L10n.string("research.error.cancelled", language: language))
                case .timeout:
                    // Nothing has been read yet, so there is no report to save.
                    return await fail(L10n.string("research.error.timeout", language: language))
                }
            } catch SearchRoundAbort.ledger {
                return await fail(budgetMessage())
            } catch {
                // Pattern-matched catches do not make a `do` exhaustive for the
                // compiler; this arm is unreachable and exists only to prove it.
                _ = settleSearchCalls()
                return await fail(L10n.string("research.error.searchFailed", language: language))
            }
        }

        let searchStatus: BurstSearchStatus
        if incremental != nil {
            // A prior validated report already supplies grounded pages. No new
            // search is issued for an unchanged subject; candidates are the
            // explicit new materials and their cached pages.
            anySearchSucceeded = true
            searchStatus = .succeeded
            state.queriesCompleted = plannedQueries.count
        } else if anySearchSucceeded {
            searchStatus = .succeeded
        } else if anySearchFailed || !plannedQueries.isEmpty {
            searchStatus = .failed
        } else {
            searchStatus = .none
        }
        if !anySearchSucceeded {
            state.partial = true
        }

        // Stage 3 — select pages.
        //
        // The seed article goes first. It is the one page the reader already
        // knows they asked about, and 91% of this machine's reports never read
        // it. `displaced` remembers which search hit gave up its slot, so a seed
        // page that cannot be read does not cost the pass a page.
        let selection: (selected: [SearchHit], displaced: SearchHit?) = incremental == nil
            ? Self.promotingSeed(
                Self.selectPages(
                    hits,
                    topic: title,
                    limit: profile.pageCount,
                    preferredDomain: plannedQueries.compactMap(\.siteDomain).first,
                    preferredAnchor: plannedQueries
                        .first(where: { $0.siteDomain != nil })
                        .flatMap { ResearchSourceGuide.subject(in: $0.text) }
                ),
                seedURL: seed.url,
                seedTitle: seed.title,
                seedSnippet: seed.summary,
                limit: profile.pageCount
            )
            : (selected: [], displaced: nil)
        let selected = selection.selected

        // Stage 4 — read.
        await progress(snapshot(.reading))
        var readDocuments: [ResearchDocument] = []
        for start in stride(from: 0, to: selected.count, by: 3) {
            if let reason = await checkStop() { return await fail(reason) }
            let chunk = Array(selected[start..<min(start + 3, selected.count)])
            do {
                try await withThrowingTaskGroup(of: ResearchDocument?.self) { group in
                    for hit in chunk {
                        group.addTask {
                            try await pageReader.read(
                                hit,
                                apiKey: configuration.firecrawlAPIKey,
                                useCache: !configuration.forceRefresh
                            )
                        }
                    }
                    for try await document in group {
                        if let document { readDocuments.append(document) }
                    }
                }
            } catch is CancellationError {
                return await fail(
                    L10n.string("research.error.cancelled", language: language)
                )
            } catch {
                // Page reading only throws cancellation; anything else is a
                // chunk-level failure and degrades to snippet documents below.
                continue
            }
        }

        // The seed page did not yield text — a paywall, a script-only shell, or
        // a page under the reader's minimum length. Read the page it displaced
        // instead, so promoting the seed is never a net loss of one source.
        //
        // The substitute has to be appended to `selected`, not only read: every
        // document below is derived from `orderedDocuments = selected.compactMap
        // { byURL[...] }`, so a page present only in `byURL` is silently dropped
        // — the read is paid for and thrown away, which is worse than not
        // substituting at all.
        var effectiveSelection = selected
        if let displaced = selection.displaced,
           let seedURL = seed.url,
           !readDocuments.contains(where: { Self.isSameArticle($0.url, seedURL) }) {
            if let document = try? await pageReader.read(
                displaced,
                apiKey: configuration.firecrawlAPIKey,
                useCache: !configuration.forceRefresh
            ) {
                readDocuments.append(document)
                effectiveSelection.append(displaced)
            }
        }

        var byURL: [String: ResearchDocument] = [:]
        for document in readDocuments where byURL[document.canonicalURL] == nil {
            byURL[document.canonicalURL] = document
        }
        var orderedDocuments = effectiveSelection.compactMap { byURL[$0.canonicalURL] }
        if incremental == nil, orderedDocuments.count < effectiveSelection.count {
            for hit in effectiveSelection where byURL[hit.canonicalURL] == nil {
                let snippet = hit.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !snippet.isEmpty else { continue }
                let document = ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: snippet,
                    publishedAt: hit.publishedAt,
                    fetchedAt: now(),
                    source: .snippet
                )
                orderedDocuments.append(document)
                byURL[document.canonicalURL] = document
            }
        }

        if let incremental {
            // Cached prior pages are read from local storage only. New
            // materials may hit the same cache first; only a cache miss is a
            // network read.
            var merged: [String: ResearchDocument] = [:]
            for evidence in incremental.priorReport.evidence {
                if let cached = await pageReader.cachedDocument(
                    canonicalURL: evidence.canonicalURL
                ) {
                    merged[cached.canonicalURL] = cached
                }
            }
            // A re-run must still know what the story is about. The seed page
            // reaches this map only if the previous report cited it, which is
            // not the common case — so a cached copy is pulled in explicitly.
            //
            // Cache-only on purpose: this path exists to fold in *new*
            // materials, and a network read here would spend the budget of the
            // update on re-fetching a page the reader already has. When the page
            // was never read, `cachedDocument` returns nil and nothing changes.
            // It joins the dossiers only — extraction on this path is limited to
            // new materials, so no AI budget is touched.
            if let seedURL = seed.url,
               !merged.keys.contains(where: { Self.isSameArticle($0, seedURL) }),
               let cached = await pageReader.cachedDocument(
                   canonicalURL: ContentIdentity.canonicalURL(seedURL)
               ) {
                merged[cached.canonicalURL] = cached
            }
            for material in incremental.newMaterials.prefix(profile.pageCount) {
                if let reason = await checkStop() { return await fail(reason) }
                if let cached = await pageReader.cachedDocument(
                    canonicalURL: material.canonicalURL
                ) {
                    merged[cached.canonicalURL] = cached
                    continue
                }
                do {
                    let outcome = try await pageReader.readOutcome(
                        PageReadRequest(
                            url: material.url,
                            title: material.title,
                            snippet: material.snippet,
                            publishedAt: material.publishedAt,
                            useCache: !configuration.forceRefresh
                        ),
                        apiKey: configuration.firecrawlAPIKey
                    )
                    if case let .document(document) = outcome {
                        merged[document.canonicalURL] = document
                        continue
                    }
                } catch is CancellationError {
                    return await fail(
                        L10n.string("research.error.cancelled", language: language)
                    )
                } catch {
                    // A failed new page falls back to its snippet below.
                }
                let snippet = material.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
                if !snippet.isEmpty {
                    let document = ResearchDocument(
                        url: material.url,
                        title: material.title,
                        text: snippet,
                        publishedAt: material.publishedAt,
                        fetchedAt: now(),
                        source: .snippet
                    )
                    merged[document.canonicalURL] = document
                }
            }
            orderedDocuments = merged.values.sorted {
                $0.canonicalURL < $1.canonicalURL
            }
        }

        for document in orderedDocuments where document.isFullText {
            guard SecurityPolicies.validatePublicHTTPURL(document.url).url != nil else { continue }
            let factID = "source:\(ContentIdentity.digest(document.canonicalURL))"
            appendProgressFact(ResearchRunFact(
                id: factID,
                kind: .sourceLocated,
                title: String(document.title.prefix(240)),
                url: document.url,
                quote: nil,
                claim: nil,
                recordedAt: now()
            ))
        }

        state.pagesRead = orderedDocuments.filter(\.isFullText).count
        let documentsBeforeCap = orderedDocuments.count
        orderedDocuments = Self.cappedDocuments(
            orderedDocuments,
            maxCharacters: DepthProfile.maxTotalCharacters
        )
        // A page dropped here was fetched and paid for but never reaches
        // extraction. Two ceilings can drop it: the total-character cap, and
        // the extraction batch ceiling (two pages per AI call). Count both;
        // this diagnostic exists to make "paid for but never extracted" visible.
        let capDropped = max(
            0,
            documentsBeforeCap - min(orderedDocuments.count, profile.extractionBatchCount * 2)
        )
        var documents: [String: ResearchDocument] = [:]
        for document in orderedDocuments {
            documents[document.canonicalURL] = document
        }
        if state.pagesRead == 0 {
            state.partial = true
        }
        await progress(snapshot(.reading))

        // Stage 5 — extract evidence in batches of two pages.
        var candidates: [EvidenceCandidate] = []

        if let incremental {
            // Reuse an old quote only when the current local body still
            // contains it verbatim. A missing body is not trusted; the old
            // version file keeps that history visible.
            let claimByEvidence = Dictionary(
                (incremental.priorReport.verification?.claims ?? []).flatMap { claim in
                    claim.evidenceIDs.map { ($0, claim.claim) }
                },
                uniquingKeysWith: { first, _ in first }
            )
            for item in incremental.priorReport.evidence {
                guard let document = documents[item.canonicalURL] else { continue }
                guard QuoteVerifier.verified(quote: item.quote, in: document.text) else {
                    continue
                }
                candidates.append(
                    EvidenceCandidate(
                        url: item.url,
                        title: item.title,
                        quote: item.quote,
                        claim: claimByEvidence[item.id] ?? "",
                        stance: item.stance,
                        publishedAt: item.publishedAt,
                        fetchedAt: item.fetchedAt
                    )
                )
            }
        }

        let extractionDocuments: [ResearchDocument]
        if let incremental {
            let priorURLs = Set(incremental.priorReport.evidence.map(\.canonicalURL))
            let priorGenerated = incremental.priorReport.generatedAt ?? .distantPast
            extractionDocuments = orderedDocuments.filter { document in
                // A snippet is a search-result blurb, not a page. The
                // non-incremental path already prefers full text; this path fed
                // the blurb straight into extraction, which let the report quote
                // a sentence that was never on the page. A missing body is a
                // missing source, not a licence to quote the search snippet.
                document.isFullText
                    && (!priorURLs.contains(document.canonicalURL)
                        || document.fetchedAt > priorGenerated)
            }
        } else {
            let fullTextDocuments = orderedDocuments.filter(\.isFullText)
            extractionDocuments = fullTextDocuments.isEmpty
                ? orderedDocuments.filter { !$0.text.isEmpty }
                : fullTextDocuments
        }

        if !extractionDocuments.isEmpty {
            await progress(snapshot(.extracting))
            var start = 0
            var batchIndex = 0
            while start < extractionDocuments.count, batchIndex < profile.extractionBatchCount {
                if let reason = await checkStop() { return await fail(reason) }
                let batch = Array(
                    extractionDocuments[start..<min(start + 2, extractionDocuments.count)]
                )
                start += 2
                batchIndex += 1

                guard let response = await callAI(
                    AIChatRequest(
                        messages: [
                            AIChatMessage(
                                role: .system,
                                content: ResearchPrompts.extractionSystemPrompt(language: language)
                            ),
                            AIChatMessage(
                                role: .user,
                                content: ResearchPrompts.extractionUserPrompt(
                                    documents: batch,
                                    claims: plannedClaims,
                                    language: language
                                )
                            ),
                        ],
                        // 6_144, not 4_096: each page may now return three
                        // 300-character quotes plus the JSON around them, and
                        // a batch holds two pages. The old ceiling truncated
                        // the tail of a productive batch, which is exactly the
                        // kind of loss this pass exists to stop.
                        maxTokens: 6_144,
                        temperature: 0.1
                    )
                ) else {
                    state.partial = true
                    if state.budgetExhausted || state.aiLimitReached { break }
                    continue
                }

                // A truncated extraction reply is a *closed* JSON object cut
                // short, so the parser returns nil and the batch disappears.
                // Before this line nothing recorded that it happened: no
                // partial flag, no limitation, no retry — a whole page of
                // evidence lost without a trace, and the report looked
                // complete. Recording it turns a silent loss into a stated one,
                // which is the same rule the synthesis path already follows.
                if response.truncated {
                    state.truncated = true
                    state.partial = true
                }

                guard let items = ResearchReportParser.evidence(from: response.text, now: now()) else {
                    continue
                }
                for item in items {
                    guard let document = Self.resolveDocument(item, in: batch) else { continue }
                    candidates.append(
                        EvidenceCandidate(
                            url: document.url,
                            title: document.title,
                            quote: String(item.quote.prefix(300)),
                            claim: item.claim,
                            stance: item.stance,
                            publishedAt: item.publishedAt ?? document.publishedAt,
                            angle: item.angle,
                            fetchedAt: document.fetchedAt
                        )
                    )
                }
                await progress(snapshot(.extracting))
            }

            // One simpler retry when the first pass produced nothing. Asking
            // only for verbatim sentences is much easier to satisfy than the
            // claim/stance schema, and it keeps a formatting miss from turning
            // the whole report into "no evidence".
            if candidates.isEmpty {
                if let reason = await checkStop() { return await fail(reason) }
                if let response = await callAI(
                    AIChatRequest(
                        messages: [
                            AIChatMessage(
                                role: .system,
                                content: ResearchPrompts.extractionSystemPrompt(language: language)
                            ),
                            AIChatMessage(
                                role: .user,
                                content: ResearchPrompts.extractionFallbackUserPrompt(
                                    documents: extractionDocuments,
                                    language: language
                                )
                            ),
                        ],
                        maxTokens: 2_048,
                        temperature: 0.1
                    )
                ), let items = ResearchReportParser.evidence(from: response.text, now: now()) {
                    for item in items {
                        guard let document = Self.resolveDocument(item, in: extractionDocuments) else { continue }
                        candidates.append(
                            EvidenceCandidate(
                                url: document.url,
                                title: document.title,
                                quote: String(item.quote.prefix(300)),
                                claim: item.claim,
                                stance: item.stance,
                                publishedAt: item.publishedAt ?? document.publishedAt,
                                fetchedAt: document.fetchedAt
                            )
                        )
                    }
                }
            }
        }

        // Stage 5b — the gap round.
        //
        // The event round answers what the plan guessed the subject was about.
        // Extraction is the first point where the report can tell which reader
        // questions are still open, because every verified fact now carries the
        // question it answers. This round asks only those, and it is bounded
        // three ways: the depth profile's allowance, the pass's shared request
        // ticket, and the AI budget that synthesis and repair still need.
        var gapHits: [SearchHit] = []
        /// Queries the gap round actually dispatched. `method.queries` is the
        /// report's own account of what was searched, so a second round that
        /// never appears there would make the method section understate the work.
        var gapQueriesIssued: [String] = []
        /// How many AI calls the gap round may spend. Computed as an amount, not
        /// a yes/no: the round reads pages, and an extraction batch is one call
        /// per two pages, so a boolean check let a deep pass read eight pages on
        /// one spare call and leave synthesis nothing. Measured on a real deep
        /// run before this bound existed: the report failed outright.
        let gapAllowance = Self.gapRoundAllowance(
            aiCalls: state.aiCalls,
            aiCallLimit: profile.aiCallLimit
        )
        let gapPageLimit = Self.gapPageBudget(
            allowance: gapAllowance,
            pageLimit: profile.gapPageCount
        )
        let coverage = ResearchAngleCoverage.evaluate(candidates, documents: documents)
        // A guided search only pays for itself if a page it produced is actually
        // read. Two narrower checks are needed than "the target host is in the
        // selection": the page must come from the guided query (an ordinary
        // query can return the same publisher), and it must have passed every
        // `site:` gate. `targetedGatedURLs` records exactly that set.
        let targetedSearchHit = Self.targetedHit(
            selected: selection.selected,
            gatedURLs: targetedGatedURLs
        )
        let targetedGatedPages = targetedGatedURLs.count
        let targetedSelectedPages = selection.selected.filter {
            targetedGatedURLs.contains($0.canonicalURL)
        }.count
        let gapQueryLimit = Self.gapQueryLimit(
            profile: profile,
            targetedSearchHit: targetedSearchHit,
            pageLimit: gapPageLimit
        )
        if incremental == nil,
           gapQueryLimit > 0,
           gapPageLimit > 0,
           // No angle signal means every angle looks empty, and a round would
           // spend its whole allowance chasing a guess. A report whose facts are
           // unlabelled and whose claims match no keyword gets no second round.
           coverage.labelledFacts > 0 {
            let gapPlan = Self.gapQueries(
                title: title,
                angles: Self.gapAngles(
                    covered: coverage.covered,
                    partial: coverage.partial,
                    topicKind: ResearchTopicKind.classify(title)
                ),
                language: language,
                excluding: plannedQueries.map(\.text),
                excludingAngles: Set(plannedQueries.compactMap(\.angle)),
                limit: gapQueryLimit
            )
            if !gapPlan.isEmpty {
                // Planned means planned: the gap round decides these queries
                // before it dispatches them, so the counter has to include them
                // from that moment. Measured on a real deep run before this
                // line existed: the progress row read "7 of 6", because only the
                // event round was ever counted.
                plannedQueryCount += gapPlan.count
                await progress(snapshot(.searching))
                do {
                    let round = try await runSearchWaves(
                        gapPlan,
                        ticket: searchTicket,
                        blockedProviders: &blockedProviders,
                        configuration: configuration,
                        recency: recency,
                        language: language,
                        topic: title,
                        settle: settleSearchCalls,
                        onWave: { completed in
                            state.queriesCompleted += completed
                            await progress(snapshot(.searching))
                        },
                        stopReason: checkStopKind
                    )
                    gapHits = round.hits
                    // Only the queries the round actually dispatched. When the
                    // shared ticket runs dry the loop breaks early, and listing
                    // the rest would tell the reader those angles were searched
                    // when they were not — the method section is the report's own
                    // account of what it looked for.
                    gapQueriesIssued = Array(gapPlan.prefix(round.completed).map(\.text))
                    state.failovers += round.failovers
                    state.usedProviders.formUnion(round.providers)
                    if round.budgetExhausted { state.partial = true }
                } catch SearchRoundAbort.cancelled {
                    _ = settleSearchCalls()
                    return await fail(L10n.string("research.error.cancelled", language: language))
                } catch let SearchRoundAbort.stopped(kind) {
                    _ = settleSearchCalls()
                    switch kind {
                    case .cancelled:
                        return await fail(L10n.string("research.error.cancelled", language: language))
                    case .timeout:
                        // The round is an addition, not the report. Round one
                        // already searched, read and extracted; throwing that
                        // away because the follow-up ran out of clock turns a
                        // usable report into "timed out, nothing saved".
                        state.partial = true
                    }
                } catch SearchRoundAbort.ledger {
                    return await fail(budgetMessage())
                } catch {
                    // A gap round that fails is a thinner report, not a failed
                    // one: everything the first round found is still in hand.
                    _ = settleSearchCalls()
                    state.partial = true
                }
            }
        }

        // Read and extract the gap round's new pages. Only URLs the pass has
        // not already read are touched; re-reading a page to ask it a second
        // question is what the extraction label was for, not a reason to spend
        // another request.
        if !gapHits.isEmpty {
            hits.append(contentsOf: gapHits)
            let known = Set(orderedDocuments.map(\.canonicalURL))
            let fresh = Array(
                SearchResultRanking.deduplicated(gapHits)
                    .filter { !known.contains($0.canonicalURL) }
                    // Bounded by the AI calls left, not by the profile's page
                    // count. One extraction batch is two pages and one call, so
                    // reading more pages than the allowance can pay for leaves
                    // the extra batches unextracted — and, before this bound
                    // existed, left nothing for synthesis at all.
                    .prefix(gapPageLimit)
            )
            var gapRead: [ResearchDocument] = []
            if !fresh.isEmpty {
                await progress(snapshot(.reading))
                for start in stride(from: 0, to: fresh.count, by: 3) {
                    // The gap round is an addition to the report, not the report
                    // itself. Running out of clock here degrades it; only an
                    // explicit cancellation ends the pass.
                    let stop = await checkStopKind()
                    if stop == .cancelled {
                        return await fail(L10n.string("research.error.cancelled", language: language))
                    }
                    if stop == .timeout {
                        state.partial = true
                        break
                    }
                    let chunk = Array(fresh[start..<min(start + 3, fresh.count)])
                    do {
                        try await withThrowingTaskGroup(of: ResearchDocument?.self) { group in
                            for hit in chunk {
                                group.addTask {
                                    try await pageReader.read(
                                        hit,
                                        apiKey: configuration.firecrawlAPIKey,
                                        useCache: !configuration.forceRefresh
                                    )
                                }
                            }
                            for try await document in group {
                                if let document { gapRead.append(document) }
                            }
                        }
                    } catch is CancellationError {
                        return await fail(
                            L10n.string("research.error.cancelled", language: language)
                        )
                    } catch {
                        continue
                    }
                }
            }

            for document in gapRead where documents[document.canonicalURL] == nil {
                documents[document.canonicalURL] = document
                orderedDocuments.append(document)
            }
            state.pagesRead = orderedDocuments.filter(\.isFullText).count
            // Never clear a degradation that already happened. This was a plain
            // assignment, so a failed extraction batch before the gap round
            // (which sets `partial = true`) was erased here as soon as the
            // round had read a page — and the report was stored as `.ready`
            // with an entire batch of pages never turned into evidence.
            state.partial = state.partial || state.pagesRead == 0

            let gapDocuments = gapRead.filter(\.isFullText)
            if !gapDocuments.isEmpty {
                await progress(snapshot(.extracting))
                for start in stride(from: 0, to: gapDocuments.count, by: 2) {
                    // Same rule as the read loop above: a timeout stops the
                    // follow-up round, it does not discard the first round.
                    let stop = await checkStopKind()
                    if stop == .cancelled {
                        return await fail(L10n.string("research.error.cancelled", language: language))
                    }
                    if stop == .timeout {
                        state.partial = true
                        break
                    }
                    let batch = Array(gapDocuments[start..<min(start + 2, gapDocuments.count)])
                    guard let response = await callAI(
                        AIChatRequest(
                            messages: [
                                AIChatMessage(
                                    role: .system,
                                    content: ResearchPrompts.extractionSystemPrompt(language: language)
                                ),
                                AIChatMessage(
                                    role: .user,
                                    content: ResearchPrompts.extractionUserPrompt(
                                        documents: batch,
                                        claims: plannedClaims,
                                        language: language
                                    )
                                ),
                            ],
                            // The same ceiling as the first extraction pass.
                            // 4_096 was right when a page returned at most one
                            // quote; with two to three quotes per page plus the
                            // JSON around them, a two-page batch overruns it and
                            // the reply is cut mid-object — which parses as nil
                            // and loses the whole batch silently.
                            maxTokens: 6_144,
                            temperature: 0.1
                        )
                    ) else {
                        state.partial = true
                        if state.budgetExhausted || state.aiLimitReached { break }
                        continue
                    }
                    guard let items = ResearchReportParser.evidence(from: response.text, now: now()) else {
                        continue
                    }
                    for item in items {
                        guard let document = Self.resolveDocument(item, in: batch) else { continue }
                        candidates.append(
                            EvidenceCandidate(
                                url: document.url,
                                title: document.title,
                                quote: String(item.quote.prefix(300)),
                                claim: item.claim,
                                stance: item.stance,
                                publishedAt: item.publishedAt ?? document.publishedAt,
                                angle: item.angle,
                                fetchedAt: document.fetchedAt
                            )
                        )
                    }
                    await progress(snapshot(.extracting))
                }
            }
        }

        for candidate in candidates {
            let canonicalURL = ContentIdentity.canonicalURL(candidate.url)
            guard let document = documents[canonicalURL],
                  document.isFullText,
                  !candidate.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  QuoteVerifier.verified(quote: candidate.quote, in: document.text),
                  SecurityPolicies.validatePublicHTTPURL(candidate.url).url != nil else { continue }
            let factID = "quote:\(ContentIdentity.digest("\(canonicalURL)\n\(candidate.quote)"))"
            appendProgressFact(ResearchRunFact(
                id: factID,
                kind: .quoteVerified,
                title: String(candidate.title.prefix(240)),
                url: candidate.url,
                quote: String(candidate.quote.prefix(300)),
                claim: String(candidate.claim.prefix(300)),
                recordedAt: now()
            ))
        }
        if !progressFacts.isEmpty { await progress(snapshot(.extracting)) }

        // No readable page and no snippet means there is nothing to synthesize.
        // Failing here is what keeps a report made only of meta-commentary from
        // being saved as a partial success.
        if orderedDocuments.isEmpty {
            let message = searchStatus == .failed
                ? L10n.string("research.error.searchFailed", language: language)
                : L10n.string("research.error.noSources", language: language)
            return await fail(message)
        }

        // Stage 6 — synthesize. Evidence cards and the validator must use the
        // exact same whitelist, deduplication and order, or the model's E-numbers
        // point at different quotes after validation.
        await progress(snapshot(.synthesizing))
        if let reason = await checkStop() { return await fail(reason) }
        var allowedURLs = Set(hits.map(\.canonicalURL))
        allowedURLs.formUnion(selected.map(\.canonicalURL))
        allowedURLs.formUnion(documents.keys)
        if let incremental {
            allowedURLs.formUnion(incremental.priorReport.evidence.map(\.canonicalURL))
            allowedURLs.formUnion(incremental.newMaterials.map(\.canonicalURL))
        }
        if let seedURL = configuration.record.seed.url {
            allowedURLs.insert(ContentIdentity.canonicalURL(seedURL))
        }
        let eligibleCandidates = EvidenceIdentity.ordered(candidates, allowedURLs: allowedURLs)
        let cards = Self.evidenceCards(from: eligibleCandidates)
        let claims = plannedClaims.isEmpty
            ? Array(Self.unique(eligibleCandidates.map(\.claim).filter { !$0.isEmpty }).prefix(5))
            : plannedClaims
        // The dossier restores the context the old single-pass research had.
        // It is explicitly background-only: the model may use it to describe
        // the chain of events, but only evidence cards can be cited.
        let dossier = Self.cappedDocuments(orderedDocuments, maxCharacters: 9_000)
        let hasEvidence = !cards.isEmpty
        let synthesisSystem = ResearchPrompts.synthesisSystemPrompt(
            language: language,
            hasEvidence: hasEvidence
        )
        var synthesisUser = ResearchPrompts.synthesisUserPrompt(
            seed: seed,
            claims: hasEvidence ? claims : [],
            evidence: cards,
            dossier: dossier,
            trendContext: configuration.trendContext,
            language: language
        )
        if let incremental {
            // Background only: the model updates the prior account, but only
            // the evidence cards above may be cited in the new report.
            let priorSummary = incremental.priorReport.summary
            let priorOverview = incremental.priorReport.overview
            synthesisUser += "\n\n上一版报告（仅作更新背景，不得当作新证据引用）：\n"
                + "摘要：\(priorSummary)\n"
                + "概述：\(priorOverview)\n"
                + "请只使用本次证据卡与页面资料更新事实、时间线与结论。"
        }

        guard var response = await callAI(
            AIChatRequest(
                messages: [
                    AIChatMessage(role: .system, content: synthesisSystem),
                    AIChatMessage(role: .user, content: synthesisUser),
                ],
                maxTokens: 8_192,
                temperature: 0.2
            )
        ) else {
            return await fail(
                state.budgetExhausted
                    ? budgetMessage()
                    : L10n.string("research.error.ai", language: language)
            )
        }

        /// At most one remedy, so the worst case is the attempt plus one call —
        /// exactly what `reservedAICallsForSynthesis` reserves. Running the
        /// enlarged-budget retry and then a repair made three, and the third was
        /// refused after every page had already been read and paid for.
        var draft = ResearchReportParser.synthesis(from: response.text, now: now())
        switch Self.synthesisRemedy(
            truncated: response.truncated,
            parsed: draft != nil
        ) {
        case .none:
            // Either it parsed, or there is nothing a second call would add.
            state.truncated = response.truncated
            state.partial = state.partial || state.truncated

        case .enlargeBudget:
            let retryRequest = AIChatRequest(
                messages: [
                    AIChatMessage(role: .system, content: synthesisSystem),
                    AIChatMessage(role: .user, content: synthesisUser),
                ],
                maxTokens: 16_384,
                temperature: 0.2
            )
            if let retry = await callAI(retryRequest) {
                response = retry
                state.truncated = retry.truncated
                draft = ResearchReportParser.synthesis(from: retry.text, now: now())
            } else {
                state.truncated = true
            }
            state.partial = state.partial || state.truncated

        case .repair:
            let repair = ResearchPrompts.repairUserPrompt(
                brokenOutput: response.text,
                language: language
            )
            if let repaired = await callAI(
                AIChatRequest(
                    messages: [
                        AIChatMessage(role: .system, content: synthesisSystem),
                        AIChatMessage(role: .user, content: repair),
                    ],
                    maxTokens: 8_192,
                    temperature: 0.1
                )
            ) {
                draft = ResearchReportParser.synthesis(from: repaired.text, now: now())
            }
        }
        guard var draft = draft else {
            return await fail(L10n.string("research.error.ai", language: language))
        }

        // One bounded rewrite when the model still described its own pipeline.
        // Structural fields (dates, evidenceIDs, statuses) must survive; if the
        // rewrite does not come back clean, ReportValidator hides the offending
        // fields instead of showing engineering vocabulary to the reader.
        if !ReaderFacingText.findings(in: draft).isEmpty {
            let rewrite = ResearchPrompts.readerRewriteUserPrompt(
                rawOutput: response.text,
                language: language
            )
            let candidate = await callAI(
                AIChatRequest(
                    messages: [
                        AIChatMessage(role: .system, content: synthesisSystem),
                        AIChatMessage(role: .user, content: rewrite),
                    ],
                    maxTokens: 8_192,
                    temperature: 0.1
                )
            ).flatMap { ResearchReportParser.synthesis(from: $0.text, now: now()) }
            if let candidate, ReaderFacingText.findings(in: candidate).isEmpty {
                draft = candidate
            } else {
                NSLog(
                    "[ResearchPipeline] reader-facing rewrite failed; hiding offending fields"
                )
            }
        }

        // Stage 7 — validate.
        await progress(snapshot(.validating))
        if let reason = await checkStop() { return await fail(reason) }

        let method = ResearchMethod(
            providers: incremental?.priorReport.method?.providers
                ?? SearchProviderID.failoverOrder
                    .filter { state.usedProviders.contains($0) }
                    .map(\.rawValue),
            queries: incremental?.priorReport.method?.queries
                ?? Self.reportedQueries(
                    planned: plannedQueries,
                    dispatchedEventCount: eventQueriesCompleted,
                    gapQueries: gapQueriesIssued,
                    isIncremental: incremental != nil
                ),
            pagesRead: state.pagesRead,
            recency: incremental?.priorReport.method?.recency ?? recency.rawValue,
            generatedAt: now(),
            promptVersion: ResearchPrompts.version,
            failovers: incremental?.priorReport.method?.failovers ?? state.failovers
        )
        let validationInput = ReportValidationInput(
            draft: draft,
            candidates: candidates,
            plannedClaims: plannedClaims,
            documents: documents,
            allowedURLs: allowedURLs,
            searchStatus: searchStatus,
            pagesRead: state.pagesRead,
            truncated: state.truncated,
            depth: depth,
            method: method,
            now: now(),
            language: language
        )
        let report = ReportValidator.validate(validationInput)
        guard BurstResearchParser.hasUsableContent(report) else {
            return await fail(L10n.string("research.error.empty", language: language))
        }

        recordDiagnostics(
            report: report,
            candidates: candidates,
            documents: documents,
            eligibleCandidates: eligibleCandidates,
            capDropped: capDropped,
            gapAllowance: gapAllowance,
            gapPages: gapPageLimit,
            gapQueries: gapQueriesIssued.count,
            targetedSearchHit: targetedSearchHit,
            targetedGatedPages: targetedGatedPages,
            targetedSelectedPages: targetedSelectedPages,
            targetedTargetDomain: Self.issuedTargetDomain(
                in: plannedQueries,
                target: sourceTarget
            ),
            depth: depth,
            origin: origin,
            topic: title,
            seedURL: configuration.record.seed.url,
            queriesPlanned: plannedQueryCount,
            state: state
        )

        let reportEvidence = Dictionary(
            report.evidence.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let reportDocuments = Dictionary(
            documents.values.map { ($0.canonicalURL, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for evidence in report.evidence where evidence.quoteVerified {
            guard let document = reportDocuments[evidence.canonicalURL],
                  document.isFullText,
                  QuoteVerifier.verified(quote: evidence.quote, in: document.text),
                  SecurityPolicies.validatePublicHTTPURL(evidence.url).url != nil else { continue }
            let factID = "quote:\(ContentIdentity.digest("\(evidence.canonicalURL)\n\(evidence.quote)"))"
            let claimText = report.verification?.claims
                .first(where: { $0.evidenceIDs.contains(evidence.id) })
                .map { String($0.claim.prefix(300)) }
            appendProgressFact(ResearchRunFact(
                id: factID,
                kind: .quoteVerified,
                title: String(evidence.title.prefix(240)),
                url: evidence.url,
                quote: String(evidence.quote.prefix(300)),
                claim: claimText,
                recordedAt: now()
            ))
        }
        for claim in report.verification?.claims ?? [] where claim.status == .supports {
            for evidenceID in claim.evidenceIDs {
                guard let evidence = reportEvidence[evidenceID],
                      evidence.quoteVerified,
                      let document = reportDocuments[evidence.canonicalURL],
                      document.isFullText,
                      QuoteVerifier.verified(quote: evidence.quote, in: document.text),
                      SecurityPolicies.validatePublicHTTPURL(evidence.url).url != nil else { continue }
                let factID = "claim:\(ContentIdentity.digest("\(claim.claim)\n\(evidence.canonicalURL)\n\(evidence.quote)"))"
                appendProgressFact(ResearchRunFact(
                    id: factID,
                    kind: .claimSupported,
                    title: String(evidence.title.prefix(240)),
                    url: evidence.url,
                    quote: String(evidence.quote.prefix(300)),
                    claim: String(claim.claim.prefix(300)),
                    recordedAt: now()
                ))
            }
        }
        await progress(snapshot(.validating))

        // Stage 8 — persist (the coordinator does the write) and notify.
        await progress(snapshot(.done, finished: true))
        return ResearchExecution(
            research: report,
            error: nil,
            pagesRead: state.pagesRead,
            searchCalls: state.searchCalls,
            aiCalls: state.aiCalls,
            queries: Self.reportedQueries(
                planned: plannedQueries,
                dispatchedEventCount: eventQueriesCompleted,
                gapQueries: gapQueriesIssued,
                isIncremental: incremental != nil
            ),
            isPartial: state.partial
                || state.truncated
                || searchStatus != .succeeded
                || state.pagesRead == 0
                || !report.hasGroundedContent
                || report.evidence.isEmpty
        )
    }

    // MARK: - Helpers

    /// Writes the one diagnostics line for this pass. Counts plus the guide's
    /// target domain — never the topic, a URL or a quote. A failed write is
    /// ignored. Called after validation so the contract reflects the final
    /// candidates, including the gap round's.
    private func recordDiagnostics(
        report: BurstResearch,
        candidates: [EvidenceCandidate],
        documents: [String: ResearchDocument],
        eligibleCandidates: [EvidenceCandidate],
        capDropped: Int,
        gapAllowance: Int,
        gapPages: Int,
        gapQueries: Int,
        targetedSearchHit: Bool,
        targetedGatedPages: Int,
        targetedSelectedPages: Int,
        targetedTargetDomain: String?,
        depth: ResearchDepth,
        origin: ResearchOrigin,
        topic: String,
        seedURL: String?,
        queriesPlanned: Int,
        state: ResearchRunState
    ) {
        let contract = ResearchDepthContract.evaluate(
            candidates: candidates,
            documents: documents,
            seedURL: seedURL,
            depth: depth,
            topicKind: ResearchTopicKind.classify(topic)
        )
        let seedCanonical = seedURL.map { ContentIdentity.canonicalURL($0) } ?? ""
        let evidenceByID = Dictionary(
            report.evidence.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let nonSeedTimeline = report.timeline.filter { node in
            node.evidenceIDs.contains { id in
                guard let evidence = evidenceByID[id] else { return false }
                // No seed page means every cited page is an extension; a seed
                // page means only the other pages are.
                return seedCanonical.isEmpty || evidence.canonicalURL != seedCanonical
            }
        }.count
        var angleCounts: [String: Int] = [:]
        for candidate in candidates {
            guard let angle = candidate.angle else { continue }
            angleCounts[angle.rawValue, default: 0] += 1
        }

        ResearchRunDiagnosticsLog.append(
            ResearchRunDiagnostics(
                at: now().timeIntervalSince1970,
                depth: depth.rawValue,
                origin: origin.rawValue,
                searchCalls: state.searchCalls,
                aiCalls: state.aiCalls,
                pagesRead: state.pagesRead,
                queriesPlanned: queriesPlanned,
                queriesCompleted: state.queriesCompleted,
                candidates: candidates.count,
                foldedRows: max(0, eligibleCandidates.count - report.evidence.count),
                capDropped: capDropped,
                gapAllowance: gapAllowance,
                gapQueries: gapQueries,
                gapPages: gapPages,
                targetedSearchHit: targetedSearchHit,
                targetedGatedPages: targetedGatedPages,
                targetedSelectedPages: targetedSelectedPages,
                targetedTargetDomain: targetedTargetDomain,
                angleCounts: angleCounts,
                timelineNodes: report.timeline.count,
                nonSeedTimelineNodes: nonSeedTimeline,
                contract: .init(
                    verifiedQuotes: contract.verifiedQuotes,
                    nonSeedQuotes: contract.nonSeedQuotes,
                    factBearingQuotes: contract.factBearingQuotes,
                    nonSeedDomains: contract.nonSeedDomains,
                    coveredAngles: contract.coveredAngles,
                    mandatoryAnglesCovered: contract.mandatoryAnglesCovered,
                    unmet: contract.unmet
                )
            )
        )
    }

    static func resolveRecency(
        _ preference: ResearchDefaultRecency,
        publishedAt: Date?,
        profile: DepthProfile,
        now: Date
    ) -> SearchRecency {
        if let explicit = preference.explicit { return explicit }
        guard let publishedAt else {
            switch profile.defaultRecencyDays {
            case ...7: return .week
            case ...30: return .month
            case ...90: return .quarter
            default: return .year
            }
        }
        let days = max(
            1,
            min(365, Int(ceil(now.timeIntervalSince(publishedAt) / 86_400)))
        )
        switch days {
        case ...7: return .week
        case ...30: return .month
        case ...90: return .quarter
        default: return .year
        }
    }

    static func resolvedQueries(
        plan: ResearchPlan,
        title: String,
        language: AppLanguage,
        recency: SearchRecency,
        limit: Int,
        sourceTarget: ResearchSourceGuide.Target? = nil
    ) -> [PlannedQuery] {
        let planned = plan.queries
            .map {
                PlannedQuery(
                    text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    recency: $0.recency,
                    angle: $0.angle
                )
            }
            .filter { !$0.text.isEmpty }
        let base = planned.isEmpty
            ? templateQueries(title: title, language: language, recency: recency)
            : planned
        return planWithSourceTarget(base, title: title, limit: limit, target: sourceTarget)
    }

    /// Puts the guided `site:` query into the plan **without widening it**.
    ///
    /// The slot is reserved, not appended: with a full plan the last planned
    /// query gives up its place, so the pass still dispatches exactly `limit`
    /// searches. Appending was the v3.8.0 defect that printed "7 of 6" in the
    /// progress row, and it would also raise the request count — the one thing
    /// this change is not allowed to do.
    ///
    /// The event query stays first. It is the page the reader already has, and
    /// it is the only query whose absence would make the report about something
    /// they never asked for.
    static func planWithSourceTarget(
        _ queries: [PlannedQuery],
        title: String,
        limit: Int,
        target: ResearchSourceGuide.Target?
    ) -> [PlannedQuery] {
        guard limit > 0 else { return [] }
        guard let target else { return Array(queries.prefix(limit)) }
        var result = Array(queries.prefix(limit - 1))
        // An English publisher is asked in English when the plan already has an
        // English phrasing. The plan is not asked to translate: inventing a
        // translation would put words the reader never saw into the one query
        // whose results are quoted back.
        let englishSubject = target.language == .en
            ? queries.map(\.text).first(where: { Self.isEnglishQuery($0) })
            : nil
        if target.language == .en, englishSubject == nil {
            // A Chinese headline sent to an English publisher is a guaranteed
            // miss: measured on this machine, the Chinese `site:` query for the
            // Double-11 topic returned the site's annual shipment forecast and
            // produced no first-hand row. If the plan has no English phrasing,
            // keep the model's queries and save the slot.
            return Array(queries.prefix(limit))
        }
        let guided = PlannedQuery(
            text: ResearchSourceGuide.queryText(
                for: title,
                target: target,
                englishSubject: englishSubject
            ),
            recency: nil,
            siteDomain: target.domain
        )
        if result.isEmpty {
            result.append(guided)
        } else {
            // Front-load the guided query into the first wave. The demand gate
            // can stop the second wave, and the reserved slot must not be the
            // thing it stops. The event query stays first.
            result.insert(guided, at: 1)
        }
        return result
    }

    /// The target domain this plan actually issued a guided `site:` query for,
    /// or nil when it issued none. `sourceTarget` alone is not evidence: the
    /// English path returns the model's plan unchanged when it has no English
    /// phrasing, and a zero-limit plan carries no query at all. Naming a domain
    /// there would say a guided query was spent when none was.
    static func issuedTargetDomain(
        in queries: [PlannedQuery],
        target: ResearchSourceGuide.Target?
    ) -> String? {
        guard let target else { return nil }
        return queries.contains { $0.siteDomain == target.domain }
            ? target.domain
            : nil
    }

    /// Whether a planned query is phrased in English: no CJK characters and at
    /// least a few Latin letters. Used only to pick a subject for an
    /// English-language publisher; a plan with no English query keeps the
    /// headline exactly as written.
    static func isEnglishQuery(_ text: String) -> Bool {
        var latin = 0
        for scalar in text.unicodeScalars {
            if isCJK(scalar) { return false }
            if scalar.isASCII, scalar.properties.isAlphabetic { latin += 1 }
        }
        return latin >= 6
    }

    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF:
            return true
        default:
            return false
        }
    }

    /// What the method section reports as searched: only the first-round
    /// queries that were actually dispatched, plus the gap round's own list.
    ///
    /// The demand gate can stop after the first wave. Reporting the full plan in
    /// that case would tell the reader six queries were searched when three
    /// were — the same class of error as the old "7 of 6" progress row, just in
    /// the other direction. An incremental pass issues no search at all, so it
    /// keeps the prior report's list unchanged.
    static func reportedQueries(
        planned: [PlannedQuery],
        dispatchedEventCount: Int,
        gapQueries: [String],
        isIncremental: Bool
    ) -> [String] {
        if isIncremental { return planned.map(\.text) }
        return Array(planned.prefix(max(0, dispatchedEventCount))).map(\.text) + gapQueries
    }

    static func templateQueries(
        title: String,
        language: AppLanguage,
        recency: SearchRecency
    ) -> [PlannedQuery] {
        let variants: [String]
        if language == .en {
            variants = [
                "\(title) timeline",
                "\(title) latest news",
                "\(title) official response",
                "\(title) fact check",
                "\(title) background",
                "\(title) controversy",
            ]
        } else {
            variants = [
                "\(title) 事件 时间线",
                "\(title) 最新进展",
                "\(title) 官方回应",
                "\(title) 事实核查",
                "\(title) 背景",
                "\(title) 争议",
            ]
        }
        return variants.map { PlannedQuery(text: $0, recency: recency) }
    }

    static func resolveDocument(_ item: RawEvidence, in batch: [ResearchDocument]) -> ResearchDocument? {
        if let index = item.sourceIndex, (1...batch.count).contains(index) {
            return batch[index - 1]
        }
        if let url = item.url {
            let canonical = ContentIdentity.canonicalURL(url)
            return batch.first { $0.canonicalURL == canonical }
        }
        return nil
    }

    /// How many quotes the synthesis call may see.
    ///
    /// 24 was a ceiling with no stated derivation. It was adequate while a page
    /// returned at most one quote (0.75 measured): eight pages produced 6–12
    /// candidates, so the gap round's follow-ups always fit. The extraction
    /// change asks for two to three quotes per page, so the first pass alone can
    /// now produce 24 — and the gap round's candidates are appended afterwards,
    /// which means `prefix(24)` dropped **every** follow-up. Those follow-ups are
    /// the more valuable half: they exist to answer the specific questions the
    /// first pass could not, and they cost a second search each.
    ///
    /// 32 is 24 + the largest gap round this app can run: `gapRoundAllowance`
    /// times two pages per call, three quotes per page, is at most eight for
    /// deep. The order of `candidates` is never changed — the numbering here has
    /// to match the numbering `ReportValidator.buildEvidence` assigns from the
    /// same ordered list, or the model's E-numbers would point at other quotes.
    static let maximumEvidenceCards = 32

    static func evidenceCards(from candidates: [EvidenceCandidate]) -> [ResearchPrompts.EvidenceCard] {
        var cards: [ResearchPrompts.EvidenceCard] = []
        for candidate in EvidenceIdentity.ordered(candidates) {
            let quote = candidate.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            cards.append(
                ResearchPrompts.EvidenceCard(
                    id: "E\(cards.count + 1)",
                    title: candidate.title,
                    url: candidate.url,
                    quote: quote,
                    stance: candidate.stance,
                    publishedAt: candidate.publishedAt
                )
            )
            if cards.count >= Self.maximumEvidenceCards { break }
        }
        return cards
    }

    static func cappedDocuments(
        _ documents: [ResearchDocument],
        maxCharacters: Int
    ) -> [ResearchDocument] {
        var remaining = maxCharacters
        var output: [ResearchDocument] = []
        for document in documents {
            guard remaining > 0 else { break }
            let text = String(document.text.prefix(remaining))
            guard !text.isEmpty else { continue }
            output.append(
                ResearchDocument(
                    url: document.url,
                    title: document.title,
                    text: text,
                    publishedAt: document.publishedAt,
                    fetchedAt: document.fetchedAt,
                    source: document.source
                )
            )
            remaining -= text.count
        }
        return output
    }

    static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen: Set<T> = []
        return values.filter { seen.insert($0).inserted }
    }

    /// Puts the seed article's own page into the reading list.
    ///
    /// 91% of this machine's reports never read the article they were launched
    /// from (8 of 92 records had their own seed URL in their evidence), so a
    /// report about a story routinely described the story's context instead of
    /// the story. The seed URL was already whitelisted for citation but was
    /// never fetched.
    ///
    /// It **replaces** the last selected page rather than being added to the
    /// list, and that is not a budget convenience: extraction runs
    /// `extractionBatchCount` batches of two pages, which is exactly
    /// `pageCount`, so a ninth page for a deep pass would be read and then
    /// never extracted. Trading the weakest-ranked search hit for the article
    /// the reader actually asked about is the right side of that trade.
    ///
    /// The displaced hit is returned rather than dropped. A seed page that
    /// cannot be read at all — a paywall, a JavaScript-only shell, a page under
    /// the reader's minimum length — would otherwise cost the pass a whole page
    /// of research, which is the exact loss this change exists to stop. The
    /// caller reads the substitute when the seed yields no document, so the
    /// slot is only spent when the seed actually paid off.
    ///
    /// Returns the selection unchanged with no substitute when there is no seed
    /// URL to promote.
    static func promotingSeed(
        _ selected: [SearchHit],
        seedURL: String?,
        seedTitle: String,
        seedSnippet: String,
        limit: Int
    ) -> (selected: [SearchHit], displaced: SearchHit?) {
        guard limit > 0,
              let seedURL,
              let parsed = URL(string: seedURL),
              let host = parsed.host, !host.isEmpty else {
            return (selected, nil)
        }
        // Already in the list: move it to the front instead of duplicating it.
        // Search providers return the seed article often, and reading the same
        // page twice would spend a page slot to produce identical quotes.
        // `isSameArticle` rather than a canonical comparison: a feed link such
        // as `?f=rss` is the same article, and the digest record that motivated
        // this change linked exactly that way.
        if let seedHit = selected.first(where: { Self.isSameArticle($0.url, seedURL) }) {
            let rest = selected.filter { !Self.isSameArticle($0.url, seedURL) }
            return (Array(([seedHit] + rest).prefix(limit)), nil)
        }

        let hit = SearchHit(
            url: seedURL,
            title: seedTitle,
            snippet: seedSnippet,
            publishedAt: nil,
            inlineContent: nil,
            provider: .tavily,
            providerRank: 0
        )
        // Nothing to give up while the list is not full yet.
        guard selected.count >= limit, let last = selected.last else {
            return (Array(([hit] + selected).prefix(limit)), nil)
        }
        return (Array(([hit] + selected.dropLast()).prefix(limit)), last)
    }

    /// Whether two URLs point at the same article for the purpose of spending
    /// one reading slot on it.
    ///
    /// `ContentIdentity.canonicalURL` keeps every query parameter except known
    /// tracking ones, and that is right: on `/article.html?id=1` the query **is**
    /// the article's identity, so dropping it would merge two different stories.
    /// But feed links carry a decorative parameter instead — the digest record
    /// that motivated this change linked as
    /// `36kr.com/p/4091496292416134?f=rss` — and a strict canonical comparison
    /// then treated one article as two, spending two of the pass's slots to read
    /// the same page and produce identical quotes.
    ///
    /// The rule: canonical equality always counts. Beyond that, the query is
    /// treated as decoration only when the last path component is long enough to
    /// be an id or a slug (12 characters); a short component like `article.html`
    /// is a container, and there the query is what distinguishes one story from
    /// the next.
    static func isSameArticle(_ lhs: String, _ rhs: String) -> Bool {
        let left = ContentIdentity.canonicalURL(lhs)
        let right = ContentIdentity.canonicalURL(rhs)
        if left == right { return true }
        guard let leftBare = bareArticlePath(left), let rightBare = bareArticlePath(right) else {
            return false
        }
        return leftBare == rightBare
    }

    /// `scheme://host/path` when the last path component can identify an article
    /// on its own, else nil. See `isSameArticle(_:_:)`.
    private static func bareArticlePath(_ url: String) -> String? {
        guard let components = URLComponents(string: url),
              let host = components.host?.lowercased(),
              let scheme = components.scheme?.lowercased() else { return nil }
        let path = components.path
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        // A length floor alone is not enough, and a 12-character one is actively
        // wrong: `article.html`, `default.aspx`, `content.html` and
        // `article.aspx` are all exactly 12 characters, and they are the
        // container pages of older CMSes. Treating the query as decoration there
        // merges `/news/article.html?id=1` with `?id=2` — two different stories —
        // and `promotingSeed` then keeps the search hit and drops the seed, so
        // the reader gets a report about a page they never opened.
        //
        // So: a page-extension component only identifies an article when it also
        // carries a number (`/story/20261130.html`). A slug or an opaque id has
        // no extension at all (`cm15ekqvlezeo`, `4091496292416134`) and is
        // accepted at 12 characters.
        let lowered = last.lowercased()
        let containerExtensions = [".html", ".htm", ".php", ".asp", ".aspx", ".jsp", ".shtml", ".cgi"]
        let looksLikeContainer = containerExtensions.contains { lowered.hasSuffix($0) }
        let hasDigit = last.unicodeScalars.contains { $0.isASCII && CharacterSet.decimalDigits.contains($0) }
        if looksLikeContainer, !hasDigit { return nil }
        // 12 is the same floor `ReportValidator.storyPath` uses for the same
        // reason: shorter than this is a container page or a section name, not
        // an article id.
        guard last.count >= 12 else { return nil }
        return "\(scheme)://\(host)\(path)"
    }

    static func selectPages(
        _ hits: [SearchHit],
        topic: String,
        limit: Int,
        /// Host whose pages come first. A guided `site:` hit is first-hand by
        /// construction, but it arrives as tier 3 for publishers this catalog
        /// does not list (ithome, maoyan), so a plain tier sort would rank it
        /// out of every slot. Measured consequence before this parameter: the
        /// guided page was 5th of 4 slots and never read.
        preferredDomain: String? = nil,
        /// The phrasing the guided query used, so an English hit is judged
        /// against English words rather than the Chinese headline.
        preferredAnchor: String? = nil
    ) -> [SearchHit] {
        let ranked = SearchResultRanking.deduplicated(hits)
        guard limit > 0 else { return [] }

        var preferred: [SearchHit] = []
        var relevant: [SearchHit] = []
        var rest: [SearchHit] = []
        for hit in ranked {
            if let preferredDomain,
               Self.isTargetedHit(
                   hit,
                   domain: preferredDomain,
                   topic: topic,
                   anchorText: preferredAnchor ?? topic
               ) {
                // A guided hit already satisfies every gate; an ordinary query's
                // hit on the same host does not, and must go through the normal
                // ordering. Promoting by host alone let a section page from the
                // target site take the first slot and count as a guided hit.
                preferred.append(hit)
            } else if TopicFingerprint.isOnTopic(hit.title + " " + hit.snippet, topic: topic) {
                relevant.append(hit)
            } else {
                rest.append(hit)
            }
        }
        // Inside the same relevance bucket, a snippet that already carries a
        // figure is more likely to become evidence than one that does not. This
        // is an ordering rule, not a filter: the no-figure pages keep the slots
        // the figures cannot fill.
        var withFacts: [SearchHit] = []
        var withoutFacts: [SearchHit] = []
        for hit in relevant {
            if Self.hasFactSignal(hit.title + " " + hit.snippet) {
                withFacts.append(hit)
            } else {
                withoutFacts.append(hit)
            }
        }
        let ordered = preferred + withFacts + withoutFacts + rest

        // One page per host, so six slots mean six independent sources instead
        // of four copies of one wire story. Measured before this rule: 9 of 31
        // deep reports drew at least half their evidence from a single domain,
        // and every one of those was a reprint of the same article.
        var seenHosts = Set<String>()
        var diverse: [SearchHit] = []
        var overflow: [SearchHit] = []
        for hit in ordered {
            let host = Self.host(of: hit.url)
            if diverse.count < limit, seenHosts.insert(host).inserted {
                diverse.append(hit)
            } else {
                overflow.append(hit)
            }
        }
        // A topic carried by a single outlet would otherwise return fewer pages
        // than the depth asked for; fill the remaining slots from hosts already
        // used rather than under-reading.
        if diverse.count < limit {
            diverse.append(contentsOf: overflow.prefix(limit - diverse.count))
        }
        return Array(diverse.prefix(limit))
    }

    /// Whether the guided query produced a page that was actually selected.
    ///
    /// Matching the target host is not enough: an ordinary query can return a
    /// page on the same publisher, and that page never went through the
    /// `site:`-specific gates. The flag must answer the question the budget
    /// decision depends on: did the reserved slot produce a page this report
    /// will read?
    static func targetedHit(selected: [SearchHit], gatedURLs: Set<String>) -> Bool {
        guard !gatedURLs.isEmpty else { return false }
        return selected.contains { gatedURLs.contains($0.canonicalURL) }
    }

    /// How many gap queries this pass may issue.
    ///
    /// A hit from the guided `site:` query answers one angle with first-hand
    /// material, so the follow-up that would have chased that angle is not
    /// needed. A miss leaves the budget untouched: the pass already lost its
    /// slot, and shrinking the gap round as well would turn one bad guess into
    /// two.
    ///
    /// A two-query plan does not trade: it is the automatic standard profile
    /// (event plus one angle), where the guided query already replaced the only
    /// non-event query. Taking its follow-up too would leave the run with no
    /// second question at all, so that profile keeps its gap round even on a
    /// hit.
    static func gapQueryLimit(
        profile: DepthProfile,
        targetedSearchHit: Bool,
        /// Pages the round can actually read. A query whose hits have no page
        /// slot is a search that cannot produce evidence, so the query budget is
        /// capped by the page budget rather than computed beside it.
        pageLimit: Int
    ) -> Int {
        let allowance: Int
        if profile.queryCount >= 4 {
            allowance = max(0, profile.gapQueryCount - (targetedSearchHit ? 1 : 0))
        } else {
            allowance = profile.gapQueryCount
        }
        return min(allowance, max(0, pageLimit))
    }

    /// Whether a `site:`-restricted hit is usable.
    ///
    /// Three gates, all required. The host gate covers a provider that ignores
    /// the operator and answers with whatever it likes. The path gate covers the
    /// section index: a `site:` result snippet is generated from the query, so a
    /// section page's snippet repeats the topic words and passes the topic gate
    /// — measured on `…/cn/insights`, which would otherwise be read as a source.
    /// The topic gate covers the opposite failure, measured live: even when the
    /// operator holds, a strong domain returns articles about other stories.
    static func isTargetedHit(
        _ hit: SearchHit,
        domain: String,
        topic: String,
        /// The phrasing the query actually used. For an English publisher this
        /// is the plan's English subject, not the Chinese headline; judging an
        /// English page against Chinese bigrams rejects every hit.
        anchorText: String? = nil
    ) -> Bool {
        guard matchesHost(hit.url, domain: domain) else { return false }
        guard !isSectionPage(hit.url) else { return false }
        guard ResearchSourceGuide.allowsContainerPath(domain) || isContentPath(hit.url) else {
            return false
        }
        let subject = anchorText ?? topic
        guard passesTopicAnchor(hit, subject: subject) else { return false }
        return TopicFingerprint.isOnTopic(hit.title + " " + hit.snippet, topic: subject)
    }

    /// A targeted hit must be about the query's subject, not merely about the
    /// publisher.
    ///
    /// Measured live: `site:counterpointresearch.com 2026 双十一手机销量`
    /// returned the site's annual shipment forecast. It shares `手机` with the
    /// headline and nothing else, yet it passed the topic gate at its minimum.
    /// A distinctive bigram is required; when the subject consists only of
    /// generic words, any shared bigram is enough.
    static func passesTopicAnchor(_ hit: SearchHit, subject: String) -> Bool {
        let text = normalizedForMatching(hit.title + " " + hit.snippet)
        let bigrams = topicBigrams(subject)
        guard !bigrams.isEmpty else { return true }
        let anchors = bigrams.subtracting(genericTopicBigrams)
        if anchors.isEmpty {
            return bigrams.contains(where: { text.contains($0) })
        }
        return anchors.contains(where: { text.contains($0) })
    }

    /// Two-character CJK windows plus Latin words of four letters or more.
    /// Digits are not tokens: a year is not an anchor. `双11` is folded to
    /// `双十一` because both spellings name the same event and a headline may
    /// use either.
    static func topicBigrams(_ subject: String) -> Set<String> {
        let folded = normalizedForMatching(subject)
        var result: Set<String> = []
        var run: [Character] = []
        func flush() {
            if run.count >= 2 {
                for index in 0..<(run.count - 1) {
                    result.insert(String(run[index...index + 1]))
                }
            }
            run.removeAll(keepingCapacity: true)
        }
        for character in folded {
            if let scalar = character.unicodeScalars.first, isCJK(scalar) {
                run.append(character)
            } else {
                flush()
            }
        }
        flush()
        for word in folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            guard word.count >= 4, word.contains(where: \.isLetter) else { continue }
            result.insert(String(word))
        }
        return result
    }

    static func normalizedForMatching(_ text: String) -> String {
        text
            .folding(
                options: [.widthInsensitive, .caseInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()
            .replacingOccurrences(of: "双 11", with: "双十一")
            .replacingOccurrences(of: "双11", with: "双十一")
    }

    /// Bigrams that appear in almost any headline about the same industry.
    /// Sharing one says nothing about the event, so it cannot satisfy the
    /// anchor gate on its own.
    static let genericTopicBigrams: Set<String> = [
        "手机", "机销", "销量", "市场", "场份", "份额", "数据", "据分",
        "中国", "国手", "公司", "年度", "同比", "增长", "下降", "发布",
        "产品", "品牌", "行业", "报告", "最新", "今年", "去年", "季度",
        "月份", "亿元", "万元", "美元", "影响", "原因", "预计", "成为",
        "smartphone", "phone", "phones", "market", "markets", "sales",
        "data", "china", "report", "growth", "decline", "company",
        "industry", "launch", "product", "products",
    ]

    /// Hits of one query. The section/PDF gate runs for every query, because an
    /// index page wastes a read slot no matter which query found it; the
    /// `site:`-specific gates only apply to the guided query.
    static func gatedHits(
        _ hits: [SearchHit],
        for query: PlannedQuery,
        topic: String
    ) -> [SearchHit] {
        let usable = hits.filter { !isSectionPage($0.url) }
        guard let domain = query.siteDomain else { return usable }
        let anchor = ResearchSourceGuide.subject(in: query.text) ?? topic
        return usable.filter {
            isTargetedHit($0, domain: domain, topic: topic, anchorText: anchor)
        }
    }

    /// Whether a URL addresses an index rather than an article.
    ///
    /// Deliberately conservative: the last path component must be a known
    /// section word, or the URL must be a PDF. Measured against the 293 evidence
    /// URLs on this machine, it rejects 2 (0.7%) — a newsroom index and a PDF —
    /// so it cannot eat real articles. It is not the strict `isContentPath` used
    /// for `site:` queries: that one is safe only because the guided publishers'
    /// sections are known short words, and applying it everywhere would reject
    /// BBC's `/simp` and Xinhua's `/c.html`, both of which are articles.
    static func isSectionPage(_ url: String) -> Bool {
        guard let components = URLComponents(string: url) else { return false }
        let path = components.path
        if path.lowercased().hasSuffix(".pdf") { return true }
        let last = path
            .split(separator: "/")
            .last
            .map { $0.lowercased() } ?? ""
        return sectionSegments.contains(last)
    }

    /// Last path components that name a list, not a story. Kept short on
    /// purpose: `story` is absent because ABC News puts real articles at
    /// `/story?id=…`, and `article` is absent because many sites use it as the
    /// article slug.
    static let sectionSegments: Set<String> = [
        "insights", "channel", "channels", "tag", "tags", "topic", "topics",
        "video", "videos", "live", "index", "latest", "archive", "archives",
        "category", "categories", "search", "articles", "news", "tech",
        "technology", "photos", "gallery",
    ]

    /// A page whose snippet already carries an ASCII figure is a page that can
    /// become evidence. Used only to order candidates inside the same relevance
    /// bucket, never to reject one: a strong story can still be told without a
    /// number in its search snippet.
    static func hasFactSignal(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            $0.isASCII && CharacterSet.decimalDigits.contains($0)
        }
    }

    /// Whether the event round can stop after a wave.
    ///
    /// Two conditions, both required. The pool must be able to fill every reading
    /// slot (one page per host), and it must contain at least one first- or
    /// second-tier publisher. Stopping on volume alone would freeze the report at
    /// whatever the first wave happened to return, and a full pool of tier-3
    /// reprints is not a good report.
    ///
    /// This only saves the second wave: the first wave is three concurrent
    /// dispatches, and cancelling an in-flight request wastes the budget that was
    /// already committed.
    static func shouldStopFirstRound(
        _ hits: [SearchHit],
        topic: String,
        pageCount: Int
    ) -> Bool {
        guard pageCount > 0 else { return true }
        let eligible = eligibleHits(hits, topic: topic)
        guard eligible.count >= pageCount else { return false }
        return eligible.contains {
            SourceTierCatalog.info(for: $0.url).tier.rawValue <= 2
        }
    }

    /// Hits that could actually fill a reading slot: not a section index, on
    /// topic, and one page per host. Mirrors `selectPages` closely enough to
    /// answer "would another query change the page set?", without spending a
    /// read to find out.
    static func eligibleHits(_ hits: [SearchHit], topic: String) -> [SearchHit] {
        var seenHosts = Set<String>()
        var output: [SearchHit] = []
        for hit in SearchResultRanking.deduplicated(hits) {
            guard !isSectionPage(hit.url) else { continue }
            guard TopicFingerprint.isOnTopic(hit.title + " " + hit.snippet, topic: topic) else {
                continue
            }
            let host = host(of: hit.url)
            guard seenHosts.insert(host).inserted else { continue }
            output.append(hit)
        }
        return output
    }

    /// Whether a URL addresses one page rather than a section index.
    ///
    /// Deliberately cheap: the last path component is an id, a slug or a page
    /// number. Container pages end in a short word (`insights`, `cn`); articles
    /// end in something longer or carry a number. The one measured exception is
    /// handled by `ResearchSourceGuide.allowsContainerPath`: a box-office
    /// dashboard *is* the data, not an index of it.
    ///
    /// Three acceptance signals sit in front of the leaf rules: a numeric page
    /// id of eight or more digits (`/2026112715472222516/index.html`, PBOC), a
    /// numeric `id` parameter (`newslist.php?types=csjd&id=4378`, CPCA), and an
    /// eight-digit dated directory that has a leaf below it (NEA). A dated
    /// directory must be exactly eight digits starting `19` or `20`; a
    /// six-digit month path does not count.
    ///
    /// Of the three, only the numeric page id and the dated directory were
    /// real articles the old rule rejected: NEA's `/20261123/…/c.html` and the
    /// two PBOC `/…/index.html` pages. CPCA's `newslist.php?…&id=4378` was
    /// already accepted at twelve characters; the `id` signal exists so the new
    /// `list` rejection below cannot kill it. PBOC's real articles also end in
    /// `index.html`, but the numeric page-id signal accepts them first, so the
    /// `index` leaf rule cannot reject them.
    ///
    /// A dated directory on its own is a list, not an article: `/20261123/` is
    /// the day's index and `/20261123/index.html` is the same page. A leaf must
    /// follow the date, that leaf must be file-like, and the path must not end
    /// in a slash — otherwise `/20261123/news/` (a section of that day) would
    /// pass as an article. The leaf must also not be an index page or a stem
    /// ending in `list` (`common_list.shtml`, `newslist.php`) — the two measured
    /// list pages the length rule wrongly accepted.
    ///
    /// The numeric `id` signal is scoped to a `list` stem on purpose. It exists
    /// to keep the `list` rejection from killing CPCA's measured article, not to
    /// accept every short page that carries `?id=1`; a general pass there would
    /// re-open `/20261123/news/?id=1`.
    static func isContentPath(_ url: String) -> Bool {
        guard let components = URLComponents(string: url) else { return false }
        let segments = components.path.split(separator: "/").map(String.init)
        guard let last = segments.last, !last.isEmpty else { return false }
        let stem = lastStem(of: last).lowercased()

        // A numeric page id is an article only when a file-like leaf follows
        // it: PBOC puts the article under `/.../2026112715472222516/index.html`.
        // A bare numeric directory such as `/12345678/news/` is a list.
        if segments.dropLast().contains(where: isNumericPageID),
           isFileLikeLeaf(last) {
            return true
        }
        if stem.hasSuffix("list"),
           components.queryItems?.contains(where: isNumericIDQueryItem) == true {
            return true
        }
        if stem.hasSuffix("list") { return false }
        if let datedIndex = segments.lastIndex(where: isDatedSegment) {
            // NEA's /20261123/.../c.html is an article; /20261123/,
            // /20261123/index.html and /20261123/news/ are not.
            guard !components.path.hasSuffix("/") else { return false }
            return datedIndex < segments.count - 1
                && stem != "index"
                && isFileLikeLeaf(last)
        }
        if last.count >= 12 { return true }
        return last.unicodeScalars.contains { $0.isASCII && CharacterSet.decimalDigits.contains($0) }
    }

    /// Whether the last path component looks like a file rather than a section
    /// directory. Shared by the numeric-page-id and dated-directory signals: a
    /// section name such as `news` is short, has no extension and carries no
    /// digit, so it cannot stand in for the article itself.
    private static func isFileLikeLeaf(_ last: String) -> Bool {
        last.contains(".")
            || last.count >= 12
            || last.unicodeScalars.contains { $0.isASCII && CharacterSet.decimalDigits.contains($0) }
    }

    /// A dated directory: exactly eight digits beginning `19` or `20`, as in
    /// NEA's `/20261123/`. A six-digit month directory (`/202611/`) does not
    /// qualify on its own.
    private static func isDatedSegment(_ segment: String) -> Bool {
        guard segment.count == 8,
              segment.hasPrefix("19") || segment.hasPrefix("20") else { return false }
        return segment.unicodeScalars.allSatisfy(isASCIIDigit)
    }

    /// A numeric page id of eight or more digits. PBOC names the article
    /// directory `2026112715472222516` and then ends the URL in `index.html`.
    ///
    /// A dated directory is also eight digits, so the date test must win here:
    /// without it NEA's `/20261123/` would pass as a page id and the day's list
    /// page would be accepted. PBOC's 19-digit ids are unaffected, and a
    /// non-date numeric id of exactly eight digits still counts.
    private static func isNumericPageID(_ segment: String) -> Bool {
        segment.count >= 8
            && !isDatedSegment(segment)
            && segment.unicodeScalars.allSatisfy(isASCIIDigit)
    }

    /// A query parameter `id` whose value is all digits, as in CPCA's
    /// `newslist.php?types=csjd&id=4378`. The name is matched case-insensitively;
    /// an `id` with a non-numeric value is not an article marker.
    private static func isNumericIDQueryItem(_ item: URLQueryItem) -> Bool {
        guard item.name.lowercased() == "id",
              let value = item.value,
              !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy(isASCIIDigit)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && CharacterSet.decimalDigits.contains(scalar)
    }

    /// Filename before its first extension dot: `newslist.php` → `newslist`,
    /// `common_list.shtml` → `common_list`.
    private static func lastStem(of last: String) -> String {
        last.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? last
    }

    /// Exact host or a subdomain of it. `stats.gov.cn` accepts
    /// `www.stats.gov.cn`; it does not accept `notstats.gov.cn`. A trailing dot
    /// is the same host — `SourceTierCatalog` already normalises it, so the gate
    /// does too rather than rejecting a page the catalog grades.
    static func matchesHost(_ url: String, domain: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        let target = domain.lowercased()
        let trimmedHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        let trimmedTarget = target.hasSuffix(".") ? String(target.dropLast()) : target
        return trimmedHost == trimmedTarget || trimmedHost.hasSuffix("." + trimmedTarget)
    }

    /// Host used only to group search hits by publisher. An unparsable URL
    /// stays its own group: grouping it under the raw string is harmless, while
    /// dropping it would lose a candidate page.
    private static func host(of url: String) -> String {
        URL(string: url)?.host?.lowercased() ?? url
    }
}
