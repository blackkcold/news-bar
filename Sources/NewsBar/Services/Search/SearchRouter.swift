import Foundation

/// Adapter over the persistent research cache. The default wraps
/// `ResearchCacheStore`; tests can inject counting or preloaded closures.
struct SearchPersistentCache: Sendable {
    let epoch: @Sendable () async -> Int
    let load: @Sendable (
        _ kind: ResearchCacheKind,
        _ key: String,
        _ now: Date,
        _ maxAge: TimeInterval?
    ) async -> Data?
    let save: @Sendable (
        _ payload: Data,
        _ kind: ResearchCacheKind,
        _ key: String,
        _ now: Date,
        _ epoch: Int?
    ) async -> Void

    init(store: ResearchCacheStore) {
        self.init(
            epoch: { await store.writeEpoch() },
            load: { kind, key, now, maxAge in
                await store.load(kind: kind, key: key, now: now, maxAge: maxAge)
            },
            save: { payload, kind, key, now, epoch in
                await store.store(
                    payload,
                    kind: kind,
                    key: key,
                    now: now,
                    epoch: epoch
                )
            }
        )
    }

    init(
        epoch: @escaping @Sendable () async -> Int,
        load: @escaping @Sendable (
            _ kind: ResearchCacheKind,
            _ key: String,
            _ now: Date,
            _ maxAge: TimeInterval?
        ) async -> Data?,
        save: @escaping @Sendable (
            _ payload: Data,
            _ kind: ResearchCacheKind,
            _ key: String,
            _ now: Date,
            _ epoch: Int?
        ) async -> Void
    ) {
        self.epoch = epoch
        self.load = load
        self.save = save
    }
}

/// Cache policy for one search call. `.shared` is the historical persistent
/// cache path and remains the default for every existing caller.
///
/// `.runOnly` ignores persistent cache reads/writes and uses only the
/// in-memory store owned by the supplied `SearchRunScope`. That scope is also
/// the pre-dispatch authorization/ticket barrier and is bound to one session
/// (or one tab's run): two scopes never share or coalesce results.
enum SearchCachePolicy: Sendable {
    case shared
    case runOnly(SearchRunScope)
}

enum SearchRunDispatchOutcome: Sendable {
    case ready(SearchDispatchPermit)
    case unauthorized
    case budgetExhausted
}

/// Typed denial raised at the real transport commit boundary when no request
/// was sent; the router converts it into the same failure reasons as the
/// historical pre-dispatch quota path.
enum SearchRunDispatchError: Error, Equatable, Sendable {
    case budgetExhausted
    case automaticDailyCap
    case automaticQuotaUnavailable
    case quotaExhausted
    case sourceTimeout
}

private enum SearchDispatchCommit: Sendable {
    case ticket(SearchAttemptTicket)
    case quota(
        quota: SearchQuotaStore,
        provider: SearchProviderID,
        keyed: Bool,
        trafficClass: SearchTrafficClass,
        automaticDailyLimit: Int?,
        ticket: SearchAttemptTicket
    )
}

/// One-shot proof that a single provider/HTTP dispatch was authorized. The
/// transport validates it again immediately before sending; quota and ticket
/// commitment happen inside that single transport send, never before it. A
/// second send with the same permit is rejected.
final class SearchDispatchPermit: @unchecked Sendable {
    private let scope: SearchRunScope
    let generation: UInt64
    private let commit: SearchDispatchCommit?
    private let deadline: Date?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var usedForTransport = false

    fileprivate init(
        scope: SearchRunScope,
        generation: UInt64,
        commit: SearchDispatchCommit?,
        deadline: Date?,
        now: @escaping @Sendable () -> Date
    ) {
        self.scope = scope
        self.generation = generation
        self.commit = commit
        self.deadline = deadline
        self.now = now
    }

