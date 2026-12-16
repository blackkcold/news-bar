import XCTest
@testable import NewsBar

// MARK: - Fixtures

private let raRecoveryQuote = "iPhone 17 在中国市场首周销量达到一百二十万台，同比增长百分之十八，渠道扩张和换机需求推动了这一增长。"
/// Long enough to pass the readability heuristic (>= 400 characters). The
/// recovery tests are about retry and diagnostics, not about the evidence
/// threshold; a short fixture silently produced `noEvidence`.
private let raRecoveryBody = raRecoveryQuote + String(repeating: " 补充说明。", count: 120)

private func raRecoverySummaryJSON(index: Int = 1) -> String {
    """
    {"points":[{"text":"iPhone 17 首周销量同比增长 18%，渠道扩张与换机需求推动增长。","evidence":[{"index":\(index),"quote":"\(raRecoveryQuote)"}]}],"conflicts":[]}
    """
}

private func raRecoverySource(
    index: Int = 1,
    domain: String = "recovery.example",
    text: String? = nil
) -> AISearchSource {
    let body = text ?? (raRecoveryBody)
    return AISearchSource(
        index: index,
        url: "https://\(domain)/story/\(index)",
        title: "iPhone 17 销量",
        text: body
    )
}

private func raRecoveryIntent(_ question: String) -> ReaderAutoSearchIntent {
    ReaderAutoSearchIntent(
        query: question,
        route: .web,
        localOnlyReason: nil,
        recency: .month,
        isEncyclopedic: false,
        hasStrictTimeWindow: false,
        isComparison: false,
        models: [],
        comparisonSides: [],
        kind: .event
    )
}

private func raRecoverySnapshot(
    question: String = "iPhone 17 销量",
    sources: [AISearchSource],
    epoch: Int = 1
) -> ReaderAutoSearchEvidenceSnapshot {    ReaderAutoSearchEvidenceSnapshot(
        question: question,
        intent: raRecoveryIntent(question),
        sources: sources,
        candidateCount: sources.count,
        readCount: sources.count,
        authorizationEpoch: epoch,
        createdAt: Date(timeIntervalSince1970: 2_000_000_000),
        model: "test-model",
        thinking: .medium
    )
}

private final class RARecoveryLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func with<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value {
        with { $0 }
    }
}

private final class RARecoveryFakeClient: AIChatClienting, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [Result<AIChatResponse, Error>]
    private var calls = 0

    init(_ responses: [Result<AIChatResponse, Error>]) {
        self.responses = responses
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func complete(_ request: AIChatRequest) async throws -> AIChatResponse {
        let result: Result<AIChatResponse, Error> = lock.withLock {
            calls += 1
            if responses.count > 1 { return responses.removeFirst() }
            return responses.first ?? .failure(AIChatError.emptyResponse)
        }
        return try result.get()
    }
}

private func raRecoveryDependencies(
    summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse,
    prefetch: @escaping @Sendable (SearchHit) async -> PageReadOutcome? = { _ in nil },
    authorization: @escaping @Sendable () async -> ReaderAutoSearchAuthorization = {
        .granted(epoch: 1)
    },
    network: @escaping @Sendable () async -> Bool = { true },
    search: @escaping ReaderAutoSearchAggregator.SearchHandler = { _, _, ticket in
        _ = ticket.consume()
        return SearchBatch(
            hits: [
                SearchHit(
                    url: "https://recovery.example/story/1",
                    title: "iPhone 17 销量",
                    snippet: "iPhone 17 销量 数据",
                    provider: .tavily,
                    providerRank: 1
                ),
            ],
            providers: [.tavily],
            attempts: 1,
            failovers: 0,
            fetchedAt: Date()
        )
    },
    read: @escaping ReaderAutoSearchPageReader.ReadHandler = { hit in
        .document(ResearchDocument(
            url: hit.url,
            title: hit.title,
            text: raRecoveryBody,
            source: .direct
        ))
    }
) -> ReaderAutoSearchDependencies {
    ReaderAutoSearchDependencies(
        authorize: authorization,
        networkAvailable: network,
        localSearch: { _ in [] },
        search: search,
        read: read,
        prefetch: prefetch,
        summarize: summarize,
        canDispatchSummary: { true },
        searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
        language: .zh,
        model: "test-model",
        thinking: .medium,
        now: { Date() }
    )
}

// MARK: - Cold-key identity

@MainActor
final class ReaderAutoSearchRuntimeBindingTests: XCTestCase {
    private lazy var network = ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
    private lazy var authorizationCenter = ReaderAutoSearchAuthorizationCenter(networkSource: network)

