import XCTest
@testable import NewsBar

#if NEWSBAR_AI_CORE

@MainActor
private final class SearchWire {
    enum Scenario { case success, revoked, unknownUsage, timeout, searchTimeout, cancelBeforeFollowUp }
    static let quote = "iPhone 17 在中国市场首周销量达到一百二十万台，同比增长百分之十八，渠道扩张和换机需求推动了这一增长。"
    static let topics = ["线下门店新增订单", "线上平台换机需求", "零售渠道库存变化", "区域市场销售统计"]
    let settings = AppSettings()
    let store: AIQuotaStore
    let scenario: Scenario
    var searches = 0
    var reads: [Int] = []
    var bodies: [String] = []
    var usage: [AIQuotaStore.Snapshot] = []
    var quotas: [AIChatQuota] = []
    var validator: ReaderSearchDeliveryValidator?
    var end: ReaderAutoSearchEnd?
    var authorizedDispatches: [AIQuotaStore.Snapshot] = []

    init(directory: URL, scenario: Scenario) {
        store = AIQuotaStore(fileURL: directory.appendingPathComponent("quota.json"))
        self.scenario = scenario
        settings.aiProvider = AIProvider.deepseek.rawValue
        settings.aiSearchModel = "deepseek-v4-flash"
        settings.aiSearchEnabled = true
        settings.aiSearchUseWeb = true
        settings.aiLimitMode = .count
        settings.aiDailyCap = 200
        settings.readerAutoSearchConsent = .granted
        settings.cachedAPIKey = "fictional-key"
    }

    func run(initialPages: Int) async -> ReaderAutoSearchService {
        let center = ReaderAutoSearchAuthorizationCenter(networkSource: ReaderAutoSearchInMemoryNetworkSource())
        let runtime = ReaderAutoSearchRuntime(
            settings: settings, isPrivateContext: false, authorizationCenter: center,
            resolveKey: { ProviderBoundKey(key: "fictional-key", context: $0) },
            makeSummaryClient: { connection, key, model in
                XCTFail("Expected the strict client")
                return HTTPAIChatClient(
                    connection: connection, apiKey: key, model: model,
                    transport: { _ in throw AIChatError.emptyResponse },
                    streamTransport: { _ in throw AIChatError.emptyResponse }
                )
            },
            makeStrictSummaryClient: { [self] connection, key, model, quota, authorize in
                quotas.append(quota)
                return HTTPAIChatClient(
                    connection: connection, apiKey: key, model: model, thinking: .providerDefault,
                    quota: quota, allowsHiddenRetry: false, authorizeBeforeDispatch: {
                        try await authorize()
                        if await self.shouldCancelDispatch() {
                            // Cancel the actual model task. Return normally so the HTTP
                            // client must stop the dispatch and release its reservation.
                            XCTAssertFalse(Task.isCancelled)
                            withUnsafeCurrentTask { $0?.cancel() }
                            XCTAssertTrue(Task.isCancelled)
                        }
                    },
                    transport: { try await self.respond($0) },
                    streamTransport: { _ in throw AIChatError.emptyResponse }
                )
            },
            quotaStore: store
        )
        var deps = runtime.makeService(localResults: []).dependencies
        deps.searchSettings = ReaderAutoSearchSearchSettings(enabledProviders: [.tavily])
        deps.language = .zh
        deps.search = { [self] _, _, ticket in
            _ = ticket.consume()
            return await search()
        }
        deps.prefetch = { _ in nil }
        deps.read = { [self] hit in await read(hit) }
        var limits = ReaderAutoSearchLimits.standard
        limits.targetReadPages = initialPages
        let service = ReaderAutoSearchService(dependencies: deps, limits: limits)
        let id = UUID()
        validator = ReaderSearchDeliveryValidator(runID: id, authorizationEpoch: runtime.authorization().epoch)
        for await event in service.run(query: "iPhone 17 销量", runID: id, onDelivery: { [self] frame in
            if scenario == .cancelBeforeFollowUp {
                switch frame.kind {
                case .verifiedUnit, .complete: XCTFail("cancelled run published a summary")
                default: break
                }
            }
            XCTAssertEqual(validator?.receive(frame), .accepted)
        }) {
            if scenario == .cancelBeforeFollowUp, case .summary = event {
                XCTFail("cancelled run published a legacy summary")
            }
            if case .ended(let value) = event { end = value }
        }
        return service
    }

