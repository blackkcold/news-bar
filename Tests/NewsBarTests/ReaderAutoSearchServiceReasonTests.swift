import XCTest
@testable import NewsBar

private let rsQuote = "iPhone 17 上市首周销量同比增长 18%，换机需求是主要推动因素。"
private let rsLongBody = rsQuote + String(repeating: " 补充说明。", count: 120)
private let rsSummaryJSON = """
{"points":[{"text":"iPhone 17 首周销量同比增长 18%，主要受换机需求推动。","evidence":[{"index":1,"quote":"\(rsQuote)"}]}],"conflicts":[]}
"""

private final class RSReasonLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func with<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { with { $0 } }
}

private func rsIntent(_ question: String) -> ReaderAutoSearchIntent {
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

private func rsHit(
    _ index: Int,
    domain: String? = nil,
    title: String? = nil,
    snippet: String? = nil,
    publishedAt: Date? = nil
) -> SearchHit {
    SearchHit(
        url: "https://\(domain ?? "reason\(index).example")/story/\(index)",
        // Distinct stories must not look like identical reprints to the
        // automatic deduplicator; each hit in a test batch is its own page.
        title: title ?? "iPhone 17 销量周报 \(index)",
        snippet: snippet ?? "iPhone 17 销量 数据 \(index)",
        publishedAt: publishedAt,
        provider: .tavily,
        providerRank: index
    )
}

private func rsDeps(
    now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 2_000_000_000) },
    search: @escaping ReaderAutoSearchAggregator.SearchHandler,
    read: @escaping ReaderAutoSearchPageReader.ReadHandler = { _ in .failed(.unknown) },
    prefetch: @escaping @Sendable (SearchHit) async -> PageReadOutcome? = { _ in nil },
    summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
        throw AIChatError.emptyResponse
    },
    canDispatchSummary: @escaping @Sendable () async -> Bool = { true },
    model: String = "test-model",
    summaryBlock: ReaderAutoSearchReason? = nil,
    invalidateRun: @escaping @Sendable () -> Void = {}
) -> ReaderAutoSearchDependencies {
    ReaderAutoSearchDependencies(
        authorize: { .granted(epoch: 1) },
        networkAvailable: { true },
        localSearch: { _ in [] },
        search: search,
        read: read,
        prefetch: prefetch,
        summarize: summarize,
        canDispatchSummary: canDispatchSummary,
        searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
        language: .zh,
        model: model,
        thinking: .medium,
        now: now,
        summaryBlock: summaryBlock,
        invalidateRun: invalidateRun
    )
}

private func rsCollect(_ stream: AsyncStream<ReaderAutoSearchEvent>) async -> [ReaderAutoSearchEvent] {
    var events: [ReaderAutoSearchEvent] = []
    for await event in stream { events.append(event) }
    return events
}

private func rsCompletion(_ events: [ReaderAutoSearchEvent]) -> ReaderAutoSearchCompletion? {
    for event in events.reversed() {
        if case .ended(.completed(let completion)) = event { return completion }
    }
    return nil
}

private func rsOneHitSearch(_ calls: RSReasonLocked<Int>? = nil) -> ReaderAutoSearchAggregator.SearchHandler {
    { _, _, ticket in
        calls?.with { $0 += 1 }
        _ = ticket.consume()
        return SearchBatch(
            hits: [rsHit(1)],
            providers: [.tavily],
            attempts: 1,
            failovers: 0,
            fetchedAt: Date()
        )
    }
}

final class ReaderAutoSearchServiceReasonTests: XCTestCase {
    func testZeroCandidateReasonsDistinguishNoHitsAndNoRelevantHits() async {
        let emptyDeps = rsDeps(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            }
        )
        let emptyEvents = await rsCollect(
            ReaderAutoSearchService(dependencies: emptyDeps).run(query: "iPhone 17 销量")
        )
        let empty = rsCompletion(emptyEvents)
        XCTAssertEqual(empty?.diagnostics.reason, .noHits)
        XCTAssertTrue(empty?.diagnostics.notes.contains(.noResults) ?? false)

