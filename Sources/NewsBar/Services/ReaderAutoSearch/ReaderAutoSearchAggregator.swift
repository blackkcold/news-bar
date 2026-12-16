import Foundation

struct ReaderAutoSearchAggregation: Sendable, Equatable {
    var hits: [SearchHit]
    var candidates: [QuickSearchWebCandidate]
    var queries: [EvidenceQuery]
    var revision: Int
    var dispatchCount: Int
    var providers: [SearchProviderID]
    var failovers: Int
    var failures: [SearchProviderFailure]
    var partiallySatisfied: Bool
    var stoppedByAutomaticCap: Bool
    var stoppedByAutomaticQuotaUnavailable: Bool
    var noProviders: Bool
    var aborted: Bool
    /// True when the absolute 15-second deadline stopped at least one search
    /// dispatch or was already reached when the stage ended.
    var reachedDeadline: Bool
    /// True when at least one provider answered, even with zero hits. This
    /// separates "the web had nothing" from "the web could not be reached".
    var anySucceeded: Bool
    /// True once any successful provider batch contained at least one raw hit.
    /// Set before relevance/dedup filtering, so later empty batches cannot
    /// erase the fact that the provider did return rows.
    var receivedHits = false
}

enum ReaderAutoSearchGap: Equatable, Sendable {
    case comparisonMissingSide(String)
    case fewCandidates(onTopic: Int)
    case sameSource(domain: String)
    case recency
}

/// Why a bounded operation on one run ledger was refused before dispatch.
enum ReaderAutoSearchRunDenial: String, Sendable, Equatable {
    case busy
    case cancelled
    case unauthorized
    case stale
    case deadline
    case queryNotPlanned
    case queryLimit
    case searchBudget
    case readBudget
    case providerUnavailable
    case candidateUnavailable
}

/// Synchronous, lock-protected invalidation boundary shared by the search
/// ledger, read ledger and run context. Revocation/offline/private teardown
/// flips this immediately; late awaits compare the captured generation before
/// mutating or returning content.
final class ReaderAutoSearchRunGate: @unchecked Sendable {
    private let lock = NSLock()
    private var invalidated = false
    private var generation: UInt64 = 1

    var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func isCurrent(_ captured: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !invalidated && generation == captured
    }

    func invalidate() {
        lock.lock()
        if !invalidated {
            invalidated = true
            generation &+= 1
        }
        lock.unlock()
    }
}

/// Stable in-run identifiers for host candidates/queries. These never encode a
/// raw URL in the value handed to the model; the adapter keeps the mapping
/// inside the app.
struct ReaderAutoSearchCandidateHandle: Sendable, Equatable, Hashable {
    let key: String
}

struct ReaderAutoSearchCandidateEntry: Sendable, Equatable {
    let handle: ReaderAutoSearchCandidateHandle
    let candidate: QuickSearchWebCandidate
}

struct ReaderAutoSearchQuerySlot: Sendable, Equatable, Identifiable {
    let id: String
    let query: EvidenceQuery
}

struct ReaderAutoSearchSearchStats: Sendable, Equatable {
    let queries: [EvidenceQuery]
    let dispatchCount: Int
    let remainingQuerySlots: Int
    let remainingSearchDispatches: Int
    let remainingCandidateSlots: Int
    let remainingTicket: Int
    let receivedHits: Bool
    let reachedDeadline: Bool
    let aborted: Bool
    let busy: Bool
    let anySucceeded: Bool
    let failures: [SearchProviderFailure]
}

enum ReaderAutoSearchSearchOperationResult: Sendable, Equatable {
    case completed(batch: ReaderAutoSearchCandidateBatch?, added: [QuickSearchWebCandidate])
    case unavailable([SearchProviderFailure])
    case failed(SearchProviderFailure)
    case denied(ReaderAutoSearchRunDenial)
}

/// Bounded candidate collection for automatic side-window search.
///
/// The router deliberately stops at the first provider that answers. The side
/// window needs the opposite shape: keep that first answer, then try one
/// independent provider only when the collected evidence still has a concrete
/// gap. All provider calls share one `SearchAttemptTicket`, so cache hits are
/// free, retries are charged, and six HTTP dispatches is a hard ceiling.
enum ReaderAutoSearchAggregator {
    typealias SearchHandler = @Sendable (
        _ query: SearchQuery,
        _ configuration: SearchRouterConfiguration,
        _ ticket: SearchAttemptTicket
    ) async throws -> SearchBatch

    /// Errors and the batch are mapped inside the deadline race so the race
    /// itself only moves ordinary `Sendable` data.
    enum SearchCall: Sendable {
        case batch(SearchBatch)
        case unavailable([SearchProviderFailure])
        case failed
        case cancelled
    }

