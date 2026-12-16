import XCTest
@testable import NewsBar

final class ReaderAutoSearchRuntimeN1Tests: XCTestCase {
    /// Process-shared AppSettings keys touched by these fixtures. Snapshot and
    /// restore only these keys under TestIsolation; never touch real defaults.
    private static let isolationKeys = [
        "aiProvider",
        "aiModel",
        "aiModelManuallyEntered",
        "aiSearchEnabled",
        "aiSearchUseWeb",
        "aiSearchModel",
        "readerAutoSearchConsent",
        "readerAutoSearchConsentEpoch",
    ]

    private var savedDefaults: [String: Any] = [:]
    private var absentKeys: Set<String> = []

    override func setUp() {
        super.setUp()
        savedDefaults = [:]
        absentKeys = []
        for key in Self.isolationKeys {
            if let value = TestIsolation.defaults.object(forKey: key) {
                savedDefaults[key] = value
            } else {
                absentKeys.insert(key)
            }
            TestIsolation.defaults.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in absentKeys {
            TestIsolation.defaults.removeObject(forKey: key)
        }
        for (key, value) in savedDefaults {
            TestIsolation.defaults.set(value, forKey: key)
        }
        savedDefaults = [:]
        absentKeys = []
        super.tearDown()
    }

    @MainActor
    func testSummaryBlockReportsTheOrderedHostReasonWithoutReadingAKey() {
        let settings = AppSettings()
        settings.aiProvider = AIProvider.deepseek.rawValue
        settings.aiSearchModel = "n1-model"

        settings.aiSearchEnabled = false
        XCTAssertEqual(ReaderAutoSearchRuntime.summaryBlock(for: settings), .aiDisabled)

        settings.aiSearchEnabled = true
        settings.aiSearchUseWeb = false
        XCTAssertEqual(ReaderAutoSearchRuntime.summaryBlock(for: settings), .webSummaryDisabled)

        settings.aiSearchUseWeb = true
        settings.aiProvider = "custom:missing-provider"
        XCTAssertEqual(ReaderAutoSearchRuntime.summaryBlock(for: settings), .missingProvider)

        settings.aiProvider = AIProvider.deepseek.rawValue
        settings.aiSearchModel = ""
        settings.aiModel = ""
        XCTAssertEqual(ReaderAutoSearchRuntime.summaryBlock(for: settings), .missingModel)

        settings.aiModel = "n1-model"
        XCTAssertNil(ReaderAutoSearchRuntime.summaryBlock(for: settings))
    }

    @MainActor
    func testConfigurationIdentityTracksIntentModelAndProviderButNotSecretOrCatalogRevision() {
        let settings = AppSettings()
        settings.aiProvider = AIProvider.deepseek.rawValue
        settings.aiSearchModel = "identity-model"
        let base = ReaderAutoSearchRuntime.configurationIdentity(for: settings)
        XCTAssertEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), base)

        // Cached-key activation invalidates the catalog revision by design; it
        // is not an account or configuration change and the key value is never
        // part of the identity.
        settings.cachedAPIKey = "fictional-identity-key-a"
        XCTAssertEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), base)
        settings.cachedAPIKey = "fictional-identity-key-b"
        XCTAssertEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), base)

        settings.aiSearchModel = "identity-other"
        XCTAssertNotEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), base)
        settings.aiSearchModel = "identity-model"
        XCTAssertEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), base)

        // The revision is ObservationIgnored; callers compare it explicitly.
        settings.noteAICredentialIntent()
        XCTAssertNotEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), base)
        let afterIntent = ReaderAutoSearchRuntime.configurationIdentity(for: settings)

        settings.aiProvider = AIProvider.minimaxAPI.rawValue
        XCTAssertNotEqual(ReaderAutoSearchRuntime.configurationIdentity(for: settings), afterIntent)
    }

    @MainActor
    func testNoAIMakeServiceZeroesReadBudgetAndForwardsTheBlockReason() {
        let settings = AppSettings()
        settings.aiProvider = AIProvider.deepseek.rawValue
        settings.aiSearchEnabled = false
        settings.readerAutoSearchConsent = .granted

        let runtime = ReaderAutoSearchRuntime(settings: settings, isPrivateContext: false)
        XCTAssertEqual(runtime.summaryBlockReason, .aiDisabled)
        XCTAssertFalse(runtime.summaryPossible)

        let service = runtime.makeService(localResults: [])
        XCTAssertEqual(service.dependencies.summaryBlock, .aiDisabled)
        XCTAssertEqual(service.dependencies.model, "")
        XCTAssertEqual(service.limits.targetReadPages, 0)
        XCTAssertEqual(service.limits.maxReadDispatches, 0)
        XCTAssertEqual(service.limits.summaryReserve, 0)
        service.dependencies.invalidateRun()
    }
}