    private func claimTransportUse() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !usedForTransport else { return false }
        usedForTransport = true
        return true
    }

    /// Actual-send barrier used by search providers and the strict page
    /// fetcher. It re-reads authorization, checks cancellation/liveness and
    /// commits quota + ticket synchronously at the transport boundary before
    /// allowing the request to run.
    func validateBeforeTransport() async throws {
        guard claimTransportUse() else { throw CancellationError() }
        try Task.checkCancellation()
        guard await scope.verifyAuthorization(),
              scope.isActive(generation: generation) else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        if let deadline, now() >= deadline {
            throw SearchRunDispatchError.sourceTimeout
        }
        guard let commit else { return }
        let generation = self.generation
        let scope = self.scope
        switch commit {
        case .ticket(let ticket):
            switch scope.consumeTicketAtTransport(ticket: ticket, generation: generation) {
            case .granted:
                return
            case .unauthorized, .cancelled:
                throw CancellationError()
            case .budgetExhausted:
                throw SearchRunDispatchError.budgetExhausted
            }
        case .quota(
            let quota,
            let provider,
            let keyed,
            let trafficClass,
            let automaticDailyLimit,
            let ticket
        ):
            let result = await quota.commitTransportDispatch(
                for: provider,
                keyed: keyed,
                trafficClass: trafficClass,
                automaticDailyLimit: automaticDailyLimit,
                deadline: deadline,
                now: now,
                gate: {
                    scope.consumeTicketAtTransport(ticket: ticket, generation: generation)
                },
                rollback: {
                    ticket.refund()
                }
            )
            switch result {
            case .committed:
                return
            case .automaticDailyCap:
                throw SearchRunDispatchError.automaticDailyCap
            case .automaticQuotaUnavailable:
                throw SearchRunDispatchError.automaticQuotaUnavailable
            case .quotaExhausted:
                throw SearchRunDispatchError.quotaExhausted
            case .sourceTimeout:
                throw SearchRunDispatchError.sourceTimeout
            case .unauthorized, .cancelled:
                throw CancellationError()
            case .budgetExhausted:
                throw SearchRunDispatchError.budgetExhausted
            }
        }
    }
}

/// Holds the current dispatch permit while a provider's transport is entered.
/// Manual/shared callers leave this nil and keep their historical path.
enum SearchDispatchContext {
    @TaskLocal static var permit: SearchDispatchPermit?
}

/// Per-session, in-memory isolation boundary for the Reader Auto Search path.
///
/// It stores only this run's search snapshots and fetched/inline pages, checks
/// authorization before reuse and before every real dispatch, and clears its
/// memory immediately on revocation/private/offline/session teardown. Global
/// quota, ledger cooldowns, fees and the shared router remain untouched.
final class SearchRunScope: @unchecked Sendable {
    let requiredEpoch: Int
    private let authorize: @Sendable () async -> ReaderAutoSearchAuthorization
    private let lock = NSLock()
    private var invalidated = false
    private var runGeneration: UInt64 = 1
    private var searchResults: [String: Data] = [:]
    private var pages: [String: ResearchDocument] = [:]

    init(
        requiredEpoch: Int,
        authorize: @escaping @Sendable () async -> ReaderAutoSearchAuthorization
    ) {
        self.requiredEpoch = requiredEpoch
        self.authorize = authorize
    }

    convenience init(
        authorization: ReaderAutoSearchAuthorization,
        authorize: @escaping @Sendable () async -> ReaderAutoSearchAuthorization
    ) {
        self.init(requiredEpoch: authorization.epoch, authorize: authorize)
        if !authorization.isGranted { invalidate() }
    }

    var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return runGeneration
    }

    /// Immediate synchronous teardown for revocation, private reading, offline
    /// transition or session/destroy callbacks. Late responses/writes compare
    /// their captured generation under the same lock and are rejected.
    func invalidate() {
        lock.lock()
        if !invalidated {
            invalidated = true
            runGeneration &+= 1
        }
        searchResults.removeAll(keepingCapacity: false)
        pages.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    @discardableResult
    func verifyAuthorization() async -> Bool {
        if isInvalidated { return false }
        let current = await authorize()
        guard current.isGranted, current.epoch == requiredEpoch else {
            invalidate()
            return false
        }
        return !isInvalidated
    }

    func isActive(generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !invalidated && runGeneration == generation
    }

    /// Re-check authorization and prepare a one-shot permit. No ticket or quota
    /// is charged here: commitment happens in `validateBeforeTransport()` at
    /// the real transport boundary. Passing nil is for page reads only.
    func prepareDispatch(
        ticket: SearchAttemptTicket?,
        quota: SearchQuotaStore? = nil,
        provider: SearchProviderID? = nil,
        keyed: Bool = false,
        trafficClass: SearchTrafficClass = .manual,
        automaticDailyLimit: Int? = nil,
        deadline: Date? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async -> SearchRunDispatchOutcome {
        guard await verifyAuthorization() else { return .unauthorized }
        if let ticket, ticket.remaining <= 0 { return .budgetExhausted }
        let commit: SearchDispatchCommit?
        if let ticket, let quota, let provider {
            commit = .quota(
                quota: quota,
                provider: provider,
                keyed: keyed,
                trafficClass: trafficClass,
                automaticDailyLimit: automaticDailyLimit,
                ticket: ticket
            )
        } else if let ticket {
            commit = .ticket(ticket)
        } else {
            commit = nil
        }
        return makeReadyPermit(commit, deadline: deadline, now: now)
    }

    private func makeReadyPermit(
        _ commit: SearchDispatchCommit?,
        deadline: Date?,
        now: @escaping @Sendable () -> Date
    ) -> SearchRunDispatchOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return .unauthorized }
        return .ready(
            SearchDispatchPermit(
                scope: self,
                generation: runGeneration,
                commit: commit,
                deadline: deadline,
                now: now
            )
        )
    }

    /// Short synchronous gate called inside `SearchQuotaStore`'s actor critical
    /// section (or directly for ticket-only permits). It checks scope
    /// liveness, cancellation and ticket capacity together without holding the
    /// lock across any await.
    func consumeTicketAtTransport(
        ticket: SearchAttemptTicket,
        generation: UInt64
    ) -> SearchRunGateDecision {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, runGeneration == generation else { return .unauthorized }
        if Task.isCancelled { return .cancelled }
        return ticket.consume() ? .granted : .budgetExhausted
    }

    // MARK: - Run-only memory

    func cachedSearchResult(for key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return nil }
        return searchResults[key]
    }

    @discardableResult
    func storeSearchResult(_ data: Data, for key: String, generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, runGeneration == generation else { return false }
        searchResults[key] = data
        return true
    }

    func cachedDocument(canonicalURL: String) -> ResearchDocument? {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return nil }
        return pages[canonicalURL]
    }

    @discardableResult
    func storeDocument(
        _ document: ResearchDocument,
        canonicalURL: String,
        generation: UInt64
    ) -> Bool {
        guard !canonicalURL.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, runGeneration == generation else { return false }
        pages[canonicalURL] = document
        return true
    }
}