    private func shouldCancelDispatch() -> Bool {
        guard scenario == .cancelBeforeFollowUp else { return false }
        authorizedDispatches.append(store.snapshot())
        return authorizedDispatches.count == 2
    }

    private func search() -> SearchBatch {
        searches += 1
        let hits = Self.topics.enumerated().map { offset, topic in
            SearchHit(url: "https://report\(offset).example/story/\(offset)",
                      title: "iPhone 17 销量：\(topic)", snippet: "iPhone 17 销量 数据",
                      provider: .tavily, providerRank: offset + 1)
        }
        // In the search variant, only the model's follow-up query discovers the fourth page.
        let batch = scenario == .searchTimeout
            ? (bodies.isEmpty ? Array(hits.prefix(3)) : Array(hits.suffix(1))) : hits
        return SearchBatch(hits: batch, providers: [.tavily], attempts: 1, failovers: 0, fetchedAt: Date())
    }

    private func read(_ hit: SearchHit) -> PageReadOutcome {
        let index = hit.providerRank - 1
        reads.append(index)
        let topic = Self.topics[index]
        let observation = [
            "门店经理将每天的纸质小票和收银系统记录逐项核对，按到店时间区分预约提货与现场购买，同时记录不同商圈的周末客流变化，以判断延长营业时间是否带来了更多实际成交。",
            "电商平台依据旧机回收单和新机签收单统计换机用户，剔除未完成付款的预约，并单列跨店领取优惠券后下单的用户，分析补贴活动对不同价位机型的销售影响。",
            "仓库管理员分别统计各个容量和颜色版本的在途数量，每天闭店后将实际盘点结果与经销商报表比对，并注明临时调拨的目的地，防止同一批货物在两个销售网点重复入账。",
            "区域分析师将样本按沿海城市和内陆城市分组，使用各地常住人口估算每万人购买数量，再根据县域经销商的实际覆盖范围调整权重，以便比较不同市场的需求变化。",
        ]
        let text = """
        \(Self.quote)正文编号为 BODYMARK\(index)。
        本期调查围绕\(topic)展开，研究人员连续七天向各地零售商收集销售记录，并按城市规模和门店类型分别整理样本，将新开门店与经营满一年的老店分开计算，避免把开业当天的集中采购当作持续增长。
        \(observation[index])
        多位一线销售人员表示，观察\(topic)时还需要考虑不同容量版本的到货时间，部分顾客在原定型号缺货后选择等待，也有顾客在其他门店确认现货后取消了原有预约，因此成交日期和最初咨询日期可能相隔数日。
        后续报告将继续跟踪\(topic)，结合补货进度、实际签收情况及退货记录核实本期估算，按照同一口径复算各主要城市的门店平均交付数量，并在完整的月度统计公布后说明各地区销售表现的差异。
        """
        XCTAssertGreaterThanOrEqual(text.count, 400)
        return .document(ResearchDocument(url: hit.url, title: hit.title, text: text, source: .direct))
    }