final class ReaderAutoSearchQuotaReservationN1Tests: XCTestCase {
    private func makeStore() throws -> (AIQuotaStore, URL) {
        let directory = try researchTestDirectory()
        let url = directory.appendingPathComponent("quota.json")
        return (AIQuotaStore(fileURL: url), directory)
    }

    func testPairReservationIsAtomicUnderCountCap() throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let oneLeft = AIQuotaPolicy(mode: .count, countCap: 1)
        XCTAssertNil(store.reserveTrackedPair(
            .aiSearch,
            policy: oneLeft,
            firstCostMicros: 10,
            secondCostMicros: 10
        ))
        let empty = store.snapshot()
        XCTAssertEqual(empty.count, 0)
        XCTAssertEqual(empty.costMicros, 0)
        XCTAssertEqual(empty.calls(.aiSearch), 0)

        let twoLeft = AIQuotaPolicy(mode: .count, countCap: 2)
        let pair = try XCTUnwrap(store.reserveTrackedPair(
            .aiSearch,
            policy: twoLeft,
            firstCostMicros: 10,
            secondCostMicros: 20
        ))
        let reserved = store.snapshot()
        XCTAssertEqual(reserved.count, 2)
        XCTAssertEqual(reserved.costMicros, 30)
        XCTAssertEqual(reserved.calls(.aiSearch), 2)

        XCTAssertTrue(store.settle(
            pair.0, actualCostMicros: 5, inputTokens: 2, outputTokens: 1, priced: true
        ))
        XCTAssertEqual(store.snapshot().count, 2)
        XCTAssertTrue(store.releaseUnused(pair.1))
        XCTAssertFalse(store.releaseUnused(pair.1))
        let settled = store.snapshot()
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.costMicros, 5)
        XCTAssertEqual(settled.calls(.aiSearch), 1)
    }

    func testPairReservationRespectsCostCapWithoutPartialCommit() throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let cap = AIQuotaPolicy(mode: .cost, costCapMicros: 100)
        XCTAssertNil(store.reserveTrackedPair(
            .aiSearch,
            policy: cap,
            firstCostMicros: 60,
            secondCostMicros: 40
        ))
        XCTAssertEqual(store.snapshot().count, 0)
        XCTAssertEqual(store.snapshot().costMicros, 0)

        let pair = try XCTUnwrap(store.reserveTrackedPair(
            .aiSearch,
            policy: cap,
            firstCostMicros: 60,
            secondCostMicros: 39
        ))
        XCTAssertEqual(store.snapshot().count, 2)
        XCTAssertEqual(store.snapshot().costMicros, 99)
        XCTAssertTrue(store.releaseUnused(pair.0))
        XCTAssertTrue(store.releaseUnused(pair.1))
        XCTAssertEqual(store.snapshot().count, 0)
        XCTAssertEqual(store.snapshot().costMicros, 0)
    }
}