    static func aggregate(
        plan: EvidenceQueryPlan,
        intent: ReaderAutoSearchIntent,
        language: AppLanguage,
        settings: ReaderAutoSearchSearchSettings,
        localURLs: Set<String>,
        search: @escaping SearchHandler,
        ticket: SearchAttemptTicket,
        limits: ReaderAutoSearchLimits,
        deadline: Date,
        now: @escaping @Sendable () -> Date,
        isAllowed: @escaping @Sendable () async -> Bool,
        onUpdate: @escaping @Sendable (ReaderAutoSearchCandidateBatch) async -> Void
    ) async -> ReaderAutoSearchAggregation {
        let ledger = ReaderAutoSearchSearchLedger(
            plan: plan,
            intent: intent,
            language: language,
            settings: settings,
            localURLs: localURLs,
            search: search,
            ticket: ticket,
            limits: limits,
            deadline: deadline,
            now: now,
            isAllowed: isAllowed
        )
        return await ledger.runInitial(onUpdate: onUpdate)
    }

    // MARK: - Gap policy

    /// Ordered by how specific the fix is. A missing comparison side is the
    /// only gap that produces a synthesized query; the rest simply continue
    /// the plan `QueryPlanner` already derived from the user's words.
    static func gap(
        pool: CandidatePool,
        intent: ReaderAutoSearchIntent,
        limits: ReaderAutoSearchLimits,
        now: Date
    ) -> ReaderAutoSearchGap? {
        guard limits.targetReadPages > 0 else { return nil }

        let hits = pool.hits
        if intent.isComparison,
           let missing = intent.comparisonSides.first(where: { !pool.coveredSides.contains($0) }) {
            return .comparisonMissingSide(missing)
        }

        if hits.count < 2 {
            return .fewCandidates(onTopic: hits.count)
        }

        var counts: [String: Int] = [:]
        for hit in hits {
            let domain = hit.domain.isEmpty ? hit.canonicalURL : hit.domain
            counts[domain, default: 0] += 1
        }
        if let dominant = counts.max(by: { $0.value < $1.value }),
           dominant.value > limits.maxPerDomain {
            return .sameSource(domain: dominant.key)
        }
        if counts.count < min(2, hits.count) {
            return .sameSource(domain: counts.keys.first ?? "")
        }

        if intent.hasStrictTimeWindow, let days = intent.recency.days {
            let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
            let fresh = hits.contains { hit in
                guard let published = hit.publishedAt else { return false }
                return published >= cutoff
            }
            if !fresh { return .recency }
        }
        return nil
    }

    static func comparisonQuery(side: String, intent: ReaderAutoSearchIntent) -> EvidenceQuery? {
        let trimmed = side.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var text = trimmed
        let lower = text.lowercased()
        let hasModel = intent.models.contains { lower.contains($0.lowercased()) }
        if !hasModel, !intent.models.isEmpty {
            text = (intent.models.joined(separator: " ") + " " + trimmed)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        return EvidenceQuery(
            text: String(text.prefix(ReaderAutoSearchIntentDetector.maxQueryCharacters)),
            recency: intent.recency,
            role: .clause
        )
    }

    static func normalizedQuery(_ text: String) -> String {
        text
            .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }

    /// Narrow alias identity for the automatic side window only.
    ///
    /// `swift.org/x` and `www.swift.org/x` are the same document, but
    /// `ContentIdentity.canonicalURL` keeps them apart for manual search and
    /// research. Within this feature, one candidate slot is spent per document:
    /// the host is compared after dropping a leading `www.`, while the path and
    /// query must match exactly. No other subdomain is collapsed, no tracking
    /// parameter is stripped here, and `http`/`https` are treated as the same
    /// document. Any change to global identity stays out of scope.
    static func automaticURLKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              var host = components.host?.lowercased(),
              !host.isEmpty else {
            return "raw:\n" + trimmed.lowercased()
        }
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let query = components.percentEncodedQuery ?? ""
        return "auto-v1\n" + host + path + (query.isEmpty ? "" : "?" + query)
    }

    // MARK: - Candidate pool

    struct CandidatePool: Sendable {
        private var rows: [QuickSearchWebCandidate] = []
        private var index = QuickSearchRanker.WebIndex()
        var hits: [SearchHit] { rows.map(\.hit) }
        var count: Int { rows.count }
        var coveredSides: Set<String> { index.coveredSides }
        private var canonicalURLs: Set<String> = []
        /// Automatic-scope alias identity: same host after dropping a leading
        /// `www.` plus the same path and query. `ContentIdentity.canonicalURL`
        /// is deliberately unchanged so manual search and research keep their
        /// existing identity semantics.
        private var automaticURLs: Set<String> = []
        let limit: Int
        let maxPerDomain: Int