        let filteredDeps = rsDeps(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://other.example/story",
                            title: "其他主题",
                            snippet: "完全无关",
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
        )
        let filteredEvents = await rsCollect(
            ReaderAutoSearchService(dependencies: filteredDeps).run(query: "iPhone 17 销量")
        )
        let filtered = rsCompletion(filteredEvents)
        XCTAssertEqual(filtered?.diagnostics.reason, .noRelevantHits)
        XCTAssertEqual(filtered?.diagnostics.candidateCount, 0)
    }

    func testUnverifiableAutomaticQuotaEndsLocalOnlyWithDistinctReason() async {
        let deps = rsDeps(
            search: { _, _, _ in
                throw SearchUnavailableError(failures: [
                    SearchProviderFailure(provider: nil, reason: .automaticQuotaUnavailable),
                ])
            }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量")
        )
        guard case .ended(.localOnly(let reason))? = events.last else {
            return XCTFail("expected a terminal local-only quota state")
        }
        XCTAssertEqual(reason, .automaticQuotaUnavailable)
        XCTAssertFalse(events.contains { event in
            if case .ended(.localOnly(.automaticBudgetUnavailable)) = event { return true }
            return false
        })
        let finalFailures = events.compactMap { event -> [SearchProviderFailure]? in
            guard case .candidates(let batch) = event, batch.isFinal else { return nil }
            return batch.failures
        }.last ?? []
        XCTAssertTrue(finalFailures.contains { $0.reason == .automaticQuotaUnavailable })
    }

    func testZeroCandidatesReachedDeadlineReportsSearchTimeout() async {
        let clock = RSReasonLocked(Date(timeIntervalSince1970: 2_000_000_000))
        let deps = rsDeps(
            now: { clock.current },
            search: { _, _, ticket in
                _ = ticket.consume()
                clock.with { $0 = $0.addingTimeInterval(20) }
                return SearchBatch(
                    hits: [],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量")
        )
        let completion = rsCompletion(events)
        XCTAssertEqual(completion?.diagnostics.reason, .searchTimeout)
        XCTAssertTrue(completion?.diagnostics.notes.contains(.deadlineReached) ?? false)
    }

    func testSummaryBlockPreventsPreReadReadAndModelAndForwardsItsReason() async {
        let prefetches = RSReasonLocked(0)
        let reads = RSReasonLocked(0)
        let models = RSReasonLocked(0)
        let deps = rsDeps(
            search: rsOneHitSearch(),
            read: { _ in
                reads.with { $0 += 1 }
                return .document(ResearchDocument(url: "https://reason1.example/story/1", title: "iPhone 17 销量周报", text: rsLongBody, source: .direct))
            },
            prefetch: { _ in
                prefetches.with { $0 += 1 }
                return nil
            },
            summarize: { _ in
                models.with { $0 += 1 }
                return AIChatResponse(text: rsSummaryJSON, truncated: false)
            },
            summaryBlock: .webSummaryDisabled
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量")
        )
        let completion = rsCompletion(events)
        XCTAssertEqual(completion?.diagnostics.reason, .webSummaryDisabled)
        XCTAssertEqual(completion?.diagnostics.summaryOutcome, .notAttempted)
        XCTAssertEqual(prefetches.current, 0)
        XCTAssertEqual(reads.current, 0)
        XCTAssertEqual(models.current, 0)
    }

    func testMissingModelAndSummaryDisabledAreOnlyFallbacks() async {
        let missingDeps = rsDeps(search: rsOneHitSearch(), model: "")
        let missingEvents = await rsCollect(
            ReaderAutoSearchService(dependencies: missingDeps).run(query: "iPhone 17 销量")
        )
        XCTAssertEqual(rsCompletion(missingEvents)?.diagnostics.reason, .missingModel)

        let disabledEvents = await rsCollect(
            ReaderAutoSearchService(
                dependencies: rsDeps(search: rsOneHitSearch()),
                limits: ReaderAutoSearchLimits(maxSummaryDispatches: 0)
            ).run(query: "iPhone 17 销量")
        )
        XCTAssertEqual(rsCompletion(disabledEvents)?.diagnostics.reason, .summaryDisabled)

        let navigationDeps = rsDeps(
            search: rsOneHitSearch(),
            summaryBlock: .missingModel
        )
        let navigationEvents = await rsCollect(
            ReaderAutoSearchService(dependencies: navigationDeps).run(query: "苹果 官网")
        )
        XCTAssertEqual(rsCompletion(navigationEvents)?.diagnostics.reason, .navigation)
    }

    func testShortPagesReportTooShortAfterReadSuccessIsNotRefunded() async {
        let body399 = String(String(repeating: "iPhone 17 销量数据说明。", count: 40).prefix(399))
        let deps = rsDeps(
            search: rsOneHitSearch(),
            read: { hit in
                .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: body399,
                    source: .direct
                ))
            }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量")
        )
        let completion = rsCompletion(events)
        XCTAssertEqual(completion?.diagnostics.reason, .tooShort)
        XCTAssertEqual(completion?.diagnostics.readDispatches, 1)
        XCTAssertEqual(completion?.diagnostics.pageCount, 1)
        XCTAssertEqual(completion?.diagnostics.summaryOutcome, .noEvidence)
    }

    func testAllTimedOutReadsReportReadTimeoutAndMixedFailureIsInsufficientText() async {
        let timeoutDeps = rsDeps(
            search: rsOneHitSearch(),
            read: { _ in .failed(.timeout) }
        )
        let timeoutEvents = await rsCollect(
            ReaderAutoSearchService(dependencies: timeoutDeps).run(query: "iPhone 17 销量")
        )
        XCTAssertEqual(rsCompletion(timeoutEvents)?.diagnostics.reason, .readTimeout)

        let searchCalls = RSReasonLocked(0)
        let readAttempts = RSReasonLocked(0)
        let mixedDeps = rsDeps(
            search: { _, _, ticket in
                searchCalls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rsHit(1), rsHit(2)],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { _ in
                let attempt = readAttempts.with { value -> Int in
                    value += 1
                    return value
                }
                return .failed(attempt == 1 ? .timeout : .transport)
            }
        )
        let mixedEvents = await rsCollect(
            ReaderAutoSearchService(
                dependencies: mixedDeps,
                limits: ReaderAutoSearchLimits(readConcurrency: 1)
            ).run(query: "iPhone 17 销量")
        )
        XCTAssertEqual(rsCompletion(mixedEvents)?.diagnostics.reason, .insufficientText)
        XCTAssertEqual(readAttempts.current, 2)
    }

    func testTimeoutWithSkippedCandidateIsStillReadTimeout() async {
        let deps = rsDeps(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rsHit(1), rsHit(2)],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { _ in .failed(.timeout) }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(
                dependencies: deps,
                limits: ReaderAutoSearchLimits(maxReadDispatches: 1, readConcurrency: 1)
            ).run(query: "iPhone 17 销量")
        )
        XCTAssertEqual(rsCompletion(events)?.diagnostics.reason, .readTimeout)
        XCTAssertEqual(rsCompletion(events)?.diagnostics.readDispatches, 1)
    }

    func testStaleDatedPageReportsOutsideWindow() async {
        let old = Date(timeIntervalSince1970: 1_000_000)
        let deps = rsDeps(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rsHit(1, publishedAt: old)],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: rsLongBody,
                    publishedAt: old,
                    source: .direct
                ))
            }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量 今天")
        )
        let completion = rsCompletion(events)
        XCTAssertEqual(completion?.diagnostics.reason, .outsideWindow)
        XCTAssertEqual(completion?.diagnostics.summaryDispatches, 0)
    }

    func testOffTopicEligiblePageReportsSubjectMismatch() async {
        let navigation = String(
            repeating: "首页 登录 注册 购物车 帮助中心 隐私政策 广告合作 ",
            count: 30
        )
        let deps = rsDeps(
            search: rsOneHitSearch(),
            read: { hit in
                .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: navigation,
                    source: .direct
                ))
            }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量")
        )
        XCTAssertEqual(rsCompletion(events)?.diagnostics.reason, .subjectMismatch)
    }

    func testPartialReadFailureWithValidSummaryClearsReason() async {
        let deps = rsDeps(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rsHit(1), rsHit(2)],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                if hit.url.contains("reason1") {
                    return .failed(.timeout)
                }
                return .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: rsLongBody,
                    source: .direct
                ))
            },
            summarize: { _ in
                AIChatResponse(text: rsSummaryJSON, truncated: false)
            }
        )
        let events = await rsCollect(
            ReaderAutoSearchService(dependencies: deps).run(query: "iPhone 17 销量")
        )
        let completion = rsCompletion(events)
        XCTAssertNotNil(events.compactMap { event -> ReaderAutoSearchSummary? in
            if case .summary(let summary) = event { return summary }
            return nil
        }.first)
        XCTAssertEqual(completion?.diagnostics.summaryOutcome, .success)
        XCTAssertNil(completion?.diagnostics.reason)
    }

    func testSemanticReasonFlowsFromValidationToRetryResult() async {
        let sentence = "苹果 AI 的竞品宣布延期，原因是语音模块仍在测试。"
        let body = sentence
            + "苹果 AI 公开了进展，并在多个地区推送了新功能，用户可以在系统设置中查看详细说明。"
            + String(repeating: "补充说明。", count: 100)
        let snapshot = ReaderAutoSearchEvidenceSnapshot(
            question: "苹果 AI 为什么延期？",
            intent: rsIntent("苹果 AI 为什么延期？"),
            sources: [
                AISearchSource(
                    index: 1,
                    url: "https://subject.example/1",
                    title: "苹果 AI 报道",
                    text: body
                ),
            ],
            candidateCount: 1,
            readCount: 1,
            authorizationEpoch: 1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000),
            model: "test-model",
            thinking: .medium
        )
        let json = """
        {"points":[{"text":"\(sentence)","evidence":[{"index":1,"quote":"\(sentence)"}]}],"conflicts":[]}
        """
        let invalidations = RSReasonLocked(0)
        let deps = rsDeps(
            search: rsOneHitSearch(),
            summarize: { _ in AIChatResponse(text: json, truncated: false) },
            invalidateRun: { invalidations.with { $0 += 1 } }
        )
        let result = await ReaderAutoSearchService(dependencies: deps).retrySummary(snapshot: snapshot)
        XCTAssertNil(result.summary)
        XCTAssertEqual(result.outcome, .noInsight)
        XCTAssertEqual(result.reason, .subjectMismatch)
        XCTAssertEqual(result.dispatches, 1)
        XCTAssertEqual(invalidations.current, 0, "summary retry must not reuse or reset a run scope")
    }

    func testRetryCancellationPreservesCountedDispatchesAndNeverSearchesOrReads() async {
        let searchCalls = RSReasonLocked(0)
        let readCalls = RSReasonLocked(0)
        let modelCalls = RSReasonLocked(0)
        let deps = rsDeps(
            search: { _, _, ticket in
                searchCalls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(hits: [rsHit(1)], providers: [.tavily], attempts: 1, failovers: 0, fetchedAt: Date())
            },
            read: { _ in
                readCalls.with { $0 += 1 }
                return .failed(.unknown)
            },
            summarize: { _ in
                let call = modelCalls.with { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 { return AIChatResponse(text: "not json", truncated: false) }
                throw CancellationError()
            }
        )
        let snapshot = ReaderAutoSearchEvidenceSnapshot(
            question: "iPhone 17 销量",
            intent: rsIntent("iPhone 17 销量"),
            sources: [
                AISearchSource(
                    index: 1,
                    url: "https://recovery.example/1",
                    title: "iPhone 17 销量周报",
                    text: rsLongBody
                ),
            ],
            candidateCount: 1,
            readCount: 1,
            authorizationEpoch: 1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000),
            model: "test-model",
            thinking: .medium
        )
        let result = await ReaderAutoSearchService(dependencies: deps).retrySummary(snapshot: snapshot)
        XCTAssertNil(result.summary)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.dispatches, 1, "cancelling the repair must not erase the first dispatch")
        XCTAssertNil(result.reason)
        XCTAssertEqual(searchCalls.current, 0)
        XCTAssertEqual(readCalls.current, 0)
        XCTAssertEqual(modelCalls.current, 2)
    }

    func testRunInvalidatesCacheOnNormalCompletionAndOnTermination() async {
        let invalidations = RSReasonLocked(0)
        let deps = rsDeps(
            search: rsOneHitSearch(),
            invalidateRun: { invalidations.with { $0 += 1 } }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        _ = await rsCollect(service.run(query: "iPhone 17 销量"))
        let afterCompletion = invalidations.current
        XCTAssertGreaterThanOrEqual(afterCompletion, 1)

        service.invalidateRun()
        XCTAssertEqual(invalidations.current, afterCompletion + 1)

        let terminated = expectation(description: "stream termination invalidates the run cache")
        let terminatedSignalled = RSReasonLocked(false)
        let cancelledInvalidations = RSReasonLocked(0)
        let hangingDeps = rsDeps(
            search: { _, _, _ in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return SearchBatch.empty
            },
            invalidateRun: {
                cancelledInvalidations.with { $0 += 1 }
                let first = terminatedSignalled.with { signalled -> Bool in
                    if signalled { return false }
                    signalled = true
                    return true
                }
                if first { terminated.fulfill() }
            }
        )
        let cancelledService = ReaderAutoSearchService(dependencies: hangingDeps)
        var sawEvent = false
        for await event in cancelledService.run(query: "iPhone 17 销量") {
            if case .authorization = event {
                sawEvent = true
                break
            }
        }
        XCTAssertTrue(sawEvent)
        await fulfillment(of: [terminated], timeout: 2.0)
        XCTAssertGreaterThanOrEqual(
            cancelledInvalidations.current,
            1,
            "terminating the stream must release the run cache immediately"
        )
    }
}
