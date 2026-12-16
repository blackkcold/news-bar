import XCTest
@testable import NewsBar

// MARK: - Fixtures

/// The evidence must actually be about the query ("iPhone 17 销量") and add
/// something the question and the lead result do not already say. A release
/// notice with an unchanged price is neither, so the automatic path would
/// (correctly) abstain before these fixtures reach any summary assertion.
private let raSessionLeadQuote = "iPhone 17 上市首周销量同比增长 18%，换机需求是主要推动因素。"
private let raSessionSupportQuote = "iPhone 17 首月销量环比增长 12%，Pro 机型贡献了主要增量。"

private func raSessionQuote(for domain: String) -> String {
    domain == "two.example" ? raSessionSupportQuote : raSessionLeadQuote
}

private func raSessionHit(
    _ index: Int,
    provider: SearchProviderID = .tavily,
    domain: String? = nil
) -> SearchHit {
    let host = domain ?? "session\(index).example"
    // Distinct title and snippet per row: identical cross-domain metadata is
    // what the automatic admission correctly treats as a reprint. The bodies
    // differ as well; the query terms stay present so the rows remain on topic.
    let first = index % 2 == 1
    return SearchHit(
        url: "https://\(host)/story/\(index)",
        title: first ? "iPhone 17 首周销量周报" : "iPhone 17 首月销量统计",
        snippet: first
            ? "iPhone 17 首周销量同比增长 18%"
            : "iPhone 17 首月销量环比增长 12%",
        provider: provider,
        providerRank: index
    )
}

private func raSessionDocument(_ hit: SearchHit) -> ResearchDocument {
    // Each domain gets its own quoted figure and its own background, so the
    // duplicate shingles cannot collapse the two pages into one reprint while
    // the lead sentence remains quotable verbatim.
    let host = hit.domain.isEmpty ? "本站" : hit.domain
    let padding = String(repeating: "\(hit.url) 补充说明。", count: 40)
    let text = """
    \(raSessionQuote(for: hit.domain))
    \(host) 的报道还提到，iPhone 17 在高端市场的份额继续上升，用户换机周期约为 36 个月。
    渠道方面，运营商补贴与以旧换新活动推动了首月销量，库存周转保持在正常区间。
    \(padding)
    """
    return ResearchDocument(
        url: hit.url,
        title: hit.title,
        text: text,
        source: .direct
    )
}

private func raSessionSummaryJSON(index: Int = 1) -> String {
    """
    {"points":[{"text":"iPhone 17 首周销量同比增长 18%，主要受换机需求推动。","evidence":[{"index":\(index),"quote":"\(raSessionLeadQuote)"}]}],"conflicts":[]}
    """
}

private func raCollect(_ stream: AsyncStream<ReaderAutoSearchEvent>) async -> [ReaderAutoSearchEvent] {
    var events: [ReaderAutoSearchEvent] = []
    for await event in stream {
        events.append(event)
    }
    return events
}

private func raCandidates(in events: [ReaderAutoSearchEvent]) -> [ReaderAutoSearchCandidateBatch] {
    events.compactMap { event in
        if case .candidates(let batch) = event { return batch }
        return nil
    }
}

private func raPages(in events: [ReaderAutoSearchEvent]) -> [[AISearchSource]] {
    events.compactMap { event in
        if case .pages(let pages) = event { return pages }
        return nil
    }
}

private func raSummaries(in events: [ReaderAutoSearchEvent]) -> [ReaderAutoSearchSummary] {
    events.compactMap { event in
        if case .summary(let summary) = event { return summary }
        return nil
    }
}

private func raHasAuthorizationLost(_ events: [ReaderAutoSearchEvent]) -> Bool {
    events.contains { event in
        if case .authorizationLost = event { return true }
        return false
    }
}

private func raSummaryEvidence(
    in events: [ReaderAutoSearchEvent]
) -> ReaderAutoSearchEvidenceSnapshot? {
    for event in events {
        if case .summaryEvidence(let snapshot) = event { return snapshot }
    }
    return nil
}

private func raSessionIntent(_ question: String) -> ReaderAutoSearchIntent {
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
        kind: .number
    )
}