        init(limit: Int, maxPerDomain: Int) {
            self.limit = max(0, limit)
            self.maxPerDomain = max(1, maxPerDomain)
        }

        mutating func removeAll() {
            rows.removeAll(keepingCapacity: false)
            index = QuickSearchRanker.WebIndex()
            canonicalURLs.removeAll(keepingCapacity: false)
            automaticURLs.removeAll(keepingCapacity: false)
        }

        /// Returns true when at least one new canonical URL was accepted.
        mutating func insert(
            _ newHits: [SearchHit], policy: ReaderAutoSearchRelevance, localURLs: Set<String>
        ) -> Bool {
            !insertReturningAdded(newHits, policy: policy, localURLs: localURLs).isEmpty
        }

        /// Same admission as `insert`, returning only the rows that actually
        /// occupied a new slot so a supplement can tell the adapter what is new.
        mutating func insertReturningAdded(
            _ newHits: [SearchHit], policy: ReaderAutoSearchRelevance, localURLs: Set<String>
        ) -> [QuickSearchWebCandidate] {
            var added: [QuickSearchWebCandidate] = []
            for hit in newHits {
                guard rows.count < limit else { break }
                let canonical = hit.canonicalURL
                guard !canonical.isEmpty else { continue }
                let automatic = ReaderAutoSearchAggregator.automaticURLKey(hit.url)
                guard !canonicalURLs.contains(canonical),
                      !automaticURLs.contains(automatic) else { continue }
                let row = index.candidate(hit, topic: policy.queryTopic, localURLs: localURLs,
                                          admission: .automatic(policy))
                guard row.isOnTopic, row.duplicateOf == nil else { continue }
                canonicalURLs.insert(canonical)
                automaticURLs.insert(automatic)
                rows.append(row)
                added.append(row)
            }
            return added
        }

        /// `now` is the session clock, so freshness ordering matches the
        /// deadline and the recency window instead of whatever the wall clock
        /// said a moment later.
        func ranked(now: Date) -> [QuickSearchWebCandidate] {
            QuickSearchRanker.orderedWebCandidates(rows, maxPerDomain: maxPerDomain, now: now)
        }

        func candidateEntries(now: Date) -> [ReaderAutoSearchCandidateEntry] {
            ranked(now: now).map { candidate in
                ReaderAutoSearchCandidateEntry(
                    handle: ReaderAutoSearchCandidateHandle(
                        key: ReaderAutoSearchAggregator.automaticURLKey(candidate.hit.url)
                    ),
                    candidate: candidate
                )
            }
        }

        func hit(for handle: ReaderAutoSearchCandidateHandle) -> SearchHit? {
            rows.first {
                ReaderAutoSearchAggregator.automaticURLKey($0.hit.url) == handle.key
            }?.hit
        }
    }
}

extension ReaderAutoSearchAggregator {
    /// Maximum time a single source may occupy inside the run deadline. Half
    /// of the remaining time is left for an independent backup source, capped
    /// at five seconds so the 20-second manual transport timeout can never
    /// consume the side window's 15-second run.
    static let maxSingleSourceTimeout: TimeInterval = 5

    static func perSourceTimeout(remaining: TimeInterval) -> TimeInterval {
        guard remaining.isFinite, remaining > 0 else { return 0 }
        let share = remaining / 2
        return min(remaining, max(0.05, min(maxSingleSourceTimeout, share)))
    }
}