    private func settingsWithKeyMissing() -> AppSettings {
        let settings = AppSettings()
        settings.aiProvider = "deepseek"
        settings.aiModel = "test-model"
        settings.aiSearchModel = "test-model"
        settings.aiSearchEnabled = true
        settings.aiSearchUseWeb = true
        settings.readerAutoSearchConsent = .granted
        settings.cachedAPIKey = nil
        return settings
    }

    private func coldResolver(_ settings: AppSettings) -> ReaderAutoSearchKeyResolver {
        { expected in
            if let cached = settings.usableCachedAPIKey, !cached.isEmpty {
                return ProviderBoundKey(key: cached, context: settings.aiKeyContext)
            }
            // Same shape as the production cold path: read a (fictional) key,
            // activate it, then return the context that activation produced.
            guard settings.activateAPIKey(
                "fictional-cold-key",
                providerID: expected.providerID,
                revision: expected.revision
            ) else {
                throw AISearchError.configurationChanged
            }
            return ProviderBoundKey(key: "fictional-cold-key", context: settings.aiKeyContext)
        }
    }

    func testRuntimeAndServiceUseTheSamePathAndInvalidateOldAuthorizationOnReconnect() async {
        let settings = settingsWithKeyMissing()
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: false,
            authorizationCenter: authorizationCenter
        )
        let service = runtime.makeService(localResults: [])
        defer { service.dependencies.invalidateRun() }
        let initial = runtime.authorization()
        XCTAssertTrue(initial.isGranted)

        network.setOnline(false)
        let availableWhileOffline = await service.dependencies.networkAvailable()
        let denied = await service.dependencies.authorize()
        XCTAssertFalse(availableWhileOffline)
        XCTAssertFalse(denied.isGranted)
        XCTAssertEqual(denied.epoch, initial.epoch + 1)

        network.setOnline(true)
        let online = await service.dependencies.networkAvailable()
        let restored = await service.dependencies.authorize()
        XCTAssertTrue(online)
        XCTAssertTrue(restored.isGranted)
        XCTAssertEqual(restored.epoch, initial.epoch + 2)
        XCTAssertEqual(restored, runtime.authorization())
    }

    func testColdActivationAllowsFirstAndSecondSummaryInTheSameSession() async throws {
        let settings = settingsWithKeyMissing()
        let client = RARecoveryFakeClient([
            .success(AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)),
            .success(AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)),
        ])
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: false,
            authorizationCenter: authorizationCenter,
            resolveKey: coldResolver(settings),
            makeSummaryClient: { _, _, _ in client }
        )
        let request = AIChatRequest(messages: [AIChatMessage(role: .user, content: "test")])

        _ = try await runtime.summarize(request)
        XCTAssertEqual(client.callCount, 1, "the first cold-key summary must dispatch")

        _ = try await runtime.summarize(request)
        XCTAssertEqual(client.callCount, 2, "the activated context must stay valid for the session")
    }

    func testModelChangeStopsTheSession() async throws {
        let settings = settingsWithKeyMissing()
        let client = RARecoveryFakeClient([
            .success(AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)),
        ])
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: false,
            authorizationCenter: authorizationCenter,
            resolveKey: coldResolver(settings),
            makeSummaryClient: { _, _, _ in client }
        )
        let request = AIChatRequest(messages: [AIChatMessage(role: .user, content: "test")])
        _ = try await runtime.summarize(request)

        settings.aiSearchModel = "another-model"
        do {
            _ = try await runtime.summarize(request)
            XCTFail("a model change must stop the summary")
        } catch {
            XCTAssertEqual(error as? AISearchError, .configurationChanged)
        }
        XCTAssertEqual(client.callCount, 1)
    }

    func testCredentialRotationStopsTheSession() async throws {
        let settings = settingsWithKeyMissing()
        let client = RARecoveryFakeClient([
            .success(AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)),
        ])
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: false,
            authorizationCenter: authorizationCenter,
            resolveKey: coldResolver(settings),
            makeSummaryClient: { _, _, _ in client }
        )
        let request = AIChatRequest(messages: [AIChatMessage(role: .user, content: "test")])
        _ = try await runtime.summarize(request)

        settings.cachedAPIKey = "fictional-rotated-key"
        do {
            _ = try await runtime.summarize(request)
            XCTFail("a rotated credential must stop the summary")
        } catch {
            XCTAssertEqual(error as? AISearchError, .configurationChanged)
        }
        XCTAssertEqual(client.callCount, 1)
    }

    func testRevokedConsentDuringKeyReadDispatchesNothing() async {
        let settings = settingsWithKeyMissing()
        let client = RARecoveryFakeClient([
            .success(AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)),
        ])
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: false,
            authorizationCenter: authorizationCenter,
            resolveKey: { expected in
                settings.readerAutoSearchConsent = .off
                return ProviderBoundKey(key: "fictional-cold-key", context: expected)
            },
            makeSummaryClient: { _, _, _ in client }
        )
        let request = AIChatRequest(messages: [AIChatMessage(role: .user, content: "test")])
        do {
            _ = try await runtime.summarize(request)
            XCTFail("revoked consent must stop the summary")
        } catch {
            XCTAssertEqual(error as? AISearchError, .configurationChanged)
        }
        XCTAssertEqual(client.callCount, 0)
    }

    func testProviderChangeDuringKeyReadStopsTheSession() async {
        let settings = settingsWithKeyMissing()
        let client = RARecoveryFakeClient([
            .success(AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)),
        ])
        let runtime = ReaderAutoSearchRuntime(
            settings: settings,
            isPrivateContext: false,
            authorizationCenter: authorizationCenter,
            resolveKey: { _ in
                settings.aiProvider = "ollamaCloud"
                return ProviderBoundKey(key: "fictional-late-key", context: settings.aiKeyContext)
            },
            makeSummaryClient: { _, _, _ in client }
        )
        let request = AIChatRequest(messages: [AIChatMessage(role: .user, content: "test")])
        do {
            _ = try await runtime.summarize(request)
            XCTFail("a provider change during the await must stop the summary")
        } catch {
            XCTAssertEqual(error as? AISearchError, .configurationChanged)
        }
        XCTAssertEqual(client.callCount, 0)
    }
}