private final class RASessionLocked<Value>: @unchecked Sendable {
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

// MARK: - Session

final class ReaderAutoSearchSessionTests: XCTestCase {
    private func dependencies(
        authorize: @escaping @Sendable () async -> ReaderAutoSearchAuthorization = {
            .granted(epoch: 1)
        },
        localSearch: @escaping @Sendable (String) async -> [ReaderAutoSearchLocalResult] = { _ in [] },
        search: @escaping ReaderAutoSearchAggregator.SearchHandler,
        read: @escaping ReaderAutoSearchPageReader.ReadHandler = { _ in .failed(.unknown) },
        summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse = { _ in
            AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
        },
        canDispatchSummary: @escaping @Sendable () async -> Bool = { true },
        model: String = "test-model"
    ) -> ReaderAutoSearchDependencies {
        ReaderAutoSearchDependencies(
            authorize: authorize,
            networkAvailable: { true },
            localSearch: localSearch,
            search: search,
            read: read,
            summarize: summarize,
            canDispatchSummary: canDispatchSummary,
            searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            language: .zh,
            model: model,
            thinking: .medium,
            now: { Date() }
        )
    }

    func testSessionEmitsEarlyBatchThenEvidenceBoundSummary() async {
        let calls = RASessionLocked(0)
        let deps = dependencies(
            localSearch: { query in
                [ReaderAutoSearchLocalResult(id: "local-1", title: query, kind: .news)]
            },
            search: { _, _, ticket in
                calls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        raSessionHit(1, domain: "one.example"),
                        raSessionHit(2, domain: "two.example"),
                    ],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in .document(raSessionDocument(hit)) }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(events.first, .authorization(.granted(epoch: 1)))
        guard events.count >= 3 else { return XCTFail("missing intent/local events") }
        guard case .intent(let intent) = events[1] else { return XCTFail("second event must be intent") }
        XCTAssertEqual(intent.route, .web)
        guard case .local(let local) = events[2] else { return XCTFail("third event must be local") }
        XCTAssertEqual(local.items.count, 1)

        let batches = raCandidates(in: events)
        XCTAssertGreaterThanOrEqual(batches.count, 2)
        XCTAssertEqual(batches.first?.isFinal, false)
        XCTAssertEqual(batches.last?.isFinal, true)
        XCTAssertEqual(batches.last?.candidates.count, 2)
        // The reader's wording runs first; the preplanned expansion query runs
        // once in the same bounded initial pass.
        XCTAssertEqual(calls.current, 2)

        let pages = raPages(in: events)
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(pages.first?.count, 2)

        let summaries = raSummaries(in: events)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.points.count, 1)
        XCTAssertEqual(summaries.first?.points.first?.evidence, [1])
        XCTAssertEqual(summaries.first?.basis, .externalLimited)

        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("run must end with completed")
        }
        XCTAssertTrue(completion.searchedWeb)
        XCTAssertTrue(completion.producedSummary)
        XCTAssertLessThanOrEqual(completion.diagnostics.searchDispatches, 6)
        XCTAssertLessThanOrEqual(completion.diagnostics.pageCount, 3)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
    }

    func testIrrelevantBatchIsNeitherReadNorSummarized() async {
        let reads = RASessionLocked(0)
        let modelCalls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://market.example/story/1",
                            title: "纽约股市三大股指集体上涨",
                            snippet: "标普 500 与纳斯达克收盘走高",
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
            read: { hit in
                reads.with { $0 += 1 }
                return .document(raSessionDocument(hit))
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "美国电脑价格同比上涨 10.5%"))

        XCTAssertEqual(reads.current, 0, "an unrelated batch must not spend a page read")
        XCTAssertEqual(modelCalls.current, 0, "an unrelated batch must not spend the model")
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        let finalBatch = raCandidates(in: events).last
        XCTAssertEqual(finalBatch?.isFinal, true)
        XCTAssertTrue(finalBatch?.candidates.isEmpty ?? false)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("an unrelated batch still completes honestly")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 0)
    }

    func testMetricMismatchHintSurvivesAnOffTopicPage() async {
        let modelCalls = RASessionLocked(0)
        let navigation = String(
            repeating: "首页 登录 注册 购物车 帮助中心 隐私政策 广告合作 ",
            count: 30
        )
        let mismatchBody = """
        美国个人电脑价格同比上涨 35.5%，涨幅较上月扩大。
        市场研究机构称，换机需求和关税变化是价格上行的主要原因。
        """
            + String(repeating: " 公开统计数据。", count: 60)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://review.example/off-topic",
                            title: "市场综述：美国电脑价格同比上涨 10.5% 的背景",
                            snippet: "美国 电脑 价格 市场 综述 10.5%",
                            provider: .tavily,
                            providerRank: 1
                        ),
                        SearchHit(
                            url: "https://market.example/mismatch",
                            title: "美国电脑价格同比上涨 10.5% 最新数据",
                            snippet: "美国 电脑 价格 同比 数据 10.5%",
                            provider: .tavily,
                            providerRank: 2
                        ),
                    ],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                let text = hit.url.hasSuffix("mismatch") ? mismatchBody : navigation
                return .document(
                    ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: text,
                        source: .direct
                    )
                )
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "美国电脑价格同比上涨 10.5%"))

        XCTAssertEqual(modelCalls.current, 0)
        XCTAssertEqual(raPages(in: events).first?.count, 2)
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("a mixed batch still completes the web run")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 0)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure)
        XCTAssertTrue(
            completion.diagnostics.notes.contains(.metricMismatch),
            "an off-topic sibling must not swallow the metric hint"
        )
    }

    func testContentOutsideThePromptExcerptIsNotAdmitted() async {
        let modelCalls = RASessionLocked(0)
        // The query and the quotable sentence only appear after the 3,000
        // character excerpt that the prompt would actually send.
        let prelude = String(
            repeating: "首页 登录 注册 购物车 帮助中心 隐私政策 广告合作 ",
            count: 140
        )
        let body = prelude
            + raSessionLeadQuote
            + String(repeating: " 补充说明。", count: 100)
        XCTAssertGreaterThan(
            prelude.count,
            ReaderAutoSearchSummaryBuilder.maxSourceCharacters
        )
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                .document(
                    ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: body,
                        source: .direct
                    )
                )
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(modelCalls.current, 0, "the title and later text are not evidence")
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("an off-topic excerpt still completes the web run")
        }
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noEvidence)
        XCTAssertFalse(completion.diagnostics.notes.contains(.metricMismatch))
    }

    func testSnapshotKeepsOnlyThePromptExcerpt() async {
        let body = raSessionLeadQuote
            + String(repeating: " 背景说明。", count: 800)
        XCTAssertGreaterThan(
            body.count,
            ReaderAutoSearchSummaryBuilder.maxSourceCharacters
        )
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                .document(
                    ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: body,
                        source: .direct
                    )
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(raSummaries(in: events).count, 1)
        guard let snapshot = raSummaryEvidence(in: events) else {
            return XCTFail("the adopted evidence must be snapshotted")
        }
        XCTAssertLessThanOrEqual(
            snapshot.sources.first?.text.count ?? .max,
            ReaderAutoSearchSummaryBuilder.maxSourceCharacters
        )
        // The reader-facing page event still carries the full fetched text.
        XCTAssertGreaterThan(
            raPages(in: events).first?.first?.text.count ?? 0,
            ReaderAutoSearchSummaryBuilder.maxSourceCharacters
        )
    }

    func testNavigationalQuerySearchesButDoesNotReadOrSummarize() async {
        let searches = RASessionLocked(0)
        let prefetches = RASessionLocked(0)
        let reads = RASessionLocked(0)
        let modelCalls = RASessionLocked(0)
        var deps = dependencies(
            search: { _, _, ticket in
                searches.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://apple.example/",
                            title: "苹果官网 - 官方主页",
                            snippet: "苹果 官网 官方 网站 首页",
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
            read: { hit in
                reads.with { $0 += 1 }
                return .document(raSessionDocument(hit))
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        deps.prefetch = { _ in
            prefetches.with { $0 += 1 }
            return nil
        }
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "苹果 官网"))

        XCTAssertGreaterThanOrEqual(searches.current, 1, "the web search must still run")
        XCTAssertFalse(raCandidates(in: events).last?.candidates.isEmpty ?? true)
        XCTAssertEqual(prefetches.current, 0)
        XCTAssertEqual(reads.current, 0)
        XCTAssertEqual(modelCalls.current, 0)
        XCTAssertEqual(raCandidates(in: events).last?.isFinal, true)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("a navigational query still completes the web run")
        }
        XCTAssertTrue(completion.searchedWeb)
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .notAttempted)
    }

    func testOfficialDocsUpdateIsNotNavigational() async {
        let reads = RASessionLocked(0)
        let modelCalls = RASessionLocked(0)
        let quote = "Swift 官方文档新增并发章节与迁移说明，开发者可按步骤升级。"
        let body = quote + String(repeating: " 官方文档说明。", count: 100)
        let summaryJSON = """
        {"points":[{"text":"Swift 官方文档新增并发章节，并提供迁移步骤。","evidence":[{"index":1,"quote":"\(quote)"}]}],"conflicts":[]}
        """
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://docs.example/swift",
                            title: "Swift 官方文档 更新说明",
                            snippet: "Swift 官方文档 更新 并发 迁移",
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
            read: { hit in
                reads.with { $0 += 1 }
                return .document(
                    ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: body,
                        source: .direct
                    )
                )
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: summaryJSON, truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "Swift 官方文档 更新"))

        XCTAssertEqual(reads.current, 1, "a content query must still be read")
        XCTAssertEqual(modelCalls.current, 1)
        XCTAssertEqual(raSummaries(in: events).count, 1)
    }

    func testZeroSummaryDispatchBudgetKeepsWebResults() async {
        let reads = RASessionLocked(0)
        let modelCalls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                reads.with { $0 += 1 }
                return .document(raSessionDocument(hit))
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(
            dependencies: deps,
            limits: ReaderAutoSearchLimits(maxSummaryDispatches: 0)
        )
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(reads.current, 0)
        XCTAssertEqual(modelCalls.current, 0)
        XCTAssertFalse(raCandidates(in: events).last?.candidates.isEmpty ?? true)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("a zero summary budget still completes the web run")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .notAttempted)
    }

    func testAbstentionClearsAStaleSummaryFailureNote() async {
        let modelCalls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in .document(raSessionDocument(hit)) },
            summarize: { _ in
                let call = modelCalls.with { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    return AIChatResponse(text: "not a json object", truncated: false)
                }
                return AIChatResponse(
                    text: #"{"points":[],"conflicts":[]}"#,
                    truncated: false
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(modelCalls.current, 2, "one malformed reply gets one repair")
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("abstention still completes the web run")
        }
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 2)
        XCTAssertFalse(
            completion.diagnostics.notes.contains(.summaryFailed),
            "a resolved failure is not a current error"
        )
        XCTAssertTrue(completion.diagnostics.notes.contains(.noIncrement))
    }

    func testValidEmptyAnswerIsNotRepaired() async {
        let modelCalls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in .document(raSessionDocument(hit)) },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(
                    text: #"{"points":[],"conflicts":[]}"#,
                    truncated: false
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(modelCalls.current, 1, "a valid empty answer is not repaired")
        XCTAssertTrue(raSummaries(in: events).isEmpty, "no empty AI panel is published")
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("abstention still completes the web run")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure, "abstention is not a failure")
        XCTAssertTrue(completion.diagnostics.notes.contains(.noIncrement))
    }

    func testEvidenceRetryAbstainsWithoutFabricatingFailure() async {
        let modelCalls = RASessionLocked(0)
        let text = raSessionLeadQuote
            + String(repeating: " 背景说明。", count: 100)
        let snapshot = ReaderAutoSearchEvidenceSnapshot(
            question: "iPhone 17 销量",
            intent: raSessionIntent("iPhone 17 销量"),
            sources: [
                AISearchSource(
                    index: 1,
                    url: "https://one.example/story/1",
                    title: "iPhone 17 首周销量周报",
                    text: text
                ),
            ],
            leadTitle: "iPhone 17 首周销量周报",
            candidateCount: 1,
            readCount: 1,
            authorizationEpoch: 1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000),
            model: "test-model",
            thinking: .medium
        )
        let deps = dependencies(
            search: { _, _, _ in
                throw SearchUnavailableError(failures: [])
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(
                    text: #"{"points":[],"conflicts":[]}"#,
                    truncated: false
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let result = await service.retrySummary(snapshot: snapshot)

        XCTAssertEqual(modelCalls.current, 1, "the retry must not spend a repair call")
        XCTAssertNil(result.summary)
        XCTAssertNil(result.failure, "abstention on retry is not a failure")
        XCTAssertEqual(result.outcome, .noInsight)
        XCTAssertEqual(result.dispatches, 1)
        XCTAssertTrue(result.notes.contains(.noIncrement))
    }

    func testEvidenceRetryClearsAStaleSummaryFailureNote() async {
        let modelCalls = RASessionLocked(0)
        let text = raSessionLeadQuote
            + String(repeating: " 背景说明。", count: 100)
        let snapshot = ReaderAutoSearchEvidenceSnapshot(
            question: "iPhone 17 销量",
            intent: raSessionIntent("iPhone 17 销量"),
            sources: [
                AISearchSource(
                    index: 1,
                    url: "https://one.example/story/1",
                    title: "iPhone 17 首周销量周报",
                    text: text
                ),
            ],
            leadTitle: "iPhone 17 首周销量周报",
            candidateCount: 1,
            readCount: 1,
            authorizationEpoch: 1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000),
            model: "test-model",
            thinking: .medium
        )
        let deps = dependencies(
            search: { _, _, _ in
                throw SearchUnavailableError(failures: [])
            },
            summarize: { _ in
                let call = modelCalls.with { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    return AIChatResponse(text: "{}", truncated: false)
                }
                return AIChatResponse(
                    text: #"{"points":[],"conflicts":[]}"#,
                    truncated: false
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let result = await service.retrySummary(snapshot: snapshot)

        XCTAssertEqual(modelCalls.current, 2)
        XCTAssertNil(result.summary)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.outcome, .noInsight)
        XCTAssertEqual(result.dispatches, 2)
        XCTAssertFalse(result.notes.contains(.summaryFailed))
        XCTAssertTrue(result.notes.contains(.noIncrement))
    }

    func testMismatchedAmountKeepsTheListButSkipsTheModel() async {
        let modelCalls = RASessionLocked(0)
        let body = """
        美国个人电脑价格同比上涨 35.5%，涨幅较上月扩大。
        市场研究机构称，换机需求和关税变化是价格上行的主要原因。
        """
            + String(repeating: " 公开统计数据。", count: 60)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://market.example/story/1",
                            title: "美国电脑价格同比上涨 10.5%：最新市场解读",
                            snippet: "美国 电脑 价格 同比 上涨 10.5% 市场 数据",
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
            read: { hit in
                .document(
                    ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: body,
                        source: .direct
                    )
                )
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "美国电脑价格同比上涨 10.5%"))

        XCTAssertEqual(modelCalls.current, 0, "a different amount must not stand in for the query")
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        XCTAssertEqual(raPages(in: events).first?.count, 1, "the source list stays available")
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("a mismatched amount still completes the web run")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 0)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure, "a number mismatch is not a system error")
        XCTAssertTrue(completion.diagnostics.notes.contains(.metricMismatch))
    }

    func testOffTopicPageTextNeverReachesTheModel() async {
        let modelCalls = RASessionLocked(0)
        let navigation = String(
            repeating: "首页 登录 注册 购物车 帮助中心 隐私政策 广告合作 ",
            count: 30
        )
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                .document(
                    ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: navigation,
                        source: .direct
                    )
                )
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(modelCalls.current, 0, "title match alone is not evidence")
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("an off-topic page still completes the web run")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 0)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noEvidence)
        XCTAssertFalse(
            completion.diagnostics.notes.contains(.metricMismatch),
            "plain off-topic text is not a metric disagreement"
        )
    }

    func testUnavailableAINeitherReadsNorCallsTheModel() async {
        let reads = RASessionLocked(0)
        let modelCalls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in
                reads.with { $0 += 1 }
                return .document(raSessionDocument(hit))
            },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            },
            model: ""
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(reads.current, 0, "a run without a model must not fetch pages")
        XCTAssertEqual(modelCalls.current, 0)
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("an unavailable AI still completes the web run")
        }
        XCTAssertTrue(completion.searchedWeb)
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 0)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .notAttempted)
    }

    func testConflictingSourcesDoNotBecomeADefiniteAnswer() async {
        let modelCalls = RASessionLocked(0)
        let conflictJSON = """
        {"points":[{"text":"iPhone 17 首周销量同比增长 18%。","evidence":[{"index":1,"quote":"\(raSessionLeadQuote)"}]}],"conflicts":[{"claim":"首周销量增幅","note":"两家数据不一致","evidence":[{"index":1,"quote":"\(raSessionLeadQuote)"},{"index":2,"quote":"\(raSessionSupportQuote)"}]}]}
        """
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        raSessionHit(1, domain: "one.example"),
                        raSessionHit(2, domain: "two.example"),
                    ],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in .document(raSessionDocument(hit)) },
            summarize: { _ in
                modelCalls.with { $0 += 1 }
                return AIChatResponse(text: conflictJSON, truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(modelCalls.current, 1, "an unresolved conflict is not repaired")
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("a conflict still completes the web run")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure, "a conflict is not a system error")
        XCTAssertTrue(completion.diagnostics.notes.contains(.conflictingSources))
    }

    func testLeadingWebTitleStaysTransientAndLocalTitlesStayHome() async {
        let prompt = RASessionLocked("")
        let deps = dependencies(
            localSearch: { _ in
                [
                    ReaderAutoSearchLocalResult(
                        id: "local-1",
                        title: "我的本地私密笔记",
                        kind: .news
                    ),
                ]
            },
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        SearchHit(
                            url: "https://one.example/story/1",
                            title: "iPhone 17 销量周报",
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
            read: { hit in .document(raSessionDocument(hit)) },
            summarize: { request in
                prompt.with {
                    $0 = request.messages.map(\.content).joined(separator: "\n")
                }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(raSummaryEvidence(in: events)?.leadTitle, "iPhone 17 销量周报")
        XCTAssertFalse(prompt.current.contains("我的本地私密笔记"))
        XCTAssertFalse(prompt.current.contains("本地私密"))
    }

    func testPrivateQuerySendsNothingExternal() async {
        let calls = RASessionLocked(0)
        let deps = dependencies(
            localSearch: { _ in
                [ReaderAutoSearchLocalResult(id: "local-1", title: "密码", kind: .history)]
            },
            search: { _, _, ticket in
                calls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1)],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "我的银行卡密码是多少"))

        XCTAssertEqual(calls.current, 0)
        XCTAssertTrue(raCandidates(in: events).isEmpty)
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.localOnly(.privateContent)) = last else {
            return XCTFail("private query must end local-only")
        }
    }

    func testRevokedAuthorizationInvalidatesTheRun() async {
        let state = RASessionLocked(ReaderAutoSearchAuthorization.granted(epoch: 7))
        let deps = ReaderAutoSearchDependencies(
            authorize: { state.current },
            networkAvailable: { true },
            localSearch: { _ in [] },
            search: { _, _, ticket in
                state.with { $0 = .notGranted }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [
                        raSessionHit(1, domain: "one.example"),
                        raSessionHit(2, domain: "two.example"),
                    ],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in .document(raSessionDocument(hit)) },
            summarize: { _ in AIChatResponse(text: raSessionSummaryJSON(), truncated: false) },
            canDispatchSummary: { true },
            searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            language: .zh,
            model: "test-model",
            thinking: .medium,
            now: { Date() }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertTrue(raHasAuthorizationLost(events))
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        XCTAssertTrue(raPages(in: events).isEmpty)
        guard let last = events.last, case .ended(.invalidated) = last else {
            return XCTFail("revocation must invalidate the run")
        }
    }

    func testHTTP422DoesNotSpendAFormatRepair() async {
        let calls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1)], providers: [.tavily],
                    attempts: 1, failovers: 0, fetchedAt: Date()
                )
            },
            read: { .document(raSessionDocument($0)) },
            summarize: { _ in
                calls.with { $0 += 1 }
                throw AIChatError.server(422)
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))
        XCTAssertEqual(calls.current, 1)
        guard case .ended(.completed(let completion))? = events.last else {
            return XCTFail("HTTP rejection should keep the web results")
        }
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryFailure?.code, "http_422")
        XCTAssertEqual(completion.diagnostics.summaryFailure?.dispatchedBeforeFailure, true)
    }

    func testRevocationDuringQuotaCheckPreventsModelDispatch() async {
        let state = RASessionLocked(ReaderAutoSearchAuthorization.granted(epoch: 7))
        let calls = RASessionLocked(0)
        let deps = dependencies(
            authorize: { state.current },
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1)], providers: [.tavily],
                    attempts: 1, failovers: 0, fetchedAt: Date()
                )
            },
            read: { .document(raSessionDocument($0)) },
            summarize: { _ in
                calls.with { $0 += 1 }
                return AIChatResponse(text: raSessionSummaryJSON(), truncated: false)
            },
            canDispatchSummary: {
                state.with { $0 = .notGranted }
                return true
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))
        XCTAssertEqual(calls.current, 0)
        XCTAssertTrue(raHasAuthorizationLost(events))
        XCTAssertEqual(events.last, .ended(.invalidated))
    }

    func testSummaryQuotaSkipsTheModelButKeepsResults() async {
        let deps = dependencies(
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            },
            read: { hit in .document(raSessionDocument(hit)) },
            canDispatchSummary: { false }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertTrue(raSummaries(in: events).isEmpty)
        XCTAssertEqual(raPages(in: events).first?.count, 1)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("quota must still complete with results")
        }
        XCTAssertTrue(completion.searchedWeb)
        XCTAssertFalse(completion.producedSummary)
        XCTAssertTrue(completion.diagnostics.notes.contains(.summaryQuota))
    }

    func testZeroDeadlineKeepsLocalOnlyResults() async {
        let calls = RASessionLocked(0)
        let deps = dependencies(
            search: { _, _, ticket in
                calls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [raSessionHit(1)],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: Date()
                )
            }
        )
        let service = ReaderAutoSearchService(
            dependencies: deps,
            limits: ReaderAutoSearchLimits(totalDeadline: 0)
        )
        let events = await raCollect(service.run(query: "iPhone 17 销量"))

        XCTAssertEqual(calls.current, 0)
        XCTAssertTrue(raSummaries(in: events).isEmpty)
        guard let last = events.last,
              case .ended(.completed(let completion)) = last else {
            return XCTFail("deadline must still complete")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertTrue(completion.diagnostics.notes.contains(.deadlineReached))
    }
}