/// One bounded search ledger for a run. The initial aggregation and any later
/// adapter supplement share the same `SearchAttemptTicket`, plan slots, query
/// list, candidate pool and dispatch count. A supplement never creates a new
/// ticket or resets a limit.
actor ReaderAutoSearchSearchLedger {
    private struct PlannedQuery: Sendable {
        let id: String
        let query: EvidenceQuery
    }

    private let intent: ReaderAutoSearchIntent
    private let language: AppLanguage
    private let settings: ReaderAutoSearchSearchSettings
    private let localURLs: Set<String>
    private let search: ReaderAutoSearchAggregator.SearchHandler
    private let ticket: SearchAttemptTicket
    private let limits: ReaderAutoSearchLimits
    private let deadline: Date
    private var supplementDeadline: Date
    private let now: @Sendable () -> Date
    private let isAllowed: @Sendable () async -> Bool
    private let gate: ReaderAutoSearchRunGate?
    private let relevance: ReaderAutoSearchRelevance
    private let providers: [SearchProviderID]

    private var pool: ReaderAutoSearchAggregator.CandidatePool
    private var queue: [PlannedQuery]
    private var nextSlotNumber = 1
    private var usedQueries: Set<String> = []
    private var queries: [EvidenceQuery] = []
    private var revision = 0
    private var dispatchCount = 0
    private var providersAnswered: [SearchProviderID] = []
    private var failovers = 0
    private var failures: [SearchProviderFailure] = []
    private var partiallySatisfied = false
    private var stoppedByAutomaticCap = false
    private var stoppedByAutomaticQuotaUnavailable = false
    private var noProviders = false
    private var aborted = false
    private var reachedDeadline = false
    private var anySucceeded = false
    private var receivedHits = false
    private var started = false
    private var stopped = false
    private var busy = false
    private var invalidated = false
    /// Providers proven unavailable during this run (cooldown, rejected key,
    /// quota, pre-dispatch refusal or a source timeout). Later query variants
    /// skip them without spending a per-query provider slot.
    private var unavailableProviders: Set<SearchProviderID> = []

    init(
        plan: EvidenceQueryPlan,
        intent: ReaderAutoSearchIntent,
        language: AppLanguage,
        settings: ReaderAutoSearchSearchSettings,
        localURLs: Set<String>,
        search: @escaping ReaderAutoSearchAggregator.SearchHandler,
        ticket: SearchAttemptTicket,
        limits: ReaderAutoSearchLimits,
        deadline: Date,
        now: @escaping @Sendable () -> Date,
        isAllowed: @escaping @Sendable () async -> Bool,
        gate: ReaderAutoSearchRunGate? = nil
    ) {
        self.intent = intent
        self.language = language
        self.settings = settings
        self.localURLs = localURLs
        self.search = search
        self.ticket = ticket
        self.limits = limits.normalized
        self.deadline = deadline
        self.supplementDeadline = deadline
        self.now = now
        self.isAllowed = isAllowed
        self.gate = gate
        self.providers = settings.dispatchableProviders
        self.relevance = ReaderAutoSearchRelevance(query: intent.query)
        self.pool = ReaderAutoSearchAggregator.CandidatePool(
            limit: limits.normalized.maxCandidates,
            maxPerDomain: limits.normalized.maxPerDomain
        )
        let base = plan.queries.isEmpty
            ? [EvidenceQuery(text: intent.query, recency: intent.recency, role: .original)]
            : plan.queries
        var planned: [PlannedQuery] = []
        var slot = 1
        for query in base {
            planned.append(PlannedQuery(id: "Q\(slot)", query: query))
            slot += 1
        }
        self.queue = planned
        self.nextSlotNumber = slot
    }

    /// The summary stage owns a separate bounded window, so a model-requested
    /// supplement search may continue after the search phase deadline while
    /// the initial aggregation deadline stays untouched.
    func setSupplementDeadline(_ deadline: Date) {
        supplementDeadline = max(supplementDeadline, deadline)
    }

    // MARK: - Initial aggregation

    func runInitial(
        onUpdate: @escaping @Sendable (ReaderAutoSearchCandidateBatch) async -> Void
    ) async -> ReaderAutoSearchAggregation {
        guard !started, !busy else { return aggregationSnapshot() }
        if Task.isCancelled {
            aborted = true
            return aggregationSnapshot()
        }
        if invalidated || !gateAllows(nil) {
            markInvalidated()
            return aggregationSnapshot()
        }
        busy = true
        started = true
        let generation = gate?.currentGeneration ?? 0
        defer { busy = false }

        let limits = self.limits
        noProviders = providers.isEmpty
        guard !providers.isEmpty else {
            partiallySatisfied = false
            return aggregationSnapshot()
        }
        guard limits.maxQueries > 0, limits.maxSearchDispatches > 0 else {
            return aggregationSnapshot()
        }

        while !queue.isEmpty, queries.count < limits.maxQueries {
            if Task.isCancelled {
                aborted = true
                break
            }
            if invalidated || !gateAllows(generation) {
                markInvalidated()
                aborted = true
                break
            }
            if now() >= deadline {
                reachedDeadline = true
                break
            }
            if providers.allSatisfy({ unavailableProviders.contains($0) }) {
                break
            }

            let planned = queue.removeFirst()
            let query = planned.query
            let key = ReaderAutoSearchAggregator.normalizedQuery(query.text)
            guard !key.isEmpty, usedQueries.insert(key).inserted else { continue }
            queries.append(query)

            var attemptedProviders = 0
            var succeededForQuery = false
            var providerIndex = 0
            providerLoop: while attemptedProviders < limits.maxProvidersPerQuery {
                if Task.isCancelled {
                    aborted = true
                    break
                }
                if invalidated || !gateAllows(generation) {
                    markInvalidated()
                    aborted = true
                    break
                }
                if !(await isAllowed()) {
                    markInvalidated()
                    aborted = true
                    break
                }
                if Task.isCancelled {
                    aborted = true
                    break
                }
                if invalidated || !gateAllows(generation) {
                    markInvalidated()
                    aborted = true
                    break
                }
                if now() >= deadline {
                    reachedDeadline = true
                    break
                }
                if dispatchCount >= limits.maxSearchDispatches { break }
                if ticket.remaining <= 0 { break }

                // Once this query has an answer, a second provider is only
                // worth its dispatch when the merged evidence still has a gap.
                if succeededForQuery,
                   ReaderAutoSearchAggregator.gap(
                       pool: pool,
                       intent: intent,
                       limits: limits,
                       now: now()
                   ) == nil {
                    break
                }

                // Skip providers already proven unavailable in this run. They
                // do not consume either of the two real source slots.
                var nextProvider: SearchProviderID?
                while providerIndex < providers.count {
                    let candidate = providers[providerIndex]
                    providerIndex += 1
                    if !unavailableProviders.contains(candidate) {
                        nextProvider = candidate
                        break
                    }
                }
                guard let provider = nextProvider else { break }

                let dispatchedAt = now()
                let remaining = deadline.timeIntervalSince(dispatchedAt)
                guard remaining > 0 else {
                    reachedDeadline = true
                    break
                }
                let sourceTimeout = ReaderAutoSearchAggregator.perSourceTimeout(remaining: remaining)
                let callDeadline = min(deadline, dispatchedAt.addingTimeInterval(sourceTimeout))
                let before = ticket.used
                let configuration = SearchRouterConfiguration(
                    enabled: [provider],
                    keys: settings.dispatchKeys
                )
                let searchQuery = SearchQuery(
                    text: query.text,
                    recency: query.recency,
                    language: language.bcp47,
                    maxResults: limits.maxResultsPerSearch,
                    timeout: sourceTimeout
                )

                let call = await ReaderAutoSearchCallBudget.$deadline.withValue(callDeadline) {
                    await ReaderAutoSearchDeadline.run(
                        deadline: callDeadline,
                        now: now
                    ) { [search, ticket] in
                        do {
                            return ReaderAutoSearchAggregator.SearchCall.batch(
                                try await search(searchQuery, configuration, ticket)
                            )
                        } catch is CancellationError {
                            return .cancelled
                        } catch let error as SearchUnavailableError {
                            return .unavailable(error.failures)
                        } catch {
                            return .failed
                        }
                    }
                }

                switch call {
                case .deadline:
                    let delta = max(0, ticket.used - before)
                    dispatchCount += delta
                    if Task.isCancelled {
                        aborted = true
                        break providerLoop
                    }
                    if invalidated || !gateAllows(generation) {
                        markInvalidated()
                        aborted = true
                        break providerLoop
                    }
                    if now() >= deadline {
                        reachedDeadline = true
                        stopped = true
                        break providerLoop
                    }
                    // A single source timed out; its request was cancelled by
                    // the deadline helper and any late value is ignored. Keep
                    // the remaining time for another independent provider.
                    if delta > 0 { attemptedProviders += 1 }
                    failovers += 1
                    failures.append(
                        SearchProviderFailure(provider: provider, reason: .timeout)
                    )
                    unavailableProviders.insert(provider)
                    continue
                case .cancelled:
                    dispatchCount += max(0, ticket.used - before)
                    aborted = true
                    break providerLoop
                case .value(let value):
                    if Task.isCancelled {
                        dispatchCount += max(0, ticket.used - before)
                        aborted = true
                        break providerLoop
                    }
                    if invalidated || !gateAllows(generation) {
                        dispatchCount += max(0, ticket.used - before)
                        markInvalidated()
                        aborted = true
                        break providerLoop
                    }
                    guard await isAllowed() else {
                        dispatchCount += max(0, ticket.used - before)
                        markInvalidated()
                        aborted = true
                        break providerLoop
                    }
                    if Task.isCancelled {
                        dispatchCount += max(0, ticket.used - before)
                        aborted = true
                        break providerLoop
                    }
                    if invalidated || !gateAllows(generation) {
                        dispatchCount += max(0, ticket.used - before)
                        markInvalidated()
                        aborted = true
                        break providerLoop
                    }
                    switch value {
                    case .batch(let batch):
                        attemptedProviders += 1
                        dispatchCount += max(0, ticket.used - before)
                        providersAnswered.append(provider)
                        failovers += batch.failovers
                        failures.append(contentsOf: batch.failures)
                        markUnavailable(batch.failures)
                        anySucceeded = true
                        succeededForQuery = true
                        // Record the raw fact before relevance/dedup filtering.
                        receivedHits = receivedHits || !batch.hits.isEmpty

                        let added = pool.insertReturningAdded(
                            batch.hits,
                            policy: relevance,
                            localURLs: localURLs
                        )
                        if !added.isEmpty {
                            revision += 1
                            await onUpdate(aggregationSnapshotBatch(isFinal: false))
                        }
                    case .unavailable(let batchFailures):
                        let delta = max(0, ticket.used - before)
                        dispatchCount += delta
                        failures.append(contentsOf: batchFailures)
                        failovers += 1
                        // Pre-dispatch refusals (cooling, rejected key, quota,
                        // disabled) spent no ticket and must not consume one of
                        // the two real source slots. A cached/answered call or
                        // one that actually reached the transport does.
                        if delta > 0 { attemptedProviders += 1 }
                        markUnavailable(batchFailures)
                        if batchFailures.contains(where: { $0.reason == .automaticDailyCap }) {
                            stoppedByAutomaticCap = true
                            stopped = true
                            break providerLoop
                        }
                        if batchFailures.contains(where: { $0.reason == .automaticQuotaUnavailable }) {
                            stoppedByAutomaticQuotaUnavailable = true
                            stopped = true
                            break providerLoop
                        }
                        if batchFailures.contains(where: { $0.reason == .budgetExhausted }) {
                            stopped = true
                            break providerLoop
                        }
                        // A provider refused or failed; the next independent
                        // source may still answer. Nothing collected is lost.
                        continue
                    case .failed:
                        let delta = max(0, ticket.used - before)
                        dispatchCount += delta
                        if delta > 0 { attemptedProviders += 1 }
                        failovers += 1
                        failures.append(
                            SearchProviderFailure(provider: provider, reason: .transport)
                        )
                        unavailableProviders.insert(provider)
                        continue
                    case .cancelled:
                        dispatchCount += max(0, ticket.used - before)
                        aborted = true
                        break providerLoop
                    }
                }
            }

            if stopped || aborted { break }
            if providers.allSatisfy({ unavailableProviders.contains($0) }) { break }
            if dispatchCount >= limits.maxSearchDispatches { break }
            if ticket.remaining <= 0 { break }
            if now() >= deadline {
                reachedDeadline = true
                break
            }

            // A follow-up slot is reserved for a model-requested second round
            // and is never consumed by the initial loop. The planned expansion
            // query runs once up front even when the first batch already looks
            // sufficient, so the summary has material for explain + expand.
            let nextRole = queue.first?.query.role
            if nextRole == .followup { break }
            let gap = ReaderAutoSearchAggregator.gap(
                pool: pool,
                intent: intent,
                limits: limits,
                now: now()
            )
            if gap == nil, nextRole != .expansion { break }

            if queries.count >= limits.maxQueries { break }
            if case .comparisonMissingSide(let side) = gap,
               let extra = ReaderAutoSearchAggregator.comparisonQuery(side: side, intent: intent),
               !usedQueries.contains(ReaderAutoSearchAggregator.normalizedQuery(extra.text)) {
                queue.insert(PlannedQuery(id: "Q\(nextSlotNumber)", query: extra), at: 0)
                nextSlotNumber += 1
            }
            // Other gaps continue with the next query already in the plan.
            if queue.isEmpty { break }
        }

        if now() >= deadline {
            reachedDeadline = true
        }
        let remainingGap = ReaderAutoSearchAggregator.gap(
            pool: pool,
            intent: intent,
            limits: limits,
            now: now()
        )
        partiallySatisfied = pool.count > 0
            && (remainingGap != nil
                || stoppedByAutomaticCap
                || stoppedByAutomaticQuotaUnavailable
                || dispatchCount >= limits.maxSearchDispatches)
        return aggregationSnapshot()
    }

    // MARK: - Adapter supplement

    /// Executes one pre-planned query on one approved provider using the same
    /// ticket, query slots, candidate pool and dispatch ceiling. It never
    /// invents a query or resets a limit.
    func supplementSearch(
        query: EvidenceQuery,
        provider: SearchProviderID,
        onUpdate: @escaping @Sendable (ReaderAutoSearchCandidateBatch) async -> Void = { _ in }
    ) async -> ReaderAutoSearchSearchOperationResult {
        if Task.isCancelled { return .denied(.cancelled) }
        if invalidated || !gateAllows(nil) {
            markInvalidated()
            return .denied(.stale)
        }
        guard started else { return .denied(.busy) }
        guard !busy else { return .denied(.busy) }
        busy = true
        let generation = gate?.currentGeneration ?? 0
        defer { busy = false }

        guard await isAllowed() else {
            markInvalidated()
            return .denied(.unauthorized)
        }
        if Task.isCancelled { return .denied(.cancelled) }
        if invalidated || !gateAllows(generation) {
            markInvalidated()
            return .denied(.stale)
        }
        let supplementDeadline = self.supplementDeadline
        guard now() < supplementDeadline else {
            reachedDeadline = true
            return .denied(.deadline)
        }
        let limits = self.limits
        guard limits.maxQueries > 0, queries.count < limits.maxQueries else {
            return .denied(.queryLimit)
        }
        let key = ReaderAutoSearchAggregator.normalizedQuery(query.text)
        guard !key.isEmpty,
              query.recency == intent.recency,
              let slotIndex = queue.firstIndex(where: {
                  ReaderAutoSearchAggregator.normalizedQuery($0.query.text) == key
                      && $0.query.recency == query.recency
              }) else {
            return .denied(.queryNotPlanned)
        }
        guard dispatchCount < limits.maxSearchDispatches,
              ticket.remaining > 0,
              !stopped else {
            return .denied(.searchBudget)
        }
        guard providers.contains(provider),
              !unavailableProviders.contains(provider) else {
            return .denied(.providerUnavailable)
        }

        let slot = queue.remove(at: slotIndex)
        usedQueries.insert(key)
        queries.append(slot.query)
        let dispatchedAt = now()
        let remaining = supplementDeadline.timeIntervalSince(dispatchedAt)
        guard remaining > 0 else {
            reachedDeadline = true
            return .denied(.deadline)
        }
        let sourceTimeout = ReaderAutoSearchAggregator.perSourceTimeout(remaining: remaining)
        let callDeadline = min(supplementDeadline, dispatchedAt.addingTimeInterval(sourceTimeout))
        let before = ticket.used
        let configuration = SearchRouterConfiguration(
            enabled: [provider],
            keys: settings.dispatchKeys
        )
        let searchQuery = SearchQuery(
            text: slot.query.text,
            recency: slot.query.recency,
            language: language.bcp47,
            maxResults: limits.maxResultsPerSearch,
            timeout: sourceTimeout
        )
        let call = await ReaderAutoSearchCallBudget.$deadline.withValue(callDeadline) {
            await ReaderAutoSearchDeadline.run(
                deadline: callDeadline,
                now: now
            ) { [search, ticket] in
                do {
                    return ReaderAutoSearchAggregator.SearchCall.batch(
                        try await search(searchQuery, configuration, ticket)
                    )
                } catch is CancellationError {
                    return .cancelled
                } catch let error as SearchUnavailableError {
                    return .unavailable(error.failures)
                } catch {
                    return .failed
                }
            }
        }

        switch call {
        case .deadline:
            let delta = max(0, ticket.used - before)
            dispatchCount += delta
            if Task.isCancelled || now() >= supplementDeadline {
                reachedDeadline = true
                return .denied(.deadline)
            }
            if delta > 0 { failovers += 1 }
            let failure = SearchProviderFailure(provider: provider, reason: .timeout)
            failures.append(failure)
            unavailableProviders.insert(provider)
            return .failed(failure)
        case .cancelled:
            dispatchCount += max(0, ticket.used - before)
            if Task.isCancelled {
                aborted = true
                return .denied(.cancelled)
            }
            if invalidated || !gateAllows(generation) {
                markInvalidated()
                return .denied(.stale)
            }
            return .denied(.cancelled)
        case .value(let value):
            dispatchCount += max(0, ticket.used - before)
            if Task.isCancelled {
                aborted = true
                return .denied(.cancelled)
            }
            guard await isAllowed() else {
                markInvalidated()
                return .denied(.unauthorized)
            }
            if Task.isCancelled {
                aborted = true
                return .denied(.cancelled)
            }
            if invalidated || !gateAllows(generation) {
                markInvalidated()
                return .denied(.stale)
            }
            guard now() < supplementDeadline else {
                reachedDeadline = true
                return .denied(.deadline)
            }
            switch value {
            case .batch(let batch):
                providersAnswered.append(provider)
                failovers += batch.failovers
                failures.append(contentsOf: batch.failures)
                markUnavailable(batch.failures)
                anySucceeded = true
                receivedHits = receivedHits || !batch.hits.isEmpty
                let added = pool.insertReturningAdded(
                    batch.hits,
                    policy: relevance,
                    localURLs: localURLs
                )
                var updated: ReaderAutoSearchCandidateBatch?
                if !added.isEmpty {
                    revision += 1
                    let snapshot = aggregationSnapshotBatch(isFinal: false)
                    updated = snapshot
                    await onUpdate(snapshot)
                    if Task.isCancelled {
                        aborted = true
                        return .denied(.cancelled)
                    }
                    if invalidated || !gateAllows(generation) {
                        markInvalidated()
                        return .denied(.stale)
                    }
                }
                return .completed(batch: updated, added: added)
            case .unavailable(let batchFailures):
                failovers += 1
                failures.append(contentsOf: batchFailures)
                markUnavailable(batchFailures)
                if batchFailures.contains(where: { $0.reason == .automaticDailyCap }) {
                    stoppedByAutomaticCap = true
                    stopped = true
                }
                if batchFailures.contains(where: { $0.reason == .automaticQuotaUnavailable }) {
                    stoppedByAutomaticQuotaUnavailable = true
                    stopped = true
                }
                if batchFailures.contains(where: { $0.reason == .budgetExhausted }) {
                    stopped = true
                }
                return .unavailable(Array(batchFailures.prefix(12)))
            case .failed:
                failovers += 1
                let failure = SearchProviderFailure(provider: provider, reason: .transport)
                failures.append(failure)
                unavailableProviders.insert(provider)
                return .failed(failure)
            case .cancelled:
                if Task.isCancelled {
                    aborted = true
                    return .denied(.cancelled)
                }
                return .denied(.cancelled)
            }
        }
    }

    // MARK: - Provider availability and time budget

    private static func marksProviderUnavailable(_ reason: SearchFailureReason) -> Bool {
        switch reason {
        case .disabled, .missingKey, .authRejected, .forbidden,
             .rateLimited, .quotaExhausted, .coolingDown,
             .server, .timeout, .transport, .malformedResponse:
            return true
        case .budgetExhausted, .automaticDailyCap, .automaticQuotaUnavailable,
             .attemptLimit, .emptyQuery, .emptyResults:
            return false
        }
    }

    private func markUnavailable(_ failures: [SearchProviderFailure]) {
        for failure in failures {
            guard let provider = failure.provider,
                  Self.marksProviderUnavailable(failure.reason) else { continue }
            unavailableProviders.insert(provider)
        }
    }

    // MARK: - Snapshots and invalidation

    func stats() -> ReaderAutoSearchSearchStats {
        ReaderAutoSearchSearchStats(
            queries: queries,
            dispatchCount: dispatchCount,
            remainingQuerySlots: max(0, limits.maxQueries - queries.count),
            remainingSearchDispatches: max(0, limits.maxSearchDispatches - dispatchCount),
            remainingCandidateSlots: max(0, limits.maxCandidates - pool.count),
            remainingTicket: ticket.remaining,
            receivedHits: receivedHits,
            reachedDeadline: reachedDeadline,
            aborted: aborted,
            busy: busy,
            anySucceeded: anySucceeded,
            failures: Array(failures.prefix(12))
        )
    }

    func pendingQuerySlots() -> [ReaderAutoSearchQuerySlot] {
        queue.map { ReaderAutoSearchQuerySlot(id: $0.id, query: $0.query) }
    }

    func candidateEntries() -> [ReaderAutoSearchCandidateEntry] {
        pool.candidateEntries(now: now())
    }

    func hit(for handle: ReaderAutoSearchCandidateHandle) -> SearchHit? {
        pool.hit(for: handle)
    }

    func currentCandidates() -> [QuickSearchWebCandidate] {
        pool.ranked(now: now())
    }

    func invalidate() {
        markInvalidated()
    }

    // MARK: - Helpers

    private func gateAllows(_ captured: UInt64?) -> Bool {
        guard let gate else { return true }
        if let captured {
            return gate.isCurrent(captured)
        }
        return !gate.isInvalidated
    }

    private func markInvalidated() {
        guard !invalidated else { return }
        invalidated = true
        aborted = true
        stopped = true
        pool.removeAll()
        queue.removeAll(keepingCapacity: false)
        usedQueries.removeAll(keepingCapacity: false)
        gate?.invalidate()
    }

    private func aggregationSnapshotBatch(isFinal: Bool) -> ReaderAutoSearchCandidateBatch {
        ReaderAutoSearchCandidateBatch(
            revision: revision,
            query: intent.query,
            candidates: pool.ranked(now: now()),
            providers: providersAnswered,
            queryCount: queries.count,
            dispatchCount: dispatchCount,
            failovers: failovers,
            failures: Array(failures.prefix(12)),
            isFinal: isFinal
        )
    }

    private func aggregationSnapshot() -> ReaderAutoSearchAggregation {
        ReaderAutoSearchAggregation(
            hits: pool.hits,
            candidates: pool.ranked(now: now()),
            queries: queries,
            revision: revision,
            dispatchCount: dispatchCount,
            providers: providersAnswered,
            failovers: failovers,
            failures: Array(failures.prefix(12)),
            partiallySatisfied: partiallySatisfied,
            stoppedByAutomaticCap: stoppedByAutomaticCap,
            stoppedByAutomaticQuotaUnavailable: stoppedByAutomaticQuotaUnavailable,
            noProviders: noProviders,
            aborted: aborted,
            reachedDeadline: reachedDeadline,
            anySucceeded: anySucceeded,
            receivedHits: receivedHits
        )
    }
}