// MARK: - Format recovery

final class ReaderAutoSearchSummaryFormatRecoveryTests: XCTestCase {
    func testParseToleratesFenceAndProseWrappers() {
        let wrapped = """
        Here is the JSON you asked for:
        ```json
        {"points":[],"conflicts":[]}
        ```
        Thanks.
        """
        XCTAssertNotNil(ReaderAutoSearchSummaryBuilder.parse(wrapped))
    }

    func testParseRepairsOneTrailingComma() {
        let json = #"{"points":[],"conflicts":[],}"#
        XCTAssertNotNil(ReaderAutoSearchSummaryBuilder.parse(json))
    }

    func testParseDoesNotTouchCommasInsideStrings() {
        let json = #"{"points":[{"text":"a,} b","evidence":[]}],"conflicts":[]}"#
        XCTAssertNotNil(ReaderAutoSearchSummaryBuilder.parse(json))
    }
}

// MARK: - Evidence-only retry

@MainActor
final class ReaderAutoSearchSummaryRetryTests: XCTestCase {
    private func runInitial(
        summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse,
        searchCalls: RARecoveryLocked<Int>? = nil,
        readCalls: RARecoveryLocked<Int>? = nil
    ) async -> [ReaderAutoSearchEvent] {
        let search: ReaderAutoSearchAggregator.SearchHandler = { _, _, ticket in
            searchCalls?.with { $0 += 1 }
            _ = ticket.consume()
            return SearchBatch(
                hits: [
                    SearchHit(
                        url: "https://recovery.example/story/1",
                        title: "iPhone 17 销量",
                        snippet: "iPhone 17 销量 数据",
                        provider: .tavily,
                        providerRank: 1
                    ),
                ],
                providers: [.tavily],
                attempts: 1,
                failovers: 0,
                fetchedAt: Date()
            )
        }
        let read: ReaderAutoSearchPageReader.ReadHandler = { hit in
            readCalls?.with { $0 += 1 }
            return .document(ResearchDocument(
                url: hit.url,
                title: hit.title,
                text: raRecoveryBody,
                source: .direct
            ))
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(
                summarize: summarize,
                search: search,
                read: read
            )
        )
        var events: [ReaderAutoSearchEvent] = []
        for await event in service.run(query: "iPhone 17 销量") {
            events.append(event)
        }
        return events
    }

    private func snapshot(in events: [ReaderAutoSearchEvent]) -> ReaderAutoSearchEvidenceSnapshot? {
        events.compactMap { event in
            if case .summaryEvidence(let snapshot) = event { return snapshot }
            return nil
        }.last
    }

