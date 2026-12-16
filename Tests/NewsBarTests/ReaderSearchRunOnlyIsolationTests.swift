import XCTest
@testable import NewsBar

// Offline coverage for the N1 `.runOnly` cache-isolation and pre-dispatch
// barriers. No test here opens a socket, reads real settings or uses a key.

private final class RunOnlyLockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class RunOnlyLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    var current: Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: Value) {
        lock.lock()
        value = next
        lock.unlock()
    }

    func with<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class RunOnlyCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var epochCount = 0
    private var loadCount = 0
    private var saveCount = 0

    func bumpEpoch() {
        lock.lock()
        epochCount += 1
        lock.unlock()
    }

    func bumpLoad() {
        lock.lock()
        loadCount += 1
        lock.unlock()
    }

    func bumpSave() {
        lock.lock()
        saveCount += 1
        lock.unlock()
    }

    var snapshot: (epoch: Int, loads: Int, saves: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (epochCount, loadCount, saveCount)
    }
}

private final class RunOnlyScriptedProvider: SearchProvider, @unchecked Sendable {
    let id: SearchProviderID
    private let lock = NSLock()
    private var script: [Result<[SearchHit], SearchProviderError>]
    private var callCount = 0
    private let onCall: (@Sendable (Int) -> Void)?
    private let beforeSend: (@Sendable () -> Void)?

    init(
        id: SearchProviderID,
        script: [Result<[SearchHit], SearchProviderError>] = [],
        onCall: (@Sendable (Int) -> Void)? = nil,
        beforeSend: (@Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.script = script
        self.onCall = onCall
        self.beforeSend = beforeSend
    }

    private func nextScriptedCall() -> (Int, Result<[SearchHit], SearchProviderError>) {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        let next: Result<[SearchHit], SearchProviderError>
        if script.isEmpty {
            next = .success([])
        } else {
            next = script.removeFirst()
        }
        return (callCount, next)
    }

    func search(_ query: SearchQuery, key: String) async throws -> [SearchHit] {
        beforeSend?()
        // Simulate a real provider's actual transport boundary: quota and
        // ticket are only committed here, immediately before the request.
        if let permit = SearchDispatchContext.permit {
            try await permit.validateBeforeTransport()
        }
        let (call, next) = nextScriptedCall()
        onCall?(call)
        return try next.get()
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCount
    }
}

private final class CancelAfterDispatchProvider: SearchProvider, @unchecked Sendable {
    let id: SearchProviderID = .tavily

    func search(_ query: SearchQuery, key: String) async throws -> [SearchHit] {
        if let permit = SearchDispatchContext.permit {
            try await permit.validateBeforeTransport()
        }
        throw CancellationError()
    }
}

private func runOnlyHit(
    _ url: String,
    title: String = "fresh",
    provider: SearchProviderID = .tavily,
    inline: String? = nil
) -> SearchHit {
    SearchHit(
        url: url,
        title: title,
        snippet: "snippet",
        publishedAt: nil,
        inlineContent: inline,
        provider: provider,
        providerRank: 1
    )
}

private func runOnlyQuery(_ text: String = "缓存隔离 测试") -> SearchQuery {
    SearchQuery(text: text, recency: .week, language: "zh-CN", maxResults: 6)
}

private func runOnlyConfiguration() -> SearchRouterConfiguration {
    SearchRouterConfiguration(enabled: [.tavily], keys: [:])
}

private let runOnlyNow = Date(timeIntervalSince1970: 1_800_000_000)

private func runOnlyHTML(title: String) -> Data {
    let body = String(
        repeating: "这是用于严格读取测试的正文内容，长度足够超过门槛。",
        count: 20
    )
    return Data(
        "<html><head><title>\(title)</title></head><body><p>\(body)</p></body></html>".utf8
    )
}

private func runOnlyHTTPResponse(
    for request: URLRequest,
    status: Int = 200,
    headers: [String: String] = ["Content-Type": "text/html; charset=utf-8"]
) -> HTTPURLResponse {
    HTTPURLResponse(
        url: request.url!,
        statusCode: status,
        httpVersion: nil,
        headerFields: headers
    )!
}

final class ReaderSearchRunOnlyIsolationTests: XCTestCase {
    // MARK: - SearchRouter run-only isolation

    func testRunOnlyIgnoresPreloadedPersistentCacheAndNeverTouchesIt() async throws {
        let cache = ResearchCacheStore(directoryURL: try researchTestDirectory())
        let query = runOnlyQuery()
        let configuration = runOnlyConfiguration()

        let oldProvider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.success([runOnlyHit("https://www.reuters.com/old", title: "old")])]
        )
        let oldRouter = SearchRouter(
            providers: [oldProvider],
            cache: cache,
            now: { runOnlyNow }
        )
        let oldBatch = try await oldRouter.search(
            query,
            configuration: configuration,
            useCache: true
        )
        XCTAssertEqual(oldBatch.hits.map(\.title), ["old"])