// MARK: - Bounded page reader

final class ReaderAutoSearchPageReaderTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)

    private func candidates(_ count: Int) -> [SearchHit] {
        (1...count).map { raSessionHit($0, domain: "reader\($0).example") }
    }

    func testStopsAfterThreeSuccessfulPages() async {
        let hits = candidates(10)
        let now = fixedNow
        let result = await ReaderAutoSearchPageReader.read(
            candidates: hits,
            read: { hit in .document(raSessionDocument(hit)) },
            limits: .standard,
            deadline: now.addingTimeInterval(15),
            now: { now },
            isAllowed: { true },
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(result.successes, 3)
        XCTAssertEqual(result.pages.count, 3)
        XCTAssertEqual(result.dispatches, 3)
        XCTAssertFalse(result.reachedDeadline)
    }

    func testFiveDispatchCeilingKeepsFailureStatuses() async {
        let hits = candidates(10)
        let attempts = RASessionLocked(0)
        let now = fixedNow
        let result = await ReaderAutoSearchPageReader.read(
            candidates: hits,
            read: { hit in
                let attempt = attempts.with { value -> Int in
                    value += 1
                    return value
                }
                if attempt <= 4 { return .failed(.timeout) }
                return .document(raSessionDocument(hit))
            },
            limits: ReaderAutoSearchLimits(readConcurrency: 1),
            deadline: now.addingTimeInterval(15),
            now: { now },
            isAllowed: { true },
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(result.dispatches, 5)
        XCTAssertEqual(result.successes, 1)
        XCTAssertEqual(result.pages.count, 1)
        XCTAssertEqual(result.statuses.first, .failed(.timeout))
    }

    func testConcurrencyNeverExceedsTwo() async {
        let hits = candidates(10)
        let inFlight = RASessionLocked(0)
        let peak = RASessionLocked(0)
        let now = fixedNow
        let result = await ReaderAutoSearchPageReader.read(
            candidates: hits,
            read: { hit in
                let current = inFlight.with { value -> Int in
                    value += 1
                    return value
                }
                peak.with { $0 = max($0, current) }
                try? await Task.sleep(nanoseconds: 5_000_000)
                inFlight.with { $0 -= 1 }
                return .document(raSessionDocument(hit))
            },
            limits: .standard,
            deadline: now.addingTimeInterval(15),
            now: { now },
            isAllowed: { true },
            onDispatch: { _, _ in }
        )
        XCTAssertLessThanOrEqual(peak.current, 2)
        XCTAssertGreaterThanOrEqual(peak.current, 1)
        XCTAssertEqual(result.pages.count, 3)
    }

    func testPastDeadlineDispatchesNothing() async {
        let now = fixedNow
        let result = await ReaderAutoSearchPageReader.read(
            candidates: candidates(3),
            read: { hit in .document(raSessionDocument(hit)) },
            limits: .standard,
            deadline: now.addingTimeInterval(-1),
            now: { now },
            isAllowed: { true },
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(result.dispatches, 0)
        XCTAssertTrue(result.pages.isEmpty)
        XCTAssertTrue(result.reachedDeadline)
    }
}

// MARK: - Quota gate

final class ReaderAutoSearchQuotaGateTests: XCTestCase {
    func testZeroCountCapFailsClosed() {
        let url = TestIsolation.directory("ReaderAutoSearchQuota")
            .appendingPathComponent("quota.json")
        let store = AIQuotaStore(fileURL: url)
        let gate = ReaderAutoSearchQuotaGate(
            policy: AIQuotaPolicy(mode: .count, countCap: 0),
            store: store
        )
        XCTAssertFalse(gate.canDispatch())
    }

    func testUnlimitedPolicyAllowsWithAUsableStore() {
        let url = TestIsolation.directory("ReaderAutoSearchQuotaUnlimited")
            .appendingPathComponent("quota.json")
        let store = AIQuotaStore(fileURL: url)
        let gate = ReaderAutoSearchQuotaGate(policy: .unlimited, store: store)
        XCTAssertTrue(gate.canDispatch())
    }
}

// MARK: - Abstention outcome

final class ReaderAutoSearchNoInsightOutcomeTests: XCTestCase {
    func testNoInsightIsNotRetryableAndCarriesNoFailureShape() {
        XCTAssertFalse(ReaderAutoSearchSummaryOutcome.noInsight.allowsEvidenceRetry)
        let failure = ReaderAutoSearchSummaryFailure(outcome: .noInsight, code: "no_increment")
        XCTAssertFalse(failure.allowsEvidenceRetry)
        XCTAssertFalse(failure.dispatchedBeforeFailure)
    }
}

// MARK: - Query identity

@MainActor
final class ReaderAutoSearchQueryIdentityTests: XCTestCase {
    func testDecimalAndPunctuationEditsDoNotKeepTheOldAnswer() {
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .notAsked
        let session = ReaderAutoSearchSessionModel()
        session.submit(
            query: "美国电脑价格同比上涨 10.5%",
            settings: settings,
            isPrivate: false,
            localResults: []
        )

        XCTAssertTrue(session.isCurrentQuery("美国电脑价格同比上涨 10.5%"))
        XCTAssertFalse(
            session.isCurrentQuery("美国电脑价格同比上涨 35.5%"),
            "a different decimal is a different question"
        )
        XCTAssertFalse(
            session.isCurrentQuery("美国电脑价格同比上涨 10 5%"),
            "losing the decimal point is a different question"
        )
        XCTAssertFalse(
            session.isCurrentQuery("美国电脑价格同比上涨 10.5"),
            "dropping a punctuation mark must invalidate the old answer"
        )
    }
}