private func n1StrictResponse(_ status: Int, url: URL) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: nil
    )!
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class ReaderAutoSearchStrictDispatchN1Tests: XCTestCase {
    private actor Counter {
        private(set) var transports = 0
        func recordTransport() { transports += 1 }
    }

    private func connection() -> ResolvedAIConnection {
        ResolvedAIConnection(
            baseURL: "https://api.example.com/v1/chat/completions",
            responseFormat: .openAI,
            authHeaderName: "Authorization",
            authHeaderPrefix: "Bearer ",
            apiVersion: nil,
            providerID: "test",
            thinkingStyle: .deepseekToggle
        )
    }

    private func makeStore(_ directory: URL) -> AIQuotaStore {
        AIQuotaStore(fileURL: directory.appendingPathComponent("quota.json"))
    }

    func testStrictAutomaticClientNeverRetriesARejectedThinkingField() async throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let reservations = try XCTUnwrap(store.reserveTrackedDispatches(
            .aiSearch, policy: .unlimited, reservedCostsMicros: [500]
        ))
        let pool = AIChatPreReservedQuotaPool(reservations: reservations, store: store)
        let counter = Counter()
        let client = HTTPAIChatClient(
            connection: connection(),
            apiKey: "fictional-key",
            model: "deepseek-v4",
            thinking: .off,
            quota: pool.makeQuota(),
            allowsHiddenRetry: false,
            transport: { request in
                await counter.recordTransport()
                return (Data(), n1StrictResponse(400, url: request.url!))
            }
        )
        do {
            _ = try await client.complete(
                AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")])
            )
            XCTFail("a 400 must not buy a hidden second dispatch")
        } catch let error as AIChatError {
            XCTAssertEqual(error, .server(400))
        }
        let transports = await counter.transports
        XCTAssertEqual(transports, 1)
        XCTAssertEqual(pool.dispatchedCount, 1)
        XCTAssertEqual(store.snapshot().count, 1)
    }

    func testStrictClientReleasesPreReservedSlotWhenDispatchAuthorizationFails() async throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let reservations = try XCTUnwrap(store.reserveTrackedDispatches(
            .aiSearch, policy: .unlimited, reservedCostsMicros: [500]
        ))
        let pool = AIChatPreReservedQuotaPool(reservations: reservations, store: store)
        let counter = Counter()
        let client = HTTPAIChatClient(
            connection: connection(),
            apiKey: "fictional-key",
            model: "deepseek-v4",
            quota: pool.makeQuota(),
            allowsHiddenRetry: false,
            authorizeBeforeDispatch: { throw AISearchError.configurationChanged },
            transport: { request in
                await counter.recordTransport()
                return (Data(), n1StrictResponse(200, url: request.url!))
            }
        )
        do {
            _ = try await client.complete(
                AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")])
            )
            XCTFail("a revoked dispatch must not reach the transport")
        } catch let error as AISearchError {
            XCTAssertEqual(error, .configurationChanged)
        }
        let transports = await counter.transports
        XCTAssertEqual(transports, 0)
        XCTAssertEqual(pool.dispatchedCount, 0)
        let snapshot = store.snapshot()
        XCTAssertEqual(snapshot.count, 0)
        XCTAssertEqual(snapshot.costMicros, 0)
    }

    @MainActor
    func testPreReservedToolPairDoesNotDoubleChargeAndReleasesUnusedSlot() async throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let pair = try XCTUnwrap(store.reserveTrackedPair(
            .aiSearch, policy: .unlimited, firstCostMicros: 200, secondCostMicros: 300
        ))
        let pool = AIChatPreReservedQuotaPool(reservations: [pair.0, pair.1], store: store)
        let payload = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#
        let client = HTTPAIChatClient(
            connection: connection(),
            apiKey: "fictional-key",
            model: "deepseek-v4",
            thinking: .providerDefault,
            quota: pool.makeQuota(),
            allowsHiddenRetry: false,
            transport: { request in
                (Data(payload.utf8), n1StrictResponse(200, url: request.url!))
            }
        )
        let run = ReaderAutoSearchStrictSummaryRun(
            client: client,
            pool: pool,
            price: nil,
            toolPathEnabled: true,
            reservedDispatches: 2
        )
        let first = try await run.complete(
            AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")])
        )
        XCTAssertEqual(first.text, "ok")
        XCTAssertEqual(store.snapshot().count, 2, "dispatch must consume the existing reservation only")
        XCTAssertEqual(run.dispatchCount, 1)
        XCTAssertEqual(run.releaseUnusedDispatches(), 1)
        let settled = store.snapshot()
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.costMicros, 200)
        XCTAssertEqual(settled.calls(.aiSearch), 1)
    }

    func testRedeemRunsOnceAtTheRealTransportBoundary() async throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let reservations = try XCTUnwrap(store.reserveTrackedDispatches(
            .aiSearch, policy: .unlimited, reservedCostsMicros: [500]
        ))
        let pool = AIChatPreReservedQuotaPool(reservations: reservations, store: store)
        let transportCounter = Counter()
        let redemptionCounter = LockedCounter()
        let payload = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#
        let client = HTTPAIChatClient(
            connection: connection(),
            apiKey: "fictional-key",
            model: "deepseek-v4",
            thinking: .providerDefault,
            quota: pool.makeQuota(),
            allowsHiddenRetry: false,
            transport: { request in
                await transportCounter.recordTransport()
                return (Data(payload.utf8), n1StrictResponse(200, url: request.url!))
            }
        )
        _ = try await client.complete(
            AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")]),
            redeem: { redemptionCounter.increment() }
        )
        let transports = await transportCounter.transports
        XCTAssertEqual(transports, 1)
        XCTAssertEqual(redemptionCounter.value, 1)
        XCTAssertEqual(pool.dispatchedCount, 1)
    }

    func testRedeemRefusalReleasesReservationBeforeTransport() async throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let reservations = try XCTUnwrap(store.reserveTrackedDispatches(
            .aiSearch, policy: .unlimited, reservedCostsMicros: [500]
        ))
        let pool = AIChatPreReservedQuotaPool(reservations: reservations, store: store)
        let transportCounter = Counter()
        let client = HTTPAIChatClient(
            connection: connection(),
            apiKey: "fictional-key",
            model: "deepseek-v4",
            thinking: .providerDefault,
            quota: pool.makeQuota(),
            allowsHiddenRetry: false,
            transport: { request in
                await transportCounter.recordTransport()
                return (Data(), n1StrictResponse(200, url: request.url!))
            }
        )
        do {
            _ = try await client.complete(
                AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")]),
                redeem: { throw AISearchError.configurationChanged }
            )
            XCTFail("a refused permit must not reach the transport")
        } catch let error as AISearchError {
            XCTAssertEqual(error, .configurationChanged)
        }
        let transports = await transportCounter.transports
        XCTAssertEqual(transports, 0)
        XCTAssertEqual(pool.dispatchedCount, 0)
        XCTAssertEqual(store.snapshot().count, 0)
        XCTAssertEqual(store.snapshot().costMicros, 0)
    }

    func testPoolRepricesBothSlotsAgainstActualInputAndOutputBeforeDispatch() throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let policy = AIQuotaPolicy(mode: .cost, costCapMicros: 1_000_000)
        let pair = try XCTUnwrap(store.reserveTrackedPair(
            .aiSearch,
            policy: policy,
            firstCostMicros: 10,
            secondCostMicros: 10
        ))
        let price = ModelPrice(
            provider: "fictional",
            modelPrefix: "fixture",
            inputPerMTok: 1,
            outputPerMTok: 2,
            cacheReadPerMTok: nil,
            cacheWritePerMTok: nil,
            currency: "CNY",
            updatedAt: "fixture"
        )
        let pool = AIChatPreReservedQuotaPool(
            reservations: [pair.0, pair.1],
            store: store,
            price: price,
            policy: policy
        )
        let quota = pool.makeQuota()
        let first = try XCTUnwrap(quota.reserve(
            AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")], maxTokens: 10),
            10
        ))
        let costAfterFirst = store.snapshot().costMicros
        XCTAssertGreaterThan(costAfterFirst, 20)

        let largeContent = String(repeating: "证据", count: 2_000)
        let second = try XCTUnwrap(quota.reserve(
            AIChatRequest(
                messages: [AIChatMessage(role: .user, content: largeContent)],
                maxTokens: 500
            ),
            500
        ))
        let costAfterSecond = store.snapshot().costMicros
        XCTAssertGreaterThan(costAfterSecond, costAfterFirst)
        XCTAssertEqual(store.snapshot().count, 2)
        XCTAssertTrue(store.releaseUnused(first))
        XCTAssertTrue(store.releaseUnused(second))
        XCTAssertEqual(store.snapshot().count, 0)
        XCTAssertEqual(store.snapshot().costMicros, 0)
    }

    @MainActor
    func testToolFollowUpIsRefusedWhenFirstTurnUsageIsUnknown() async throws {
        let directory = try researchTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let pair = try XCTUnwrap(store.reserveTrackedPair(
            .aiSearch, policy: .unlimited, firstCostMicros: 200, secondCostMicros: 300
        ))
        let pool = AIChatPreReservedQuotaPool(reservations: [pair.0, pair.1], store: store)
        let payload = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#
        let client = HTTPAIChatClient(
            connection: connection(),
            apiKey: "fictional-key",
            model: "deepseek-v4",
            thinking: .providerDefault,
            quota: pool.makeQuota(),
            allowsHiddenRetry: false,
            transport: { request in
                (Data(payload.utf8), n1StrictResponse(200, url: request.url!))
            }
        )
        let run = ReaderAutoSearchStrictSummaryRun(
            client: client,
            pool: pool,
            price: nil,
            toolPathEnabled: true,
            reservedDispatches: 2
        )
        let first = try await run.complete(
            AIChatRequest(messages: [AIChatMessage(role: .user, content: "hi")])
        )
        XCTAssertNil(first.usage)
        do {
            _ = try await run.completeToolFollowUp(
                AIChatRequest(messages: [AIChatMessage(role: .user, content: "tools")]),
                after: first
            )
            XCTFail("unknown cost must not authorize a tool follow-up dispatch")
        } catch let error as AISearchError {
            XCTAssertEqual(error, .quotaUnavailable)
        }
        XCTAssertEqual(run.dispatchCount, 1)
        XCTAssertEqual(run.remainingDispatches, 0)
        let settled = store.snapshot()
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.costMicros, 200)
    }
}