        let cacheKey = SearchRouter.cacheKey(for: query, configuration: configuration)
        let preloaded = await cache.load(
            kind: .search,
            key: cacheKey,
            now: runOnlyNow,
            maxAge: nil
        )
        XCTAssertNotNil(preloaded, "precondition: old material exists under the same key")

        let counts = RunOnlyCounts()
        let countingCache = SearchPersistentCache(
            epoch: {
                counts.bumpEpoch()
                return await cache.writeEpoch()
            },
            load: { kind, key, at, maxAge in
                counts.bumpLoad()
                return await cache.load(kind: kind, key: key, now: at, maxAge: maxAge)
            },
            save: { payload, kind, key, at, epoch in
                counts.bumpSave()
                await cache.store(
                    payload,
                    kind: kind,
                    key: key,
                    now: at,
                    epoch: epoch
                )
            }
        )

        let firstTicket = SearchAttemptTicket(limit: 4)
        let usedBeforeSend = RunOnlyLockedValue<Int?>(nil)
        let freshProvider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [
                .success([runOnlyHit("https://www.reuters.com/fresh", title: "fresh")]),
                .success([runOnlyHit("https://www.reuters.com/never", title: "never")]),
            ],
            beforeSend: {
                if usedBeforeSend.current == nil {
                    usedBeforeSend.set(firstTicket.used)
                }
            }
        )
        let router = SearchRouter(
            providers: [freshProvider],
            persistentCache: countingCache,
            now: { runOnlyNow }
        )
        let scope = SearchRunScope(requiredEpoch: 11) { .granted(epoch: 11) }
        let first = try await router.search(
            query,
            configuration: configuration,
            maxAttempts: 2,
            maxProviderAttempts: 1,
            useCache: true,
            maxAge: 600,
            ticket: firstTicket,
            cachePolicy: .runOnly(scope)
        )

        XCTAssertEqual(first.hits.map(\.title), ["fresh"])
        XCTAssertEqual(first.attempts, 1)
        XCTAssertEqual(freshProvider.calls, 1)
        XCTAssertEqual(usedBeforeSend.current, 0)
        XCTAssertEqual(firstTicket.used, 1)
        XCTAssertEqual(counts.snapshot.epoch, 0)
        XCTAssertEqual(counts.snapshot.loads, 0)
        XCTAssertEqual(counts.snapshot.saves, 0)

        // Same session, same query: reuse only the run memory, no HTTP and no
        // persistent cache access.
        let secondTicket = SearchAttemptTicket(limit: 4)
        let second = try await router.search(
            query,
            configuration: configuration,
            maxAttempts: 2,
            maxProviderAttempts: 1,
            useCache: true,
            maxAge: 600,
            ticket: secondTicket,
            cachePolicy: .runOnly(scope)
        )
        XCTAssertEqual(second.hits.map(\.title), ["fresh"])
        XCTAssertEqual(second.attempts, 0)
        XCTAssertEqual(freshProvider.calls, 1)
        XCTAssertEqual(secondTicket.used, 0)
        XCTAssertEqual(counts.snapshot.epoch, 0)
        XCTAssertEqual(counts.snapshot.loads, 0)
        XCTAssertEqual(counts.snapshot.saves, 0)
    }

    func testRunOnlyDoesNotMergeAcrossSessionsAndSharesDailyQuota() async throws {
        let quota = SearchQuotaStore(fileURL: nil, now: { runOnlyNow })
        let provider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [
                .success([runOnlyHit("https://www.reuters.com/a")]),
                .success([runOnlyHit("https://www.reuters.com/b")]),
            ]
        )
        let router = SearchRouter(
            providers: [provider],
            cache: ResearchCacheStore(directoryURL: try researchTestDirectory()),
            now: { runOnlyNow },
            ledger: nil,
            quota: quota
        )
        let query = runOnlyQuery()
        let configuration = runOnlyConfiguration()

        for epoch in [21, 22] {
            let scope = SearchRunScope(requiredEpoch: epoch) { .granted(epoch: epoch) }
            let ticket = SearchAttemptTicket(
                limit: 6,
                trafficClass: .automaticSearch,
                automaticDailyLimit: 20
            )
            _ = try await router.search(
                query,
                configuration: configuration,
                ticket: ticket,
                cachePolicy: .runOnly(scope)
            )
            XCTAssertEqual(ticket.used, 1)
        }

        // Two tabs with the same question never coalesce, but they spend the
        // same automatic daily counter.
        XCTAssertEqual(provider.calls, 2)
        let usage = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(usage.usedToday, 2)
        let snapshot = await quota.snapshot(for: .tavily, keyed: false, at: runOnlyNow)
        XCTAssertEqual(snapshot.usedToday, 2)
    }

    func testRunOnlyKeepsProviderCooldownAcrossSessions() async throws {
        let provider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.failure(.rateLimited(retryAfter: nil))]
        )
        let router = SearchRouter(
            providers: [provider],
            cache: ResearchCacheStore(directoryURL: try researchTestDirectory()),
            now: { runOnlyNow }
        )
        let configuration = runOnlyConfiguration()

        let firstScope = SearchRunScope(requiredEpoch: 31) { .granted(epoch: 31) }
        do {
            _ = try await router.search(
                runOnlyQuery(),
                configuration: configuration,
                ticket: SearchAttemptTicket(limit: 6),
                cachePolicy: .runOnly(firstScope)
            )
            XCTFail("expected rate limit")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(error.failures.contains { $0.reason == .rateLimited })
        }

        let secondScope = SearchRunScope(requiredEpoch: 32) { .granted(epoch: 32) }
        let secondTicket = SearchAttemptTicket(limit: 6)
        do {
            _ = try await router.search(
                runOnlyQuery("另一个查询"),
                configuration: configuration,
                ticket: secondTicket,
                cachePolicy: .runOnly(secondScope)
            )
            XCTFail("expected cooling down")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(
                error.failures.contains {
                    if case .coolingDown = $0.reason { return true }
                    return false
                }
            )
        }
        XCTAssertEqual(provider.calls, 1)
        XCTAssertEqual(secondTicket.used, 0)
    }

    func testRunOnlyQuotaExhaustedExitsProviderWithoutTicketAndAllowsParallelMCPFailover() async throws {
        let quota = SearchQuotaStore(fileURL: nil, now: { runOnlyNow })
        await quota.exhaust(for: .tavily, keyed: false)
        let cache = ResearchCacheStore(directoryURL: try researchTestDirectory())

        // A single exhausted provider leaves immediately: no loop, no ticket,
        // no dispatch, no daily-counter consumption.
        let tavilyOnly = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.success([runOnlyHit("https://www.reuters.com/never")])]
        )
        let singleRouter = SearchRouter(
            providers: [tavilyOnly],
            cache: cache,
            now: { runOnlyNow },
            ledger: nil,
            quota: quota
        )
        let singleTicket = SearchAttemptTicket(
            limit: 6,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let singleScope = SearchRunScope(requiredEpoch: 97) { .granted(epoch: 97) }
        do {
            _ = try await singleRouter.search(
                runOnlyQuery("quota exhausted"),
                configuration: runOnlyConfiguration(),
                maxAttempts: 2,
                maxProviderAttempts: 1,
                ticket: singleTicket,
                cachePolicy: .runOnly(singleScope)
            )
            XCTFail("expected quota refusal")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(error.failures.contains { $0.reason == .quotaExhausted })
        }
        XCTAssertEqual(tavilyOnly.calls, 0)
        XCTAssertEqual(singleTicket.used, 0)
        let afterSingle = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(afterSingle.usedToday, 0)

        // With the explicitly enabled keyless Parallel MCP present, the
        // pre-dispatch refusal does not consume the one real provider slot.
        let tavily = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.success([runOnlyHit("https://www.reuters.com/never")])]
        )
        let mcp = RunOnlyScriptedProvider(
            id: .parallelMCP,
            script: [.success([runOnlyHit("https://mcp.example/result", provider: .parallelMCP)])]
        )
        let router = SearchRouter(
            providers: [tavily, mcp],
            cache: cache,
            now: { runOnlyNow },
            ledger: nil,
            quota: quota
        )
        let ticket = SearchAttemptTicket(
            limit: 6,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let scope = SearchRunScope(requiredEpoch: 98) { .granted(epoch: 98) }
        let batch = try await router.search(
            runOnlyQuery("quota fallback"),
            configuration: SearchRouterConfiguration(enabled: [.tavily, .parallelMCP], keys: [:]),
            maxAttempts: 2,
            maxProviderAttempts: 1,
            ticket: ticket,
            cachePolicy: .runOnly(scope)
        )
        XCTAssertEqual(batch.providers, [.parallelMCP])
        XCTAssertEqual(tavily.calls, 0)
        XCTAssertEqual(mcp.calls, 1)
        XCTAssertEqual(ticket.used, 1)
        let afterFallback = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(afterFallback.usedToday, 1)
    }

    func testRunOnlyChecksTicketOnRetryAndStopsOnMidwayRevocation() async throws {
        let cache = ResearchCacheStore(directoryURL: try researchTestDirectory())
        let configuration = runOnlyConfiguration()

        // Retry consumes a second ticket slot and dispatches twice.
        let retryProvider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [
                .failure(.server(503)),
                .success([runOnlyHit("https://www.reuters.com/retry")]),
            ]
        )
        let retryRouter = SearchRouter(
            providers: [retryProvider],
            cache: cache,
            now: { runOnlyNow }
        )
        let retryScope = SearchRunScope(requiredEpoch: 41) { .granted(epoch: 41) }
        let retryTicket = SearchAttemptTicket(limit: 2)
        let retried = try await retryRouter.search(
            runOnlyQuery("重试"),
            configuration: configuration,
            ticket: retryTicket,
            cachePolicy: .runOnly(retryScope)
        )
        XCTAssertEqual(retried.attempts, 2)
        XCTAssertEqual(retryProvider.calls, 2)
        XCTAssertEqual(retryTicket.used, 2)

        // One-slot ticket: the retry is not dispatched.
        let tightProvider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [
                .failure(.server(503)),
                .success([runOnlyHit("https://www.reuters.com/never")]),
            ]
        )
        let tightRouter = SearchRouter(
            providers: [tightProvider],
            cache: cache,
            now: { runOnlyNow }
        )
        let tightScope = SearchRunScope(requiredEpoch: 42) { .granted(epoch: 42) }
        let tightTicket = SearchAttemptTicket(limit: 1)
        do {
            _ = try await tightRouter.search(
                runOnlyQuery("票额"),
                configuration: configuration,
                ticket: tightTicket,
                cachePolicy: .runOnly(tightScope)
            )
            XCTFail("expected budget exhaustion")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(error.failures.contains { $0.reason == .budgetExhausted })
        }
        XCTAssertEqual(tightProvider.calls, 1)
        XCTAssertEqual(tightTicket.used, 1)

        // Revocation during the first response prevents a retry/acceptance,
        // but the request that was already sent stays charged.
        let auth = RunOnlyLockedValue(ReaderAutoSearchAuthorization.granted(epoch: 43))
        let scope = SearchRunScope(requiredEpoch: 43) { auth.current }
        let provider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [
                .failure(.server(503)),
                .success([runOnlyHit("https://www.reuters.com/late")]),
            ],
            onCall: { call in
                if call == 1 {
                    auth.set(.init(status: .notGranted, epoch: 44))
                }
            }
        )
        let router = SearchRouter(
            providers: [provider],
            cache: cache,
            now: { runOnlyNow }
        )
        let revokedTicket = SearchAttemptTicket(limit: 4)
        do {
            _ = try await router.search(
                runOnlyQuery("撤权"),
                configuration: configuration,
                ticket: revokedTicket,
                cachePolicy: .runOnly(scope)
            )
            XCTFail("expected revocation cancellation")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(provider.calls, 1)
        XCTAssertEqual(revokedTicket.used, 1)
        XCTAssertTrue(scope.isInvalidated)
    }

    func testRunOnlyDoesNotChargeBeforeRealDispatchForRevocationQuotaAndPersistenceFailure() async throws {
        let configuration = runOnlyConfiguration()
        let cache = ResearchCacheStore(directoryURL: try researchTestDirectory())

        // Authorization revoked after preparation but before transport commit:
        // provider transport is never entered and nothing is charged.
        let auth = RunOnlyLockedValue(ReaderAutoSearchAuthorization.granted(epoch: 45))
        let scope = SearchRunScope(requiredEpoch: 45) { auth.current }
        let quota = SearchQuotaStore(fileURL: nil, now: { runOnlyNow })
        let revokedTicket = SearchAttemptTicket(
            limit: 3,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let prepared = await scope.prepareDispatch(
            ticket: revokedTicket,
            quota: quota,
            provider: .tavily,
            keyed: false,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        guard case .ready(let revokedPermit) = prepared else {
            return XCTFail("expected a prepared permit")
        }
        XCTAssertEqual(revokedTicket.used, 0)
        auth.set(.init(status: .notGranted, epoch: 46))
        scope.invalidate()
        do {
            try await revokedPermit.validateBeforeTransport()
            XCTFail("revoked permit must not reach transport")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(revokedTicket.used, 0)
        var usage = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(usage.usedToday, 0)
        var snapshot = await quota.snapshot(for: .tavily, keyed: false, at: runOnlyNow)
        XCTAssertEqual(snapshot.usedToday, 0)

        // Automatic daily cap refusal: no ticket charge and no dispatch.
        let cappedTicket = SearchAttemptTicket(
            limit: 3,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 0
        )
        let cappedScope = SearchRunScope(requiredEpoch: 47) { .granted(epoch: 47) }
        let cappedProvider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.success([runOnlyHit("https://www.reuters.com/capped")])]
        )
        let cappedRouter = SearchRouter(
            providers: [cappedProvider],
            cache: cache,
            now: { runOnlyNow },
            ledger: nil,
            quota: quota
        )
        do {
            _ = try await cappedRouter.search(
                runOnlyQuery("额度拒绝"),
                configuration: configuration,
                ticket: cappedTicket,
                cachePolicy: .runOnly(cappedScope)
            )
            XCTFail("expected automatic daily cap")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(error.failures.contains { $0.reason == .automaticDailyCap })
            XCTAssertFalse(error.failures.contains { $0.reason == .automaticQuotaUnavailable })
        }
        XCTAssertEqual(cappedTicket.used, 0)
        XCTAssertEqual(cappedProvider.calls, 0)

        // Durable automatic quota write failure rolls back the tentative
        // ticket and counters; nothing is dispatched. PrivateFile tightens
        // its leaf directory back to 0700, so a 0500 leaf does not simulate a
        // failed write; inject the failure at the atomic rename boundary.
        let directory = try researchTestDirectory()
        let blockedFile = directory.appendingPathComponent("quota.json")
        PrivateFileFaults.failBeforeRename = true
        defer { PrivateFileFaults.reset() }
        let failingQuota = SearchQuotaStore(fileURL: blockedFile, now: { runOnlyNow })
        _ = await failingQuota.ledgerAvailability()
        let failingTicket = SearchAttemptTicket(
            limit: 3,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let failingScope = SearchRunScope(requiredEpoch: 48) { .granted(epoch: 48) }
        let failingProvider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.success([runOnlyHit("https://www.reuters.com/failing")])]
        )
        let failingRouter = SearchRouter(
            providers: [failingProvider],
            cache: cache,
            now: { runOnlyNow },
            ledger: nil,
            quota: failingQuota
        )
        do {
            _ = try await failingRouter.search(
                runOnlyQuery("持久化失败"),
                configuration: configuration,
                ticket: failingTicket,
                cachePolicy: .runOnly(failingScope)
            )
            XCTFail("expected persistence failure to fail closed")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(error.failures.contains { $0.reason == .automaticQuotaUnavailable })
            XCTAssertFalse(error.failures.contains { $0.reason == .automaticDailyCap })
        }
        XCTAssertEqual(failingTicket.used, 0)
        XCTAssertEqual(failingProvider.calls, 0)
        usage = await failingQuota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(usage.usedToday, 0)
        snapshot = await failingQuota.snapshot(for: .tavily, keyed: false, at: runOnlyNow)
        XCTAssertEqual(snapshot.usedToday, 0)
    }

    func testRunOnlyUnreadableQuotaLedgerReportsUnavailableWithoutDispatch() async throws {
        let directory = try researchTestDirectory()
        let corruptFile = directory.appendingPathComponent("corrupt-quota.json")
        try Data("{not-json".utf8).write(to: corruptFile)
        let quota = SearchQuotaStore(fileURL: corruptFile, now: { runOnlyNow })
        let availability = await quota.ledgerAvailability()
        XCTAssertEqual(availability, .corrupt)
        let cache = ResearchCacheStore(directoryURL: try researchTestDirectory())
        let provider = RunOnlyScriptedProvider(
            id: .tavily,
            script: [.success([runOnlyHit("https://www.reuters.com/never")])]
        )
        let router = SearchRouter(
            providers: [provider],
            cache: cache,
            now: { runOnlyNow },
            ledger: nil,
            quota: quota
        )
        let ticket = SearchAttemptTicket(
            limit: 3,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let scope = SearchRunScope(requiredEpoch: 49) { .granted(epoch: 49) }
        do {
            _ = try await router.search(
                runOnlyQuery("账本不可用"),
                configuration: runOnlyConfiguration(),
                ticket: ticket,
                cachePolicy: .runOnly(scope)
            )
            XCTFail("expected unverifiable quota to fail closed")
        } catch let error as SearchUnavailableError {
            XCTAssertTrue(error.failures.contains { $0.reason == .automaticQuotaUnavailable })
            XCTAssertFalse(error.failures.contains { $0.reason == .automaticDailyCap })
        }
        XCTAssertEqual(provider.calls, 0)
        XCTAssertEqual(ticket.used, 0)
        let usage = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(usage.usedToday, 0)
        let snapshot = await quota.snapshot(for: .tavily, keyed: false, at: runOnlyNow)
        XCTAssertEqual(snapshot.usedToday, 0)
    }

    func testRunOnlyCountsCancellationAfterActualDispatch() async throws {
        let quota = SearchQuotaStore(fileURL: nil, now: { runOnlyNow })
        let ticket = SearchAttemptTicket(
            limit: 2,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let scope = SearchRunScope(requiredEpoch: 52) { .granted(epoch: 52) }
        let provider = CancelAfterDispatchProvider()
        let router = SearchRouter(
            providers: [provider],
            cache: ResearchCacheStore(directoryURL: try researchTestDirectory()),
            now: { runOnlyNow },
            ledger: nil,
            quota: quota
        )
        do {
            _ = try await router.search(
                runOnlyQuery("发出后取消"),
                configuration: runOnlyConfiguration(),
                ticket: ticket,
                cachePolicy: .runOnly(scope)
            )
            XCTFail("expected cancellation after dispatch")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(ticket.used, 1)
        let usage = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(usage.usedToday, 1)
        let snapshot = await quota.snapshot(for: .tavily, keyed: false, at: runOnlyNow)
        XCTAssertEqual(snapshot.usedToday, 1)
    }

    func testRunOnlyProviderRequestDisablesSystemResponseCache() async throws {
        let captured = RunOnlyLockedValue<[URLRequest]>([])
        let body = Data(
            #"{"results":[{"title":"Fresh","url":"https://www.reuters.com/fresh","content":"snippet","published_date":"2026-12-14"}]}"#.utf8
        )
        let provider = TavilySearchProvider(transport: { request in
            captured.with { $0.append(request) }
            return (
                body,
                runOnlyHTTPResponse(
                    for: request,
                    headers: ["Content-Type": "application/json"]
                )
            )
        })
        let scope = SearchRunScope(requiredEpoch: 51) { .granted(epoch: 51) }
        let router = SearchRouter(
            providers: [provider],
            cache: ResearchCacheStore(directoryURL: try researchTestDirectory()),
            now: { runOnlyNow }
        )
        let batch = try await router.search(
            runOnlyQuery("no cache"),
            configuration: runOnlyConfiguration(),
            ticket: SearchAttemptTicket(limit: 2),
            cachePolicy: .runOnly(scope)
        )

        XCTAssertEqual(batch.hits.first?.title, "Fresh")
        let request = try XCTUnwrap(captured.current.first)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testRunOnlyPermitDeadlineRejectsBeforeTicketAndQuotaCommit() async throws {
        let quota = SearchQuotaStore(fileURL: nil, now: { runOnlyNow })
        let ticket = SearchAttemptTicket(
            limit: 3,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20
        )
        let scope = SearchRunScope(requiredEpoch: 99) { .granted(epoch: 99) }
        let expired = runOnlyNow.addingTimeInterval(-1)
        let outcome = await scope.prepareDispatch(
            ticket: ticket,
            quota: quota,
            provider: .tavily,
            keyed: false,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 20,
            deadline: expired,
            now: { runOnlyNow }
        )
        guard case .ready(let permit) = outcome else {
            return XCTFail("preparing a permit is still zero-cost even if it expires")
        }
        do {
            try await permit.validateBeforeTransport()
            XCTFail("an expired automatic permit must not commit or send")
        } catch let error as SearchRunDispatchError {
            XCTAssertEqual(error, .sourceTimeout)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(ticket.used, 0)
        let usage = await quota.automaticSearchUsage(limit: 20)
        XCTAssertEqual(usage.usedToday, 0)
        let snapshot = await quota.snapshot(for: .tavily, keyed: false, at: runOnlyNow)
        XCTAssertEqual(snapshot.usedToday, 0)
    }

    // MARK: - StrictFetcher run-only isolation

    func testStrictFetcherRunOnlyIgnoresSharedCacheAndReusesOnlyWithinRun() async throws {
        let scope = SearchRunScope(requiredEpoch: 61) { .granted(epoch: 61) }
        let hit = runOnlyHit("https://www.example.com/fresh")
        let sharedLookups = RunOnlyLockedCounter()
        let transportCalls = RunOnlyLockedCounter()
        let captured = RunOnlyLockedValue<[URLRequest]>([])

        let oldDocument = ResearchDocument(
            url: hit.url,
            title: "old-shared",
            text: String(repeating: "旧共享缓存正文。", count: 40),
            fetchedAt: runOnlyNow,
            source: .firecrawl
        )
        let sharedCache: ReaderAutoSearchStrictFetcher.CacheLookup = { _ in
            sharedLookups.increment()
            return oldDocument
        }
        let transport: ReaderAutoSearchStrictFetcher.Transport = { request in
            transportCalls.increment()
            captured.with { $0.append(request) }
            return (runOnlyHTML(title: "Fresh Page"), runOnlyHTTPResponse(for: request))
        }
        let fetcher = ReaderAutoSearchStrictFetcher(
            cache: sharedCache,
            resolver: { _ in ["93.184.216.34"] },
            transport: transport,
            now: { runOnlyNow },
            runScope: scope
        )

        let before = await fetcher.prefetch(hit)
        XCTAssertNil(before)
        XCTAssertEqual(sharedLookups.current, 0)

        let first = try await fetcher.read(hit)
        guard case .document(let firstDocument) = first else {
            XCTFail("expected a fetched document")
            return
        }
        XCTAssertEqual(firstDocument.title, "Fresh Page")
        XCTAssertEqual(transportCalls.current, 1)
        XCTAssertEqual(sharedLookups.current, 0)
        let request = try XCTUnwrap(captured.current.first)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)

        let second = try await fetcher.read(hit)
        guard case .document(let secondDocument) = second else {
            XCTFail("expected run-memory reuse")
            return
        }
        XCTAssertEqual(secondDocument.title, "Fresh Page")
        XCTAssertEqual(transportCalls.current, 1)
        XCTAssertEqual(sharedLookups.current, 0)
        let cachedPrefetch = await fetcher.prefetch(hit)
        guard case .document(let prefetched) = cachedPrefetch else {
            XCTFail("expected run-memory prefetch")
            return
        }
        XCTAssertEqual(prefetched.title, "Fresh Page")

        // A second tab/run with the same URL must not reuse the first run's
        // memory or the preloaded shared cache.
        let otherScope = SearchRunScope(requiredEpoch: 62) { .granted(epoch: 62) }
        let otherFetcher = ReaderAutoSearchStrictFetcher(
            cache: sharedCache,
            resolver: { _ in ["93.184.216.34"] },
            transport: transport,
            now: { runOnlyNow },
            runScope: otherScope
        )
        let other = try await otherFetcher.read(hit)
        guard case .document(let otherDocument) = other else {
            XCTFail("expected an independent fetch")
            return
        }
        XCTAssertEqual(otherDocument.title, "Fresh Page")
        XCTAssertEqual(transportCalls.current, 2)
        XCTAssertEqual(sharedLookups.current, 0)
    }

    func testStrictFetcherRunOnlyRevocationRejectsLateResponseAndBlocksFurtherReads() async throws {
        let auth = RunOnlyLockedValue(ReaderAutoSearchAuthorization.granted(epoch: 71))
        let scope = SearchRunScope(requiredEpoch: 71) { auth.current }
        let transportCalls = RunOnlyLockedCounter()
        let fetcher = ReaderAutoSearchStrictFetcher.runOnly(
            scope,
            resolver: { _ in ["93.184.216.34"] },
            transport: { request in
                transportCalls.increment()
                auth.set(.init(status: .notGranted, epoch: 72))
                return (runOnlyHTML(title: "Late Page"), runOnlyHTTPResponse(for: request))
            },
            now: { runOnlyNow }
        )
        let hit = runOnlyHit("https://www.example.com/late")

        do {
            _ = try await fetcher.read(hit)
            XCTFail("expected revocation cancellation")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(transportCalls.current, 1)
        XCTAssertTrue(scope.isInvalidated)
        XCTAssertNil(scope.cachedDocument(canonicalURL: hit.canonicalURL))

        do {
            _ = try await fetcher.read(hit)
            XCTFail("an invalidated scope must not dispatch again")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(transportCalls.current, 1)
        let prefetched = await fetcher.prefetch(hit)
        XCTAssertNil(prefetched)
    }

    func testStrictFetcherRunOnlyExplicitInvalidationClearsRunMemory() async throws {
        let auth = RunOnlyLockedValue(ReaderAutoSearchAuthorization.granted(epoch: 73))
        let scope = SearchRunScope(requiredEpoch: 73) { auth.current }
        let inline = String(repeating: "本次内联正文内容。", count: 80)
        let hit = runOnlyHit("https://www.example.com/inline", inline: inline)
        let fetcher = ReaderAutoSearchStrictFetcher.runOnly(
            scope,
            resolver: { _ in ["93.184.216.34"] },
            transport: { _ in
                XCTFail("inline prefetch must not open HTTP")
                throw CancellationError()
            },
            now: { runOnlyNow }
        )

        let prefetched = await fetcher.prefetch(hit)
        guard case .document(let document) = prefetched else {
            XCTFail("expected inline document")
            return
        }
        XCTAssertEqual(document.source, .inline)
        XCTAssertNotNil(scope.cachedDocument(canonicalURL: hit.canonicalURL))

        scope.invalidate()
        XCTAssertNil(scope.cachedDocument(canonicalURL: hit.canonicalURL))
        let afterInvalidation = await fetcher.prefetch(hit)
        XCTAssertNil(afterInvalidation)
        do {
            _ = try await fetcher.read(hit)
            XCTFail("invalidated run scope must not return cached material")
        } catch is CancellationError {
            // expected
        }
    }

    func testStrictFetcherRunOnlyFormalPageReadsStillCountLogicalDispatches() async throws {
        let scope = SearchRunScope(requiredEpoch: 81) { .granted(epoch: 81) }
        let transportCalls = RunOnlyLockedCounter()
        let fetcher = ReaderAutoSearchStrictFetcher.runOnly(
            scope,
            resolver: { _ in ["93.184.216.34"] },
            transport: { request in
                transportCalls.increment()
                return (runOnlyHTML(title: "Counted Page"), runOnlyHTTPResponse(for: request))
            },
            now: { runOnlyNow }
        )
        let cachedHit = runOnlyHit("https://www.example.com/counted-a")
        let freshHit = runOnlyHit("https://www.example.com/counted-b")

        // Fill this run's in-memory page cache through the same fetcher.
        let prefill = try await fetcher.read(cachedHit)
        guard case .document = prefill else {
            return XCTFail("expected prefill document")
        }
        XCTAssertEqual(transportCalls.current, 1)

        // Two distinct URLs in one formal batch share one ledger: the cached
        // URL still counts as a logical dispatch, but adds no HTTP request.
        let ledger = ReaderAutoSearchReadLedger(
            limits: .standard,
            deadline: runOnlyNow.addingTimeInterval(15),
            now: { runOnlyNow },
            isAllowed: { true }
        )
        let result = await ReaderAutoSearchPageReader.read(
            candidates: [cachedHit, freshHit],
            read: fetcher.readHandler,
            ledger: ledger,
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(result.dispatches, 2)
        XCTAssertEqual(result.successes, 2)
        XCTAssertEqual(result.pages.count, 2)
        XCTAssertEqual(transportCalls.current, 2)
        let stats = await ledger.stats()
        XCTAssertEqual(stats.dispatches, 2)

        // The same URL is never dispatched a second time on the shared ledger.
        let duplicate = await ledger.readCandidate(
            freshHit,
            read: fetcher.readHandler
        )
        XCTAssertEqual(duplicate, .denied(.candidateUnavailable))
        XCTAssertEqual(transportCalls.current, 2)

        // A repeated URL inside one batch also spends only one logical
        // dispatch and one HTTP request.
        let duplicateHit = runOnlyHit("https://www.example.com/counted-c")
        var limits = ReaderAutoSearchLimits.standard
        limits.readConcurrency = 1
        let duplicateLedger = ReaderAutoSearchReadLedger(
            limits: limits,
            deadline: runOnlyNow.addingTimeInterval(15),
            now: { runOnlyNow },
            isAllowed: { true }
        )
        let duplicateBatch = await duplicateLedger.readBatch(
            candidates: [duplicateHit, duplicateHit],
            read: fetcher.readHandler,
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(duplicateBatch.dispatches, 1)
        XCTAssertEqual(duplicateBatch.successes, 1)
        XCTAssertEqual(transportCalls.current, 3)
    }

    // MARK: - SearchRunScope contract

    func testRunScopeConsumesTicketAtomicallyAndInvalidatesPermitsAndMemory() async throws {
        let auth = RunOnlyLockedValue(ReaderAutoSearchAuthorization.granted(epoch: 91))
        let scope = SearchRunScope(requiredEpoch: 91) { auth.current }
        let ticket = SearchAttemptTicket(limit: 2)

        let first = await scope.prepareDispatch(ticket: ticket)
        guard case .ready(let permit) = first else {
            XCTFail("expected a ready dispatch")
            return
        }
        // Preparation alone must never charge before the actual send.
        XCTAssertEqual(ticket.used, 0)
        try await permit.validateBeforeTransport()
        XCTAssertEqual(ticket.used, 1)
        do {
            try await permit.validateBeforeTransport()
            XCTFail("a permit is valid for one transport send only")
        } catch is CancellationError {
            // expected
        }

        let generation = scope.generation
        let document = ResearchDocument(
            url: "https://www.example.com/a",
            title: "a",
            text: "text",
            fetchedAt: runOnlyNow,
            source: .direct
        )
        XCTAssertTrue(
            scope.storeDocument(
                document,
                canonicalURL: "https://www.example.com/a",
                generation: generation
            )
        )
        XCTAssertTrue(
            scope.storeSearchResult(
                Data("payload".utf8),
                for: "key",
                generation: generation
            )
        )

        scope.invalidate()
        XCTAssertNil(scope.cachedDocument(canonicalURL: "https://www.example.com/a"))
        XCTAssertNil(scope.cachedSearchResult(for: "key"))
        XCTAssertFalse(
            scope.storeDocument(
                document,
                canonicalURL: "https://www.example.com/a",
                generation: generation
            )
        )
        XCTAssertFalse(
            scope.storeSearchResult(
                Data("late".utf8),
                for: "key",
                generation: generation
            )
        )

        let afterInvalidation = await scope.prepareDispatch(ticket: ticket)
        guard case .unauthorized = afterInvalidation else {
            XCTFail("expected unauthorized")
            return
        }
        XCTAssertEqual(ticket.used, 1)

        // An epoch change invalidates the frozen scope before spending a ticket.
        let changed = RunOnlyLockedValue(ReaderAutoSearchAuthorization.granted(epoch: 92))
        let frozen = SearchRunScope(requiredEpoch: 91) { changed.current }
        let freshTicket = SearchAttemptTicket(limit: 2)
        let outcome = await frozen.prepareDispatch(ticket: freshTicket)
        guard case .unauthorized = outcome else {
            XCTFail("expected epoch mismatch to fail closed")
            return
        }
        XCTAssertEqual(freshTicket.used, 0)
        XCTAssertTrue(frozen.isInvalidated)
    }
}