    private func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        let body = try XCTUnwrap(request.httpBody)
        bodies.append(String(decoding: body, as: UTF8.self))
        usage.append(store.snapshot())
        let content: String
        if bodies.count == 1 {
            let user = try userMessage(0)
            let op = scenario == .searchTimeout ? "search" : "read"
            let offer = try XCTUnwrap(user.range(of: "\(op): [CQ][0-9]+", options: .regularExpression))
            let ref = user[offer].dropFirst(op.count + 2)
            content = #"{"kind":"tools","ops":[{"id":"r1","op":"\#(op)","ref":"\#(ref)"}]}"#
            if scenario == .revoked { settings.readerAutoSearchConsent = .off }
        } else {
            if bodies.count == 2, scenario == .timeout || scenario == .searchTimeout { throw URLError(.timedOut) }
            content = #"{"points":[{"text":"iPhone 17 首周销量同比增长 18%，渠道扩张与换机需求推动增长。","evidence":[{"index":1,"quote":"\#(Self.quote)"}]}],"conflicts":[]}"#
        }
        var response: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": content], "finish_reason": "stop"]]
        ]
        if scenario != .unknownUsage {
            response["usage"] = ["prompt_tokens": bodies.count * 100, "completion_tokens": bodies.count * 10]
        }
        let url = try XCTUnwrap(request.url)
        let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: response), http)
    }

    func userMessage(_ index: Int) throws -> String {
        let body = try XCTUnwrap(bodies.dropFirst(index).first)
        let json = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        let messages = try XCTUnwrap(json?["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.first { $0["role"] as? String == "user" }?["content"] as? String)
    }

    func toolResult() throws -> [String: Any] {
        let line = try XCTUnwrap(userMessage(1).split(separator: "\n").last)
        let results = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [[String: Any]]
        XCTAssertEqual(results?.count, 1)
        let result = try XCTUnwrap(results?.first)
        XCTAssertEqual(result["id"] as? String, "r1")
        return result
    }

    func markers(_ text: String) -> Set<Int> {
        Set(Self.topics.indices.filter { text.contains("BODYMARK\($0)") })
    }

    func checkQuota(input: Int, output: Int, calls: Int) {
        let snapshot = store.snapshot()
        XCTAssertEqual(snapshot.calls(.aiSearch), calls)
        XCTAssertEqual(snapshot.count, calls)
        XCTAssertEqual(snapshot.inputTokens, input)
        XCTAssertEqual(snapshot.outputTokens, output)
        XCTAssertFalse(quotas.isEmpty)
        for quota in quotas {
            XCTAssertNil(quota.reserve(AIChatRequest(messages: []), 1), "unused reservation still available")
        }
        print("search \(scenario): reads=\(reads), bodies=\(bodies.map { markers($0).sorted() }), "
              + "tokens=\(snapshot.inputTokens)/\(snapshot.outputTokens), micros=\(snapshot.costMicros)")
    }
}

@MainActor
final class ReaderSearchRuntimeContractTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        try XCTSkipUnless(TestIsolation.isActive, "Search tests require isolated preferences")
        let defaults = TestIsolation.defaults
        return try XCTUnwrap(defaults !== UserDefaults.standard ? defaults : nil)
    }

    private func fixture(_ scenario: SearchWire.Scenario) throws -> SearchWire {
        let defaults = try isolatedDefaults()
        let directory = try researchTestDirectory()
        let keys = ["aiProvider", "aiModel", "aiModelManuallyEntered", "aiSearchEnabled", "aiSearchUseWeb",
                    "aiSearchModel", "aiLimitMode", "aiDailyCap",
                    "readerAutoSearchConsent", "readerAutoSearchConsentEpoch",
                    "todayRefreshCount", "todayAIRequestCount", "todayBurstResearchCount", "statsDayTimestamp"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let language = L10n.currentLanguage
        addTeardownBlock {
            for (key, value) in saved { defaults.set(value, forKey: key) }
            L10n.currentLanguage = language
            try FileManager.default.removeItem(at: directory)
        }
        return SearchWire(directory: directory, scenario: scenario)
    }

    func testFixtureRestoresExpiredDailyStatsAndGlobalLanguage() throws {
        try checkFixtureRestoration(stats: [
            "todayRefreshCount": 17, "todayAIRequestCount": 23, "todayBurstResearchCount": 5,
            "statsDayTimestamp": 946684800.0,
        ])
    }

    func testFixtureRestoresMissingDailyStats() throws {
        try checkFixtureRestoration(stats: [:])
    }

    private func checkFixtureRestoration(stats: [String: NSNumber]) throws {
        let defaults = try isolatedDefaults()
        let keys = ["todayRefreshCount", "todayAIRequestCount", "todayBurstResearchCount", "statsDayTimestamp"]
        let saved = (keys + ["appLanguage"]).map { ($0, defaults.object(forKey: $0)) }
        let language = L10n.currentLanguage
        // XCTest runs blocks in reverse order: check after the real fixture teardown.
        addTeardownBlock {
            defer {
                for (key, value) in saved { defaults.set(value, forKey: key) }
                L10n.currentLanguage = language
            }
            for key in keys {
                if let expected = stats[key] {
                    XCTAssertEqual(defaults.object(forKey: key) as? NSNumber, expected, key)
                } else {
                    XCTAssertNil(defaults.object(forKey: key), key)
                }
            }
            XCTAssertEqual(L10n.currentLanguage, .zh)
        }
        for key in keys { defaults.set(stats[key], forKey: key) }
        defaults.set(AppLanguage.en.rawValue, forKey: "appLanguage")
        L10n.currentLanguage = .zh
        let wire = try fixture(.success)
        XCTAssertEqual(L10n.currentLanguage, .en)
        if stats.isEmpty {
            // With no saved day AppSettings defaults to today. Force a rollover.
            wire.settings.statsDayTimestamp = 946684800
            wire.settings.resetDailyStatsIfNeeded()
        }
        XCTAssertEqual(wire.settings.todayRefreshCount, 0)
        XCTAssertEqual(wire.settings.todayAIRequestCount, 0)
        XCTAssertEqual(wire.settings.todayBurstResearchCount, 0)
        XCTAssertGreaterThan(wire.settings.statsDayTimestamp, 946684800)
    }

    func testReadToolSettlesBothDispatchesAndPublishesVerifiedAnswer() async throws {
        let wire = try fixture(.success)
        _ = await wire.run(initialPages: 2)
        wire.checkQuota(input: 300, output: 30, calls: 2)
        XCTAssertEqual(wire.bodies.count, 2)
        XCTAssertEqual(wire.usage.map(\.inputTokens), [0, 100])
        XCTAssertEqual(wire.usage.map(\.outputTokens), [0, 10])
        XCTAssertEqual(wire.store.snapshot().costMicros, 840)
        XCTAssertEqual(wire.reads.count, 3)
        XCTAssertEqual(wire.bodies.map(wire.markers), [[0, 1], [0, 1, 2]])
        let result = try wire.toolResult()
        XCTAssertEqual(result["code"] as? String, "ok")
        XCTAssertEqual((result["output"] as? [String: Int])?["source"], 3)
        guard case .completed(let completion) = wire.end else { return XCTFail("missing completion") }
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 2)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .success)
        XCTAssertEqual(wire.validator?.completedSummary?.points.first?.evidence, [1])
    }

    func testCancellationAfterToolAuthorizationReleasesOnlyUnsentFollowUp() async throws {
        let wire = try fixture(.cancelBeforeFollowUp)
        let drained = expectation(description: "service stream finished after cancellation")
        let consumer = Task {
            _ = await wire.run(initialPages: 2)
            drained.fulfill()
        }
        defer { consumer.cancel() }
        await fulfillment(of: [drained], timeout: 5)
        guard case .cancelled = wire.validator?.terminalEnd else {
            return XCTFail("missing cancelled delivery after the model task stopped")
        }
        XCTAssertNil(wire.validator?.completedSummary)
        XCTAssertNil(wire.validator?.protocolError)
        XCTAssertNil(wire.end, "cancelled H2 run must not return a successful completion")
        XCTAssertEqual(wire.reads.count, 3)
        XCTAssertEqual(wire.authorizedDispatches.map(\.count), [2, 2])
        XCTAssertEqual(wire.authorizedDispatches.map(\.inputTokens), [0, 100])
        XCTAssertEqual(wire.authorizedDispatches.map(\.outputTokens), [0, 10])
        XCTAssertEqual(wire.bodies.count, 1)
        wire.checkQuota(input: 100, output: 10, calls: 1)
        XCTAssertEqual(wire.store.snapshot().costMicros, 280)
    }

    func testRevokingConsentAfterFirstDispatchStopsFollowUp() async throws {
        let wire = try fixture(.revoked)
        _ = await wire.run(initialPages: 2)
        wire.checkQuota(input: 100, output: 10, calls: 1)
        XCTAssertEqual(wire.bodies.count, 1)
        XCTAssertEqual(wire.reads.count, 2)
        XCTAssertEqual(wire.store.snapshot().costMicros, 280)
        guard case .invalidated = wire.end else { return XCTFail("expected invalidation") }
    }

    func testMissingUsageStopsFollowUpAndReleasesSecondReservation() async throws {
        let wire = try fixture(.unknownUsage)
        _ = await wire.run(initialPages: 2)
        wire.checkQuota(input: 0, output: 0, calls: 1)
        XCTAssertEqual(wire.bodies.count, 1)
        XCTAssertEqual(wire.reads.count, 3)
        XCTAssertGreaterThan(wire.store.snapshot().costMicros, 0)
        XCTAssertNil(wire.validator?.completedSummary)
    }

    func testSupplementAndFrozenRetryShareThreeBodyConsentLimit() async throws {
        try await checkConsentLimit(.timeout)
    }

    func testSearchSupplementAndFrozenRetryShareThreeBodyConsentLimit() async throws {
        try await checkConsentLimit(.searchTimeout)
    }

    private func checkConsentLimit(_ scenario: SearchWire.Scenario) async throws {
        let wire = try fixture(scenario)
        let service = await wire.run(initialPages: 3)
        XCTAssertEqual(wire.bodies.count, 2)
        XCTAssertEqual(wire.reads.count, 4)
        XCTAssertEqual(Set(wire.reads), [0, 1, 2, 3])
        let tool = try wire.toolResult()
        let toolJSON = try JSONSerialization.data(withJSONObject: tool)
        let toolMarkers = wire.markers(String(decoding: toolJSON, as: UTF8.self))
        XCTAssertEqual(tool["code"] as? String, "failed")
        XCTAssertNil(tool["output"])
        XCTAssertTrue(toolMarkers.isEmpty)
        let first = wire.markers(try XCTUnwrap(wire.bodies.first))
        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(first, Set(wire.reads.prefix(3)))
        guard case .completed(let completion) = wire.end else { return XCTFail("expected timeout") }
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .timeout)
        let frozen = try XCTUnwrap(wire.validator?.frozenSnapshot)
        XCTAssertEqual(frozen.sources.count, 3)
        XCTAssertEqual(wire.markers(frozen.sources.map(\.text).joined()), first)
        let searches = wire.searches
        let reads = wire.reads
        let retry = await service.retrySummary(snapshot: frozen)
        XCTAssertEqual(retry.outcome, .success)
        XCTAssertEqual(retry.dispatches, 1)
        XCTAssertNotNil(retry.summary)
        XCTAssertEqual(wire.searches, searches)
        XCTAssertEqual(wire.reads, reads)
        XCTAssertEqual(wire.bodies.count, 3)
        let retryMessage = try wire.userMessage(2)
        XCTAssertFalse(retryMessage.contains(#""kind":"tools""#))
        let rounds = wire.bodies.map(wire.markers)
        wire.checkQuota(input: 400, output: 40, calls: 3)
        XCTAssertEqual(rounds, [first, first, first])
        XCTAssertLessThanOrEqual(rounds.reduce(toolMarkers) { $0.union($1) }.count, 3)
    }
}
#endif