/// Fixed-order search with quota/limit failover. The router owns only routing
/// state (cooldowns, rejected keys) and the disposable result cache. HTTP
/// budget accounting is delegated to a `SearchAttemptTicket` supplied by the
/// caller, so every dispatched request is charged exactly once even when the
/// call throws or is cancelled.
actor SearchRouter {
    private struct CachedSearchResult: Codable {
        let hits: [SearchHit]
        let providers: [SearchProviderID]
        let fetchedAt: Date
    }

    private let providers: [any SearchProvider]
    private let persistentCache: SearchPersistentCache
    private let now: @Sendable () -> Date
    /// Optional shared ledger. When present, a quota block survives a relaunch;
    /// without it the router stays in-memory only, which keeps tests hermetic.
    private let ledger: ResearchLedger?
    /// Local per-provider request guards. `nil` in tests that do not care.
    private let quota: SearchQuotaStore?

    private var cooldownUntil: [SearchProviderID: Date] = [:]
    private var consecutiveQuotaFailures: [SearchProviderID: Int] = [:]
    /// Fingerprint of the key that failed with 401. A changed key clears it.
    /// A keyless 401 never enters this map, so it cannot disable the session.
    private var invalidKeyFingerprints: [SearchProviderID: String] = [:]
    private var statuses: [SearchProviderID: SearchProviderStatus] = [:]

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    private static var defaultProviders: [any SearchProvider] {
        [
            TavilySearchProvider(),
            FirecrawlSearchProvider(),
            TinyFishSearchProvider(),
            ExaSearchProvider(),
            ParallelSearchProvider(),
            BraveSearchProvider(),
            ParallelMCPSearchProvider(),
        ]
    }

    init(
        providers: [any SearchProvider]? = nil,
        cache: ResearchCacheStore = ResearchCacheStore(),
        now: @escaping @Sendable () -> Date = { Date() },
        ledger: ResearchLedger? = nil,
        quota: SearchQuotaStore? = nil
    ) {
        self.providers = providers ?? Self.defaultProviders
        self.persistentCache = SearchPersistentCache(store: cache)
        self.now = now
        self.ledger = ledger
        self.quota = quota
    }

    init(
        providers: [any SearchProvider]? = nil,
        persistentCache: SearchPersistentCache,
        now: @escaping @Sendable () -> Date = { Date() },
        ledger: ResearchLedger? = nil,
        quota: SearchQuotaStore? = nil
    ) {
        self.providers = providers ?? Self.defaultProviders
        self.persistentCache = persistentCache
        self.now = now
        self.ledger = ledger
        self.quota = quota
    }

    func search(
        _ query: SearchQuery,
        configuration: SearchRouterConfiguration,
        maxAttempts: Int = DepthProfile.maxSearchHTTPCallsPerTask,
        maxProviderAttempts: Int = 3,
        useCache: Bool = true,
        maxAge: TimeInterval? = nil,
        ticket: SearchAttemptTicket? = nil,
        cachePolicy: SearchCachePolicy = .shared,
        deadline: Date? = nil
    ) async throws -> SearchBatch {
        let current = now()
        let cacheKey = Self.cacheKey(for: query, configuration: configuration)
        let attempts = ticket ?? SearchAttemptTicket(limit: maxAttempts)
        let runScope: SearchRunScope?
        let cacheEpoch: Int?

        switch cachePolicy {
        case .shared:
            runScope = nil
            cacheEpoch = await persistentCache.epoch()
        case .runOnly(let scope):
            runScope = scope
            cacheEpoch = nil
            guard await scope.verifyAuthorization() else { throw CancellationError() }
            try Task.checkCancellation()
            if let deadline, now() >= deadline {
                throw SearchUnavailableError(failures: [
                    SearchProviderFailure(provider: nil, reason: .timeout),
                ])
            }
            if let data = scope.cachedSearchResult(for: cacheKey),
               let cached = try? JSONDecoder().decode(CachedSearchResult.self, from: data) {
                guard await scope.verifyAuthorization(),
                      !scope.isInvalidated else {
                    throw CancellationError()
                }
                try Task.checkCancellation()
                if let deadline, now() >= deadline {
                    throw SearchUnavailableError(failures: [
                        SearchProviderFailure(provider: nil, reason: .timeout),
                    ])
                }
                return SearchBatch(
                    hits: Array(cached.hits.prefix(query.maxResults)),
                    providers: cached.providers,
                    attempts: 0,
                    failovers: 0,
                    fetchedAt: cached.fetchedAt
                )
            }
        }

        if case .shared = cachePolicy,
           useCache,
           let data = await persistentCache.load(.search, cacheKey, current, maxAge),
           let cached = try? JSONDecoder().decode(CachedSearchResult.self, from: data) {
            return SearchBatch(
                hits: Array(cached.hits.prefix(query.maxResults)),
                providers: cached.providers,
                attempts: 0,
                failovers: 0,
                fetchedAt: cached.fetchedAt
            )
        }
        let runGeneration = runScope?.generation

        let ordered = SearchProviderID.failoverOrder.compactMap { id in
            providers.first { $0.id == id }
        }
        guard !ordered.isEmpty else {
            throw SearchUnavailableError(failures: [
                SearchProviderFailure(provider: nil, reason: .disabled),
            ])
        }

        var failures: [SearchProviderFailure] = []
        var failovers = 0
        var providerDispatches = 0
        let dispatchLimit = maxProviderAttempts
            + (maxProviderAttempts > 0 && configuration.enabled.contains(.parallelMCP) ? 1 : 0)

        for provider in ordered {
            try Task.checkCancellation()
            guard configuration.enabled.contains(provider.id) else {
                record(.disabled, for: provider.id)
                continue
            }

            let key = configuration.key(for: provider.id)
            if provider.authMode.needsKeyToDispatch, key.isEmpty {
                record(.missingKey, for: provider.id)
                failures.append(SearchProviderFailure(provider: provider.id, reason: .missingKey))
                continue
            }

            let fingerprint = Self.fingerprint(key)
            if invalidKeyFingerprints[provider.id] == fingerprint {
                record(.authRejected, for: provider.id)
                failures.append(
                    SearchProviderFailure(provider: provider.id, reason: .authRejected)
                )
                continue
            }
            if invalidKeyFingerprints[provider.id] != nil {
                invalidKeyFingerprints.removeValue(forKey: provider.id)
            }

            // Use the later of memory and durable state.
            if let until = activeCooldown(for: provider.id, at: now()) {
                cooldownUntil[provider.id] = until
                record(.cooling, for: provider.id, until: until)
                failures.append(
                    SearchProviderFailure(
                        provider: provider.id,
                        reason: .coolingDown(until: until)
                    )
                )
                continue
            }

            // A single query must not walk six providers. Skips above are free;
            // this cap counts distinct providers, while the attempt ticket
            // separately caps every HTTP dispatch including retries.
            if provider.id == .parallelMCP {
                guard providerDispatches < dispatchLimit else {
                    failures.append(SearchProviderFailure(provider: nil, reason: .attemptLimit))
                    break
                }
            } else if providerDispatches >= maxProviderAttempts {
                if configuration.enabled.contains(.parallelMCP) { continue }
                failures.append(SearchProviderFailure(provider: nil, reason: .attemptLimit))
                break
            }

            let keyed = !key.isEmpty
            var retried = false
            var countedProvider = false
            providerAttempt: while true {
                try Task.checkCancellation()
                if let deadline, now() >= deadline {
                    failures.append(
                        SearchProviderFailure(provider: provider.id, reason: .timeout)
                    )
                    failovers += 1
                    break providerAttempt
                }
                if let runScope {
                    guard await runScope.verifyAuthorization() else {
                        throw CancellationError()
                    }
                    try Task.checkCancellation()
                    if let deadline, now() >= deadline {
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .timeout)
                        )
                        failovers += 1
                        break providerAttempt
                    }
                }
                // An in-flight peer may have been throttled during an
                // authorization await or between transport retries.
                if let until = activeCooldown(for: provider.id, at: now()) {
                    record(.cooling, for: provider.id, until: until)
                    failures.append(SearchProviderFailure(provider: provider.id, reason: .coolingDown(until: until)))
                    break providerAttempt
                }
                guard attempts.remaining > 0 else {
                    failures.append(
                        SearchProviderFailure(provider: nil, reason: .budgetExhausted)
                    )
                    throw SearchUnavailableError(failures: failures)
                }
                if runScope == nil {
                    if attempts.trafficClass.countsTowardAutomaticSearchCap,
                       let quota,
                       let dailyLimit = attempts.automaticDailyLimit,
                       await quota.automaticSearchLimitReached(limit: dailyLimit) {
                        failures.append(
                            SearchProviderFailure(provider: nil, reason: .automaticDailyCap)
                        )
                        throw SearchUnavailableError(failures: failures)
                    }
                    if let quota {
                        let allowed = await quota.consume(
                            for: provider.id,
                            keyed: keyed,
                            trafficClass: attempts.trafficClass,
                            automaticDailyLimit: attempts.automaticDailyLimit
                        )
                        if !allowed {
                            if attempts.trafficClass.countsTowardAutomaticSearchCap,
                               let dailyLimit = attempts.automaticDailyLimit,
                               await quota.automaticSearchLimitReached(limit: dailyLimit) {
                                failures.append(
                                    SearchProviderFailure(provider: nil, reason: .automaticDailyCap)
                                )
                                throw SearchUnavailableError(failures: failures)
                            }
                            record(.quotaExhausted, for: provider.id)
                            failures.append(
                                SearchProviderFailure(provider: provider.id, reason: .quotaExhausted)
                            )
                            break
                        }
                    }
                }
                do {
                    let hits: [SearchHit]
                    if let runScope {
                        switch await runScope.prepareDispatch(
                            ticket: attempts,
                            quota: quota,
                            provider: provider.id,
                            keyed: keyed,
                            trafficClass: attempts.trafficClass,
                            automaticDailyLimit: attempts.automaticDailyLimit,
                            deadline: deadline,
                            now: now
                        ) {
                        case .unauthorized:
                            throw CancellationError()
                        case .budgetExhausted:
                            failures.append(
                                SearchProviderFailure(provider: nil, reason: .budgetExhausted)
                            )
                            throw SearchUnavailableError(failures: failures)
                        case .ready(let permit):
                            try Task.checkCancellation()
                            if let deadline, now() >= deadline {
                                failures.append(
                                    SearchProviderFailure(provider: provider.id, reason: .timeout)
                                )
                                failovers += 1
                                break providerAttempt
                            }
                            if let runGeneration,
                               !runScope.isActive(generation: runGeneration) {
                                throw CancellationError()
                            }
                            if !countedProvider {
                                providerDispatches += 1
                                countedProvider = true
                            }
                            hits = try await SearchDispatchContext.$permit.withValue(permit) {
                                try await provider.search(query, key: key)
                            }
                        }
                    } else {
                        guard attempts.consume() else {
                            failures.append(
                                SearchProviderFailure(provider: nil, reason: .budgetExhausted)
                            )
                            throw SearchUnavailableError(failures: failures)
                        }
                        if !countedProvider {
                            providerDispatches += 1
                            countedProvider = true
                        }
                        hits = try await provider.search(query, key: key)
                    }
                    // Cancellation or a run deadline owns the final outcome;
                    // a late provider response must not be cached or returned.
                    try Task.checkCancellation()
                    if let deadline, now() >= deadline {
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .timeout)
                        )
                        failovers += 1
                        break providerAttempt
                    }
                    if let runScope {
                        guard await runScope.verifyAuthorization() else {
                            throw CancellationError()
                        }
                        try Task.checkCancellation()
                        if let deadline, now() >= deadline {
                            failures.append(
                                SearchProviderFailure(provider: provider.id, reason: .timeout)
                            )
                            failovers += 1
                            break providerAttempt
                        }
                        if let runGeneration,
                           !runScope.isActive(generation: runGeneration) {
                            throw CancellationError()
                        }
                    }
                    // A late success admitted before another request's 429
                    // does not revoke a current upstream delay.
                    if let until = activeCooldown(for: provider.id, at: now()) {
                        cooldownUntil[provider.id] = until
                        record(.cooling, for: provider.id, until: until)
                    } else {
                        consecutiveQuotaFailures[provider.id] = nil
                        cooldownUntil[provider.id] = nil
                        record(.succeeded, for: provider.id)
                    }

                    let limited = Array(
                        SearchResultRanking.deduplicated(hits).prefix(query.maxResults)
                    )
                    if limited.isEmpty,
                       provider.id != .parallelMCP,
                       configuration.enabled.contains(.parallelMCP) {
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .emptyResults)
                        )
                        failovers += 1
                        break
                    }
                    let batch = SearchBatch(
                        hits: limited,
                        providers: [provider.id],
                        attempts: attempts.used,
                        failovers: failovers,
                        fetchedAt: current,
                        failures: failures
                    )
                    if let runScope {
                        try Task.checkCancellation()
                        if let deadline, now() >= deadline {
                            failures.append(
                                SearchProviderFailure(provider: provider.id, reason: .timeout)
                            )
                            failovers += 1
                            break providerAttempt
                        }
                        guard let runGeneration,
                              runScope.isActive(generation: runGeneration) else {
                            throw CancellationError()
                        }
                        let payload = CachedSearchResult(
                            hits: batch.hits,
                            providers: batch.providers,
                            fetchedAt: batch.fetchedAt
                        )
                        guard let data = try? JSONEncoder().encode(payload),
                              runScope.storeSearchResult(
                                  data,
                                  for: cacheKey,
                                  generation: runGeneration
                              ) else {
                            throw CancellationError()
                        }
                    } else {
                        await store(batch, cacheKey: cacheKey, epoch: cacheEpoch ?? 0)
                    }
                    return batch
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as SearchRunDispatchError {
                    switch error {
                    case .budgetExhausted:
                        failures.append(
                            SearchProviderFailure(provider: nil, reason: .budgetExhausted)
                        )
                        throw SearchUnavailableError(failures: failures)
                    case .automaticDailyCap:
                        failures.append(
                            SearchProviderFailure(provider: nil, reason: .automaticDailyCap)
                        )
                        throw SearchUnavailableError(failures: failures)
                    case .automaticQuotaUnavailable:
                        failures.append(
                            SearchProviderFailure(
                                provider: nil,
                                reason: .automaticQuotaUnavailable
                            )
                        )
                        throw SearchUnavailableError(failures: failures)
                    case .sourceTimeout:
                        if countedProvider {
                            providerDispatches = max(0, providerDispatches - 1)
                            countedProvider = false
                        }
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .timeout)
                        )
                        failovers += 1
                        break providerAttempt
                    case .quotaExhausted:
                        if countedProvider {
                            providerDispatches = max(0, providerDispatches - 1)
                            countedProvider = false
                        }
                        record(.quotaExhausted, for: provider.id)
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .quotaExhausted)
                        )
                        // Quota is refused before the ticket gate commits and
                        // before any HTTP send. Leave this provider immediately
                        // instead of spinning on the same request.
                        break providerAttempt
                    }
                } catch let error as SearchUnavailableError {
                    throw error
                } catch {
                    // A provider maps URLSession cancellation to a transport
                    // error; do not fail over to the next provider after a
                    // user cancel.
                    if Task.isCancelled { throw CancellationError() }
                    if let runScope {
                        guard await runScope.verifyAuthorization() else {
                            throw CancellationError()
                        }
                    }
                    let mapped = SearchHTTPMapping.map(error)

                    if mapped == .unauthorized {
                        // Only a key that was actually supplied can be marked
                        // rejected. Firecrawl's keyless tier returning 401 must
                        // not turn into a permanent session-wide block.
                        if !key.isEmpty {
                            invalidKeyFingerprints[provider.id] = fingerprint
                        }
                        record(.authRejected, for: provider.id)
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .authRejected)
                        )
                        failovers += 1
                        break
                    }

                    if mapped == .forbidden {
                        // 403 is not proof of a bad key. Do not retry inside
                        // this research pass, but leave the next pass free to
                        // try again.
                        record(.forbidden, for: provider.id)
                        failures.append(
                            SearchProviderFailure(provider: provider.id, reason: .forbidden)
                        )
                        failovers += 1
                        break
                    }

                    if case .rateLimited(let retryAfter) = mapped {
                        let until = recordRateLimit(
                            for: provider.id,
                            at: now(),
                            retryAfter: retryAfter
                        )
                        record(.cooling, for: provider.id, until: until, failure: .rateLimited)
                        failures.append(
                            SearchProviderFailure(
                                provider: provider.id,
                                reason: .rateLimited
                            )
                        )
                        failovers += 1
                        break
                    }

                    if mapped == .quotaExhausted {
                        let until = recordQuotaExhaustion(
                            for: provider.id,
                            keyed: keyed,
                            at: now()
                        )
                        await quota?.exhaust(for: provider.id, keyed: keyed)
                        record(.quotaExhausted, for: provider.id, until: until)
                        failures.append(
                            SearchProviderFailure(
                                provider: provider.id,
                                reason: .quotaExhausted
                            )
                        )
                        failovers += 1
                        break
                    }

                    if (mapped.isServerError || mapped == .timeout), !retried {
                        // Only genuinely transient failures retry, and only
                        // once while both a ticket and enough run time remain.
                        // An exhausted ticket keeps the existing budget error.
                        if attempts.remaining <= 0 {
                            retried = true
                            continue
                        }
                        let remainingTime = deadline.map { $0.timeIntervalSince(now()) } ?? .infinity
                        if remainingTime > 0.25 {
                            retried = true
                            continue
                        }
                    }

                    switch mapped {
                    case .server(let status):
                        record(.transientFailure, for: provider.id, failure: .server(status))
                    case .timeout:
                        record(.transientFailure, for: provider.id, failure: .timeout)
                    case .malformedResponse:
                        record(
                            .transientFailure,
                            for: provider.id,
                            failure: .malformedResponse
                        )
                    case .emptyQuery:
                        record(.transientFailure, for: provider.id, failure: .emptyQuery)
                    default:
                        record(.transientFailure, for: provider.id, failure: .transport)
                    }
                    failures.append(
                        SearchProviderFailure(
                            provider: provider.id,
                            reason: Self.reason(for: mapped)
                        )
                    )
                    failovers += 1
                    break
                }
            }
        }

        if failures.isEmpty {
            failures.append(SearchProviderFailure(provider: nil, reason: .disabled))
        }
        throw SearchUnavailableError(failures: failures)
    }

    /// Called when a provider key is saved, cleared or migrated so an old 401
    /// does not outlive the credential it described. It never sends a request
    /// and never clears a quota cooldown.
    func clearAuthBlock(for provider: SearchProviderID) {
        invalidKeyFingerprints.removeValue(forKey: provider)
        if statuses[provider]?.state == .authRejected {
            statuses[provider] = SearchProviderStatus(provider: provider, state: .unattempted)
        }
    }

    /// Called when search settings change so an old 401 does not outlive its key.
    func resetKeyState() {
        invalidKeyFingerprints.removeAll()
    }

    func invalidProviders() -> Set<SearchProviderID> {
        Set(invalidKeyFingerprints.keys)
    }

    func cooldownRemaining(for provider: SearchProviderID, at date: Date? = nil) -> TimeInterval {
        let current = date ?? now()
        guard let until = activeCooldown(for: provider, at: current) else { return 0 }
        return max(0, until.timeIntervalSince(current))
    }

    /// Full settings snapshot. Reads configuration only; the current key never
    /// leaves this method.
    func statusSnapshot(
        configuration: SearchRouterConfiguration,
        at date: Date? = nil
    ) async -> [SearchProviderStatus] {
        let current = date ?? now()
        var result: [SearchProviderStatus] = []
        for id in SearchProviderID.failoverOrder {
            guard configuration.enabled.contains(id) else {
                result.append(SearchProviderStatus(provider: id, state: .disabled))
                continue
            }
            let key = configuration.key(for: id)
            let snapshot = await quota?.snapshot(for: id, keyed: !key.isEmpty, at: current)
            if id.authMode.needsKeyToDispatch, key.isEmpty {
                result.append(
                    SearchProviderStatus(provider: id, state: .missingKey, quota: snapshot)
                )
                continue
            }
            if let until = activeCooldown(for: id, at: current) {
                result.append(
                    SearchProviderStatus(
                        provider: id,
                        state: .cooling,
                        cooldownUntil: until,
                        lastFailure: .quotaExhausted,
                        quota: snapshot
                    )
                )
                continue
            }
            let fingerprint = Self.fingerprint(key)
            if invalidKeyFingerprints[id] == fingerprint {
                result.append(
                    SearchProviderStatus(
                        provider: id,
                        state: .authRejected,
                        lastFailure: .authRejected,
                        quota: snapshot
                    )
                )
                continue
            }
            var base = statuses[id] ?? SearchProviderStatus(provider: id, state: .unattempted)
            // A rejection is only meaningful for the key that produced it. The
            // fingerprint check above already matched the current key, so any
            // remaining auth rejection is a leftover from a different key or
            // provider configuration; it must not paint the new one as broken.
            if base.state == .authRejected {
                base = SearchProviderStatus(provider: id, state: .unattempted)
            }
            result.append(
                SearchProviderStatus(
                    provider: id,
                    state: base.state,
                    cooldownUntil: base.cooldownUntil,
                    lastFailure: base.lastFailure,
                    quota: snapshot
                )
            )
        }
        return result
    }

    /// The cache key includes the dispatchable provider set. Without it, a
    /// cached batch can be replayed after a provider is disabled and the report
    /// would still credit the closed provider.
    static func cacheKey(
        for query: SearchQuery,
        configuration: SearchRouterConfiguration? = nil
    ) -> String {
        let normalized = query.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var parts = [
            normalized,
            query.recency.rawValue,
            query.language ?? "",
            String(query.maxResults),
        ]
        if let configuration {
            let dispatchable = configuration.enabled
                .filter { provider in
                    !provider.authMode.needsKeyToDispatch || !configuration.key(for: provider).isEmpty
                }
                .map(\.rawValue)
                .sorted()
                .joined(separator: ",")
            parts.append("providers:\(dispatchable)")
        }
        return parts.joined(separator: "\u{001F}")
    }

    private func store(_ batch: SearchBatch, cacheKey: String, epoch: Int) async {
        let payload = CachedSearchResult(
            hits: batch.hits,
            providers: batch.providers,
            fetchedAt: batch.fetchedAt
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        await persistentCache.save(
            data,
            .search,
            cacheKey,
            batch.fetchedAt,
            epoch
        )
    }

    private func activeCooldown(for provider: SearchProviderID, at date: Date) -> Date? {
        let memory = cooldownUntil[provider].flatMap { $0 > date ? $0 : nil }
        let persisted = ledger?.providerCooldown(provider, at: date)
        return [memory, persisted].compactMap { $0 }.max()
    }

    /// The longer prohibition always wins, including a shorter throttled
    /// response arriving after a longer one while no ledger is configured.
    private func extendCooldown(for provider: SearchProviderID, until proposed: Date, at date: Date) -> Date {
        let until = max(proposed, activeCooldown(for: provider, at: date) ?? proposed)
        cooldownUntil[provider] = until
        ledger?.recordProviderCooldown(provider, until: until, at: date)
        return until
    }

    @discardableResult
    private func recordRateLimit(
        for provider: SearchProviderID,
        at date: Date,
        retryAfter: TimeInterval?
    ) -> Date {
        let failures = (consecutiveQuotaFailures[provider] ?? 0) + 1
        consecutiveQuotaFailures[provider] = failures
        let ladder: [TimeInterval] = [60, 300, 900, 3600]
        let backoff = ladder[min(failures - 1, ladder.count - 1)]
        // Honour the minimum requested delay, not an early one-day retry.
        // Retain the defensive floor. Extreme finite delays are parked at a
        // representable far-future date rather than resuming the next day.
        let delay = retryAfter.flatMap { $0.isFinite ? max($0, 60) : nil } ?? backoff
        let horizon = Date.distantFuture.timeIntervalSince(date)
        let until = delay > horizon ? Date.distantFuture : date.addingTimeInterval(delay)
        return extendCooldown(for: provider, until: until, at: date)
    }

    /// `402` means the allowance is gone, not that we were too fast. Park the
    /// provider until its own window resets instead of retrying in 15 minutes.
    @discardableResult
    private func recordQuotaExhaustion(
        for provider: SearchProviderID,
        keyed: Bool,
        at date: Date
    ) -> Date {
        let limit = SearchRateLimits.limit(for: provider, keyed: keyed)
        let until = limit.resetDate(after: date, calendar: Self.utcCalendar)
        return extendCooldown(for: provider, until: until, at: date)
    }

    private func record(
        _ state: SearchProviderState,
        for provider: SearchProviderID,
        until: Date? = nil,
        failure: SearchFailureReason? = nil
    ) {
        statuses[provider] = SearchProviderStatus(
            provider: provider,
            state: state,
            cooldownUntil: until,
            lastFailure: failure
        )
    }

    private static func reason(for error: SearchProviderError) -> SearchFailureReason {
        switch error {
        case .missingKey: return .missingKey
        case .unauthorized: return .authRejected
        case .forbidden: return .forbidden
        case .rateLimited: return .rateLimited
        case .quotaExhausted: return .quotaExhausted
        case .server(let status): return .server(status)
        case .timeout: return .timeout
        case .malformedResponse: return .malformedResponse
        case .emptyQuery: return .emptyQuery
        case .transport: return .transport
        }
    }

    private static func fingerprint(_ key: String) -> String {
        ContentIdentity.digest("search-key\n" + key)
    }
}

extension SearchProviderError {
    var isServerError: Bool {
        if case .server(let status) = self {
            return (500...599).contains(status)
        }
        return false
    }
}