    func testTransportFailureIsStructuredAndRetryReusesTheSnapshotWithoutSearchOrRead() async {
        let searchCalls = RARecoveryLocked(0)
        let readCalls = RARecoveryLocked(0)
        let failing = RARecoveryLocked(true)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            if failing.current {
                throw AIChatError.timeout
            }
            return AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)
        }
        let events = await runInitial(
            summarize: summarize,
            searchCalls: searchCalls,
            readCalls: readCalls
        )

        guard let completion = events.compactMap({ event -> ReaderAutoSearchCompletion? in
            if case .ended(.completed(let completion)) = event { return completion }
            return nil
        }).last else {
            return XCTFail("initial run must complete")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .timeout)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryFailure?.code, "timeout")
        XCTAssertGreaterThanOrEqual(completion.diagnostics.timings.searchMilliseconds, 0)
        XCTAssertGreaterThanOrEqual(completion.diagnostics.timings.summaryMilliseconds, 0)

        guard let snapshot = snapshot(in: events) else {
            return XCTFail("adopted evidence must be emitted")
        }
        XCTAssertEqual(snapshot.sources.map(\.index), [1])
        XCTAssertEqual(
            snapshot.excerpt(for: 1),
            String((raRecoveryBody).prefix(280))
        )

        failing.with { $0 = false }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(snapshot: snapshot)

        XCTAssertNotNil(retry.summary)
        XCTAssertNil(retry.failure)
        XCTAssertEqual(retry.dispatches, 1)
        XCTAssertFalse(retry.authorizationLost)
        XCTAssertEqual(searchCalls.current, 2, "initial expansion ran twice; retry must not search again")
        XCTAssertEqual(readCalls.current, 1, "retry must not fetch a page again")
    }

    func testRetryIsRefusedAfterAuthorizationEpochChanges() async {
        let calls = RARecoveryLocked(0)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            calls.with { $0 += 1 }
            return AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)
        }
        let events = await runInitial(summarize: { _ in throw AIChatError.timeout })
        guard let snapshot = snapshot(in: events) else {
            return XCTFail("adopted evidence must be emitted")
        }

        let revoked = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(
                summarize: summarize,
                authorization: { .granted(epoch: 2) }
            )
        )
        let retry = await revoked.retrySummary(snapshot: snapshot)
        XCTAssertTrue(retry.authorizationLost)
        XCTAssertNil(retry.summary)
        XCTAssertEqual(calls.current, 0)
    }

    func testRetrySkipsWhenOfflineWithoutDispatch() async {
        let calls = RARecoveryLocked(0)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            calls.with { $0 += 1 }
            return AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)
        }
        let events = await runInitial(summarize: { _ in throw AIChatError.transport("offline") })
        guard let snapshot = snapshot(in: events) else {
            return XCTFail("adopted evidence must be emitted")
        }

        let offline = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(
                summarize: summarize,
                network: { false }
            )
        )
        let retry = await offline.retrySummary(snapshot: snapshot)
        XCTAssertNil(retry.summary)
        XCTAssertEqual(retry.failure?.outcome, .skip)
        XCTAssertEqual(retry.failure?.code, "offline")
        XCTAssertEqual(calls.current, 0)
    }

    func testEmptySnapshotIsNoEvidenceAndNeverDispatches() async {
        let calls = RARecoveryLocked(0)
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: { _ in
                calls.with { $0 += 1 }
                return AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)
            })
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [])
        )
        XCTAssertNil(retry.summary)
        XCTAssertEqual(retry.failure?.outcome, .noEvidence)
        XCTAssertFalse(retry.failure?.allowsEvidenceRetry ?? true)
        XCTAssertEqual(calls.current, 0)
    }

    func testParseFailureRepairsOnceAndSucceeds() async {
        let calls = RARecoveryLocked(0)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            let attempt = calls.with { value -> Int in
                value += 1
                return value
            }
            if attempt == 1 {
                return AIChatResponse(text: "not json", truncated: false)
            }
            return AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [raRecoverySource()])
        )
        XCTAssertNotNil(retry.summary)
        XCTAssertEqual(retry.dispatches, 2)
        XCTAssertEqual(calls.current, 2)
        XCTAssertEqual(retry.summary?.points.first?.evidence, [1])
    }

    func testTwoMalformedRepliesEndAsParseWithoutAThirdDispatch() async {
        let calls = RARecoveryLocked(0)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            calls.with { $0 += 1 }
            return AIChatResponse(text: "not json", truncated: false)
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [raRecoverySource()])
        )
        XCTAssertNil(retry.summary)
        XCTAssertEqual(retry.failure?.outcome, .parse)
        XCTAssertEqual(retry.dispatches, 2)
        XCTAssertEqual(calls.current, 2, "the two-dispatch ceiling must hold")
    }

    func testUnauthorizedReplyIsNotRepaired() async {
        let calls = RARecoveryLocked(0)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            calls.with { $0 += 1 }
            throw AIChatError.unauthorized
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [raRecoverySource()])
        )
        XCTAssertEqual(retry.failure?.outcome, .auth)
        XCTAssertEqual(retry.failure?.code, "http_401")
        XCTAssertEqual(retry.dispatches, 1)
        XCTAssertEqual(calls.current, 1)
    }

    func testConfigurationErrorBeforeDispatchIsNotCounted() async {
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            throw AISearchError.configurationChanged
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [raRecoverySource()])
        )
        XCTAssertEqual(retry.failure?.outcome, .configuration)
        XCTAssertEqual(retry.dispatches, 0)
        XCTAssertFalse(retry.failure?.allowsEvidenceRetry ?? true)
    }

    func testRateLimitIsStructuredAndNotRepaired() async {
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            throw AIChatError.server(429)
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [raRecoverySource()])
        )
        XCTAssertEqual(retry.failure?.outcome, .rateLimit)
        XCTAssertEqual(retry.failure?.code, "http_429")
        XCTAssertEqual(retry.dispatches, 1)
    }

    func testValidationFailureKeepsOneRepairAndReportsValidation() async {
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            AIChatResponse(
                text: """
                {"points":[{"text":"苹果发布了新款手机。","evidence":[{"index":1,"quote":"正文里根本没有这一句。"}]}],"conflicts":[]}
                """,
                truncated: false
            )
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(summarize: summarize)
        )
        let retry = await service.retrySummary(
            snapshot: raRecoverySnapshot(sources: [raRecoverySource()])
        )
        XCTAssertNil(retry.summary)
        XCTAssertEqual(retry.failure?.outcome, .validation)
        XCTAssertEqual(retry.dispatches, 2)
        XCTAssertTrue(retry.notes.contains(.quotesRejected))
        XCTAssertTrue(retry.notes.contains(.insufficientEvidence))
    }
}

// MARK: - Session contract

@MainActor
final class ReaderAutoSearchSessionRetryContractTests: XCTestCase {
    private lazy var network = ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
    private lazy var authorizationCenter = ReaderAutoSearchAuthorizationCenter(networkSource: network)

    private func makeSession() -> ReaderAutoSearchSessionModel {
        ReaderAutoSearchSessionModel(networkSource: network, authorizationCenter: authorizationCenter)
    }

    private func settings() -> AppSettings {
        let settings = AppSettings()
        settings.aiProvider = "deepseek"
        settings.aiModel = "test-model"
        settings.aiSearchModel = "test-model"
        settings.aiSearchEnabled = true
        settings.aiSearchUseWeb = true
        settings.readerAutoSearchConsent = .granted
        settings.cachedAPIKey = nil
        return settings
    }

    private final class RASettingsBox: @unchecked Sendable {
        let value: AppSettings

        init(_ value: AppSettings) {
            self.value = value
        }
    }

    private func service(
        summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse,
        settings: AppSettings
    ) -> ReaderAutoSearchService {
        let search: ReaderAutoSearchAggregator.SearchHandler = { _, _, ticket in
            _ = ticket.consume()
            return SearchBatch(
                hits: [
                    SearchHit(
                        url: "https://recovery.example/story/1",
                        title: "iPhone 17 销量",
                        snippet: "iPhone 17 销量 数据",
                        provider: .tavily,
                        providerRank: 1
                    ),
                ],
                providers: [.tavily],
                attempts: 1,
                failovers: 0,
                fetchedAt: Date()
            )
        }
        let read: ReaderAutoSearchPageReader.ReadHandler = { hit in
            .document(ResearchDocument(
                url: hit.url,
                title: hit.title,
                text: raRecoveryBody,
                source: .direct
            ))
        }
        // The session model compares the snapshot's epoch with its own
        // authorization center. Wiring the fake service to the same center and
        // the exact settings instance is what production does; a hard-coded
        // epoch would make results depend on test order.
        let box = RASettingsBox(settings)
        let authorization: @Sendable () async -> ReaderAutoSearchAuthorization = { [authorizationCenter] in
            await MainActor.run {
                authorizationCenter.authorization(settings: box.value)
            }
        }
        return ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(
                summarize: summarize,
                authorization: authorization,
                network: { [network] in await network.isOnline },
                search: search,
                read: read
            )
        )
    }

    private func waitUntilSettled(
        _ session: ReaderAutoSearchSessionModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let timeout = Date().addingTimeInterval(2)
        while Date() < timeout {
            if !session.isRunning, !session.isRetryingSummary { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail(
            "ReaderAutoSearchSession did not settle within 2 seconds (phase=\(session.phase), isRunning=\(session.isRunning), isRetryingSummary=\(session.isRetryingSummary))",
            file: file,
            line: line
        )
    }

    func testRetrySummaryRefusesANewSessionWithoutEvidence() {
        let session = makeSession()
        XCTAssertFalse(session.canRetrySummary)
        XCTAssertFalse(session.retrySummary(settings: settings(), isPrivate: false))
    }

    func testClosedSessionKeepsResultsButForbidsRetry() async {
        let settings = self.settings()
        let session = makeSession()
        session.makeService = { _, _, _ in
            self.service(summarize: { _ in throw AIChatError.timeout }, settings: settings)
        }
        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        await waitUntilSettled(session)

        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.summaryOutcome, .timeout)
        XCTAssertTrue(session.summaryFailure?.allowsEvidenceRetry ?? false)
        XCTAssertFalse(session.pages.isEmpty)

        session.cancel(preserveResults: true)
        XCTAssertFalse(session.canRetrySummary, "a closed rail must not reuse its old snapshot")
        XCTAssertFalse(session.retrySummary(settings: settings, isPrivate: false))
        XCTAssertFalse(session.pages.isEmpty, "closing the rail keeps the visible result list")
    }

    func testQueryChangeForbidsRetryFromTheOldSnapshot() async {
        let settings = self.settings()
        let session = makeSession()
        session.makeService = { _, _, _ in
            self.service(summarize: { _ in throw AIChatError.timeout }, settings: settings)
        }
        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        await waitUntilSettled(session)
        XCTAssertTrue(
            session.canRetrySummary,
            "a completed run with adopted evidence must be retryable"
        )

        session.reset()
        XCTAssertFalse(session.canRetrySummary)
        XCTAssertFalse(session.retrySummary(settings: settings, isPrivate: false))
    }

#if NEWSBAR_AI_CORE
    func testH2TimeoutFreezesOriginalWindowAndSessionRetryUsesNoNewIO() async {
        let settings = self.settings()
        let session = makeSession()
        let box = RASettingsBox(settings)
        let searchCalls = RARecoveryLocked(0)
        let readCalls = RARecoveryLocked(0)
        let modelCalls = RARecoveryLocked(0)
        let shouldFail = RARecoveryLocked(true)
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            modelCalls.with { $0 += 1 }
            let fail = shouldFail.with { value in
                let old = value
                value = false
                return old
            }
            if fail { throw AIChatError.timeout }
            return AIChatResponse(text: raRecoverySummaryJSON(), truncated: false)
        }
        let search: ReaderAutoSearchAggregator.SearchHandler = { _, _, ticket in
            searchCalls.with { $0 += 1 }
            _ = ticket.consume()
            return SearchBatch(
                hits: [
                    SearchHit(
                        url: "https://recovery.example/story/1",
                        title: "iPhone 17 销量",
                        snippet: "iPhone 17 销量 数据",
                        provider: .tavily,
                        providerRank: 1
                    ),
                ],
                providers: [.tavily],
                attempts: 1,
                failovers: 0,
                fetchedAt: Date()
            )
        }
        let read: ReaderAutoSearchPageReader.ReadHandler = { hit in
            readCalls.with { $0 += 1 }
            return .document(ResearchDocument(
                url: hit.url,
                title: hit.title,
                text: raRecoveryBody,
                source: .direct
            ))
        }
        let service = ReaderAutoSearchService(
            dependencies: raRecoveryDependencies(
                summarize: summarize,
                authorization: { [authorizationCenter] in
                    await MainActor.run {
                        authorizationCenter.authorization(settings: box.value)
                    }
                },
                network: { [network] in await network.isOnline },
                search: search,
                read: read
            )
        )
        session.makeService = { _, _, _ in service }
        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        await waitUntilSettled(session)

        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.summaryOutcome, .timeout)
        XCTAssertNil(session.summary)
        let evidence = session.summaryEvidence
        XCTAssertNotNil(evidence)
        XCTAssertTrue(evidence?.visibleEvidence?[1]?.contains(raRecoveryQuote) ?? false)
        XCTAssertTrue(session.canRetrySummary)
        let searchesBefore = searchCalls.current
        let readsBefore = readCalls.current
        XCTAssertGreaterThan(searchesBefore, 0)
        XCTAssertGreaterThan(readsBefore, 0)

        XCTAssertTrue(session.retrySummary(settings: settings, isPrivate: false))
        await waitUntilSettled(session)
        XCTAssertNotNil(session.summary)
        XCTAssertEqual(session.summaryOutcome, .success)
        XCTAssertEqual(modelCalls.current, 2)
        XCTAssertEqual(searchCalls.current, searchesBefore, "frozen retry must not search again")
        XCTAssertEqual(readCalls.current, readsBefore, "frozen retry must not read pages again")
    }

    func testH2UnfrozenVisibleSnapshotIsNotExposedOrRetried() async {
        let settings = self.settings()
        let session = makeSession()
        let box = RASettingsBox(settings)
        let searchCalls = RARecoveryLocked(0)
        let readCalls = RARecoveryLocked(0)
        let modelCalls = RARecoveryLocked(0)
        let clock = RARecoveryLocked(Date(timeIntervalSince1970: 2_000_000_000))
        let summarize: @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            modelCalls.with { $0 += 1 }
            // Crossing the absolute deadline turns this into a timeout before
            // any valid freeze can be emitted; the visible snapshot must not
            // become a retryable snapshot merely because it was displayed.
            clock.with { $0 = $0.addingTimeInterval(120) }
            throw AIChatError.timeout
        }
        let search: ReaderAutoSearchAggregator.SearchHandler = { _, _, ticket in
            searchCalls.with { $0 += 1 }
            _ = ticket.consume()
            return SearchBatch(
                hits: [
                    SearchHit(
                        url: "https://recovery.example/story/1",
                        title: "iPhone 17 销量",
                        snippet: "iPhone 17 销量 数据",
                        provider: .tavily,
                        providerRank: 1
                    ),
                ],
                providers: [.tavily],
                attempts: 1,
                failovers: 0,
                fetchedAt: clock.current
            )
        }
        let read: ReaderAutoSearchPageReader.ReadHandler = { hit in
            readCalls.with { $0 += 1 }
            return .document(ResearchDocument(
                url: hit.url,
                title: hit.title,
                text: raRecoveryBody,
                source: .direct
            ))
        }
        let dependencies = ReaderAutoSearchDependencies(
            authorize: { [authorizationCenter] in
                await MainActor.run {
                    authorizationCenter.authorization(settings: box.value)
                }
            },
            networkAvailable: { [network] in await network.isOnline },
            localSearch: { _ in [] },
            search: search,
            read: read,
            summarize: summarize,
            canDispatchSummary: { true },
            searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            language: .zh,
            model: "test-model",
            thinking: .medium,
            now: { clock.current }
        )
        let service = ReaderAutoSearchService(dependencies: dependencies)
        session.makeService = { _, _, _ in service }
        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        await waitUntilSettled(session)

        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.summaryOutcome, .timeout)
        XCTAssertTrue(session.summaryFailure?.allowsEvidenceRetry ?? false)
        XCTAssertNil(
            session.summaryEvidence,
            "an unfrozen visible snapshot must not be exposed as retryable evidence"
        )
        XCTAssertFalse(session.canRetrySummary)
        let modelsBefore = modelCalls.current
        let searchesBefore = searchCalls.current
        let readsBefore = readCalls.current
        XCTAssertFalse(session.retrySummary(settings: settings, isPrivate: false))
        XCTAssertEqual(modelCalls.current, modelsBefore)
        XCTAssertEqual(searchCalls.current, searchesBefore)
        XCTAssertEqual(readCalls.current, readsBefore)
    }

    func testH2ProtocolFailureIsNotRetryable() async {
        let settings = self.settings()
        let session = makeSession()
        let calls = RARecoveryLocked(0)
        session.makeService = { _, _, _ in
            self.service(
                summarize: { _ in
                    calls.with { $0 += 1 }
                    return AIChatResponse(
                        text: #"{"kind":"tools","ops":[]}"#,
                        truncated: false
                    )
                },
                settings: settings
            )
        }
        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        await waitUntilSettled(session)

        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.summaryOutcome, .validation)
        XCTAssertEqual(session.summaryFailure?.code, "protocol")
        XCTAssertFalse(session.canRetrySummary)
        let callsBefore = calls.current
        XCTAssertFalse(session.retrySummary(settings: settings, isPrivate: false))
        XCTAssertEqual(calls.current, callsBefore)
    }
#endif
}

// MARK: - Zero-dispatch pre-read

private func raRecoveryCandidate(
    _ index: Int,
    isOnTopic: Bool = true,
    duplicateOf: String? = nil
) -> QuickSearchWebCandidate {
    let hit = SearchHit(
        url: "https://prefetch\(index).example/story/\(index)",
        title: "iPhone 17 销量 \(index)",
        snippet: "iPhone 17 销量 数据",
        provider: .tavily,
        providerRank: index
    )
    return QuickSearchWebCandidate(
        hit: hit,
        relevance: 0.9,
        isOnTopic: isOnTopic,
        tier: .industry,
        isExternalNew: true,
        duplicateOf: duplicateOf
    )
}

private func raRecoveryCandidateBatch(
    _ candidates: [QuickSearchWebCandidate]
) -> ReaderAutoSearchCandidateBatch {
    ReaderAutoSearchCandidateBatch(
        revision: 1,
        query: "iPhone 17 销量",
        candidates: candidates,
        providers: [.tavily],
        queryCount: 1,
        dispatchCount: 1,
        failovers: 0,
        failures: [],
        isFinal: false
    )
}

final class ReaderAutoSearchPreReadTests: XCTestCase {    private func document(for hit: SearchHit) -> PageReadOutcome {
        .document(ResearchDocument(
            url: hit.url,
            title: hit.title,
            text: raRecoveryBody,
            source: .inline
        ))
    }

    func testStartsWithFirstBatchButSkipsOffTopicAndDuplicates() async {
        let seen = RARecoveryLocked<[String]>([])
        let reader = ReaderAutoSearchPreReader(
            prefetch: { hit in
                seen.with { $0.append(hit.url) }
                return self.document(for: hit)
            },
            limits: .standard,
            deadline: Date().addingTimeInterval(15),
            now: { Date() },
            isAllowed: { true }
        )
        let batch = raRecoveryCandidateBatch([
            raRecoveryCandidate(1, isOnTopic: false),
            raRecoveryCandidate(2, duplicateOf: "earlier"),
            raRecoveryCandidate(3),
            raRecoveryCandidate(4),
        ])
        reader.observe(batch)
        await reader.waitUntilFinished()

        XCTAssertEqual(Set(seen.current), [
            "https://prefetch3.example/story/3",
            "https://prefetch4.example/story/4",
        ])
        XCTAssertNotNil(reader.document(for: "https://prefetch3.example/story/3"))
        XCTAssertNil(reader.document(for: "https://prefetch1.example/story/1"))
    }

    func testStaysWithinReadDispatchLimitAndConcurrency() async {
        let calls = RARecoveryLocked(0)
        let inFlight = RARecoveryLocked(0)
        let peak = RARecoveryLocked(0)
        let reader = ReaderAutoSearchPreReader(
            prefetch: { hit in
                let current = inFlight.with { value -> Int in
                    value += 1
                    return value
                }
                peak.with { $0 = max($0, current) }
                try? await Task.sleep(nanoseconds: 5_000_000)
                inFlight.with { $0 -= 1 }
                calls.with { $0 += 1 }
                return self.document(for: hit)
            },
            limits: ReaderAutoSearchLimits(readConcurrency: 2),
            deadline: Date().addingTimeInterval(15),
            now: { Date() },
            isAllowed: { true }
        )
        reader.observe(raRecoveryCandidateBatch((1...8).map { raRecoveryCandidate($0) }))
        await reader.waitUntilFinished()

        XCTAssertEqual(calls.current, 5, "pre-read shares the five-dispatch bound")
        XCTAssertLessThanOrEqual(peak.current, 2)
    }

    func testServiceReusesPrefetchedPageWithoutCallingTheNetworkRead() async {
        let prefetchCalls = RARecoveryLocked(0)
        let readCalls = RARecoveryLocked(0)
        let dependencies = raRecoveryDependencies(
            summarize: { _ in AIChatResponse(text: raRecoverySummaryJSON(), truncated: false) },
            prefetch: { hit in
                prefetchCalls.with { $0 += 1 }
                return .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: raRecoveryBody,
                    source: .inline
                ))
            },
            read: { _ in
                readCalls.with { $0 += 1 }
                return .failed(.unknown)
            }
        )
        let service = ReaderAutoSearchService(dependencies: dependencies)
        var pageCount = 0
        for await event in service.run(query: "iPhone 17 销量") {
            if case .pages(let pages) = event { pageCount = pages.count }
        }
        XCTAssertGreaterThan(prefetchCalls.current, 0, "the first on-topic batch must start pre-read")
        XCTAssertEqual(pageCount, 1)
        XCTAssertEqual(readCalls.current, 0, "a prefetched page must not be fetched again")
    }

    func testNoSummaryModeNeverPreReads() async {
        let prefetchCalls = RARecoveryLocked(0)
        let dependencies = ReaderAutoSearchDependencies(
            authorize: { .granted(epoch: 1) },
            networkAvailable: { true },
            localSearch: { _ in [] },
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://prefetch.example/story/1",
                            title: "iPhone 17 销量",
                            snippet: "iPhone 17 销量 数据",
                            provider: .tavily,
                            providerRank: 1
                        ),
                    ],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { _ in .failed(.unknown) },
            prefetch: { hit in
                prefetchCalls.with { $0 += 1 }
                return .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: raRecoveryQuote,
                    source: .inline
                ))
            },
            summarize: { _ in throw AIChatError.emptyResponse },
            canDispatchSummary: { false },
            searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            language: .zh,
            model: "",
            thinking: .medium,
            now: { Date() }
        )
        let service = ReaderAutoSearchService(dependencies: dependencies)
        for await _ in service.run(query: "iPhone 17 销量") {}
        XCTAssertEqual(prefetchCalls.current, 0)
    }
}

@MainActor
final class ReaderAutoSearchNoSummaryLimitsTests: XCTestCase {
    func testRuntimeDropsReadBudgetAndSummaryReserveWhenSummaryIsImpossible() {
        let settings = AppSettings()
        settings.aiProvider = "deepseek"
        settings.aiModel = "test-model"
        settings.aiSearchModel = "test-model"
        settings.aiSearchEnabled = false
        settings.aiSearchUseWeb = true
        settings.readerAutoSearchConsent = .granted

        let runtime = ReaderAutoSearchRuntime(settings: settings, isPrivateContext: false)
        XCTAssertFalse(runtime.summaryPossible)
        let service = runtime.makeService(localResults: [])
        XCTAssertEqual(service.limits.summaryReserve, 0)
        XCTAssertEqual(service.limits.targetReadPages, 0)
        XCTAssertEqual(service.limits.maxReadDispatches, 0)
    }
}
