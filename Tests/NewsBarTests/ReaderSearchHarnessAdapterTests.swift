import XCTest
@testable import NewsBar

#if NEWSBAR_AI_CORE

private let harnessQuote = "iPhone 17 在中国市场首周销量达到一百二十万台，同比增长百分之十八，渠道扩张和换机需求推动了这一增长。"
private let harnessBody = harnessQuote + String(repeating: " 补充说明。", count: 120)

private func harnessSummaryJSON(index: Int = 1) -> String {
    """
    {"points":[{"text":"iPhone 17 首周销量同比增长 18%，渠道扩张与换机需求推动增长。","evidence":[{"index":\(index),"quote":"\(harnessQuote)"}]}],"conflicts":[]}
    """
}

private func harnessIntent(
    query: String = "iPhone 17 销量",
    kind: AnswerKind = .event,
    isComparison: Bool = false
) -> ReaderAutoSearchIntent {
    ReaderAutoSearchIntent(
        query: query,
        route: .web,
        localOnlyReason: nil,
        recency: .month,
        isEncyclopedic: false,
        hasStrictTimeWindow: false,
        isComparison: isComparison,
        models: [],
        comparisonSides: [],
        kind: kind
    )
}

private func harnessSource(
    index: Int = 1,
    text: String = harnessBody,
    title: String = "iPhone 17 销量"
) -> AISearchSource {
    AISearchSource(
        index: index,
        url: "https://harness.example/story/\(index)",
        title: title,
        text: text
    )
}

private final class HarnessLockedCounter: @unchecked Sendable {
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

private final class HarnessLockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func store(_ text: String) {
        lock.lock()
        value = text
        lock.unlock()
    }

    var current: String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func harnessDependencies(
    summarize: @escaping @Sendable (AIChatRequest) async throws -> AIChatResponse,
    searchCalls: HarnessLockedCounter? = nil,
    readCalls: HarnessLockedCounter? = nil,
    hitTitle: String = "iPhone 17 销量周报",
    hitSnippet: String = "iPhone 17 销量 数据",
    read: @escaping ReaderAutoSearchPageReader.ReadHandler = { hit in
        .document(
            ResearchDocument(
                url: hit.url,
                title: hit.title,
                text: harnessBody,
                source: .direct
            )
        )
    }
) -> ReaderAutoSearchDependencies {
    ReaderAutoSearchDependencies(
        authorize: { .granted(epoch: 1) },
        networkAvailable: { true },
        localSearch: { _ in [] },
        search: { _, _, ticket in
            searchCalls?.increment()
            _ = ticket.consume()
            return SearchBatch(
                hits: [
                    SearchHit(
                        url: "https://harness.example/story/1",
                        title: hitTitle,
                        snippet: hitSnippet,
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
            readCalls?.increment()
            return try await read(hit)
        },
        summarize: summarize,
        canDispatchSummary: { true },
        searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
        language: .zh,
        model: "test-model",
        thinking: .medium,
        now: { Date() }
    )
}

@MainActor
final class ReaderSearchHarnessAdapterTests: XCTestCase {
    func testReadingStageMapsIntoTheFourValueDeliveryStage() {
        XCTAssertEqual(ReaderSearchHarnessAdapter.mapStageName("reading"), .checking)
        XCTAssertEqual(ReaderSearchHarnessAdapter.mapStageName("checking"), .checking)
        XCTAssertEqual(ReaderSearchHarnessAdapter.mapStageName("supplementing"), .supplementing)
        XCTAssertEqual(ReaderSearchHarnessAdapter.mapStageName("generating"), .generating)
        XCTAssertEqual(ReaderSearchHarnessAdapter.mapStageName("verifying"), .verifying)
    }

    func testReservedQuoteAndCompareGroupsComeOnlyFromAdoptedCompleteSentences() throws {
        let first = harnessSource(
            index: 1,
            text: "美国电脑价格同比上涨 10.5%，进口零件成本上升。\n预计下季度价格同比上涨 12%，需求仍然疲软。",
            title: "美国电脑价格"
        )
        let second = harnessSource(
            index: 2,
            text: "机构称美国电脑价格同比上涨 8.2%，促销活动减少。",
            title: "美国电脑价格统计"
        )
        let intent = harnessIntent(
            query: "为什么美国电脑价格同比上涨？",
            kind: .event
        )
        let withTools = try ReaderSearchHarnessAdapter.probeWindow(
            sources: [first, second],
            intent: intent,
            question: intent.query,
            offerTools: true
        )
        XCTAssertTrue(withTools.hasGap)
        XCTAssertEqual(withTools.reservedRefs, ["S1.2"])
        XCTAssertEqual(withTools.compareGroupIDs, ["P1"])
        let visibleWithTools = withTools.visibleBySource[1] ?? ""
        XCTAssertTrue(visibleWithTools.contains("10.5%"))
        XCTAssertFalse(visibleWithTools.contains("预计下季度"))
        XCTAssertTrue((withTools.visibleBySource[2] ?? "").contains("8.2%"))

        let withoutTools = try ReaderSearchHarnessAdapter.probeWindow(
            sources: [first, second],
            intent: intent,
            question: intent.query,
            offerTools: false
        )
        XCTAssertFalse(withoutTools.hasGap)
        XCTAssertTrue(withoutTools.reservedRefs.isEmpty)
        XCTAssertTrue(withoutTools.compareGroupIDs.isEmpty)
        XCTAssertTrue((withoutTools.visibleBySource[1] ?? "").contains("预计下季度"))
    }

    func testOnlineSupplementReserveLeavesVisibleCharacterHeadroom() throws {
        let sources = (1...3).map { index in
            let sentences = (1...80).map { ordinal in
                String(repeating: "量子加密通信骨干网络试点进展与安全评估显示延迟继续下降，", count: 5)
                    + "第\(ordinal)项。"
            }.joined()
            return harnessSource(index: index, text: sentences, title: "量子加密 \(index)")
        }
        let intent = harnessIntent(query: "量子加密", kind: .term)
        let full = try ReaderSearchHarnessAdapter.probeWindow(
            sources: sources,
            intent: intent,
            question: "量子加密",
            offerTools: true
        )
        let reserved = try ReaderSearchHarnessAdapter.probeWindow(
            sources: sources,
            intent: intent,
            question: "量子加密",
            offerTools: true,
            supplementReserveCharacters: 1_500
        )
        let fullCount = full.visibleBySource.values.reduce(0) { $0 + $1.count }
        let reservedCount = reserved.visibleBySource.values.reduce(0) { $0 + $1.count }
        XCTAssertGreaterThan(fullCount, reservedCount)
        XCTAssertLessThanOrEqual(
            reservedCount,
            ReaderAutoSearchSummaryBuilder.maxTotalCharacters - 1_400,
            "the initial window must keep room for one supplemental page"
        )
        XCTAssertFalse(reserved.visibleBySource[1]?.isEmpty ?? true)
    }

    func testH2ServicePublishesSummaryOnlyThroughOrderedDeliveryCallback() async throws {
        let runID = UUID()
        let modelCalls = HarnessLockedCounter()
        let deps = harnessDependencies(summarize: { _ in
            modelCalls.increment()
            return AIChatResponse(text: harnessSummaryJSON(), truncated: false)
        })
        let service = ReaderAutoSearchService(dependencies: deps)
        var deliveries: [ReaderSearchDelivery] = []
        var events: [ReaderAutoSearchEvent] = []
        for await event in service.run(
            query: "iPhone 17 销量",
            runID: runID,
            onDelivery: { delivery in
                deliveries.append(delivery)
            }
        ) {
            events.append(event)
        }

        XCTAssertEqual(modelCalls.current, 1)
        XCTAssertFalse(events.isEmpty)
        let summaries = events.compactMap { event -> ReaderAutoSearchSummary? in
            if case .summary(let value) = event { return value }
            return nil
        }
        XCTAssertTrue(summaries.isEmpty, "H2 must not duplicate the summary on the legacy stream")
        let legacyEvidence = events.compactMap { event -> ReaderAutoSearchEvidenceSnapshot? in
            if case .summaryEvidence(let value) = event { return value }
            return nil
        }
        XCTAssertTrue(legacyEvidence.isEmpty)
        guard case .ended(.completed(let completion)) = events.last else {
            return XCTFail("outer stream must still end with diagnostics")
        }
        XCTAssertTrue(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .success)

        XCTAssertFalse(deliveries.isEmpty)
        XCTAssertEqual(
            deliveries.map(\.seq),
            (1...UInt64(deliveries.count)).map { $0 }
        )
        XCTAssertTrue(deliveries.allSatisfy { $0.runID == runID && $0.authorizationEpoch == 1 })

        var validator = ReaderSearchDeliveryValidator(runID: runID, authorizationEpoch: 1)
        for delivery in deliveries {
            XCTAssertEqual(validator.receive(delivery), .accepted)
        }
        XCTAssertNil(validator.protocolError)
        XCTAssertEqual(validator.lastSequence, UInt64(deliveries.count))
        guard let summary = validator.completedSummary else {
            return XCTFail("H2 delivery must publish one verified complete summary")
        }
        XCTAssertEqual(summary.points.count, 1)
        XCTAssertEqual(summary.points.first?.evidence, [1])
        guard let frozen = validator.frozenSnapshot else {
            return XCTFail("H2 must freeze the exact visible snapshot before complete")
        }
        XCTAssertNotNil(frozen.visibleEvidence)
        XCTAssertEqual(frozen.visibleEvidence?.count, frozen.sources.count)
        XCTAssertEqual(frozen.visibleEvidence?[1], frozen.visibleEvidence?[1]?.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertTrue(frozen.visibleEvidence?[1]?.contains(harnessQuote) ?? false)
        guard let lastDelivery = deliveries.last,
              case .ended(.completed(let deliveredCompletion)) = lastDelivery.kind else {
            return XCTFail("last H2 frame must be the single ended frame")
        }
        XCTAssertTrue(deliveredCompletion.producedSummary)
        XCTAssertEqual(deliveredCompletion.diagnostics.summaryDispatches, 1)
    }

    func testRetryUsesOnlyFrozenVisibleEvidenceWithoutSearchReadOrTools() async throws {
        let prompt = HarnessLockedText()
        let modelCalls = HarnessLockedCounter()
        let searchCalls = HarnessLockedCounter()
        let readCalls = HarnessLockedCounter()
        let snapshot = ReaderAutoSearchEvidenceSnapshot(
            question: "iPhone 17 销量",
            intent: harnessIntent(),
            sources: [harnessSource()],
            candidateCount: 1,
            readCount: 1,
            authorizationEpoch: 1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000),
            model: "test-model",
            thinking: .medium,
            visibleEvidence: [1: harnessQuote]
        )
        let deps = harnessDependencies(
            summarize: { request in
                modelCalls.increment()
                prompt.store(request.messages.map(\.content).joined(separator: "\n"))
                return AIChatResponse(text: harnessSummaryJSON(), truncated: false)
            },
            searchCalls: searchCalls,
            readCalls: readCalls
        )
        let result = await ReaderAutoSearchService(dependencies: deps)
            .retrySummary(snapshot: snapshot)

        XCTAssertNotNil(result.summary)
        XCTAssertEqual(result.outcome, .success)
        XCTAssertEqual(result.dispatches, 1)
        XCTAssertEqual(modelCalls.current, 1)
        XCTAssertEqual(searchCalls.current, 0)
        XCTAssertEqual(readCalls.current, 0)
        XCTAssertTrue(prompt.current.contains(harnessQuote))
        XCTAssertFalse(prompt.current.contains("补充说明"))
    }

    func testRetryRejectsQuoteOutsideFrozenWindowEvenWhenSourceSnapshotContainsIt() async throws {
        let hidden = "苹果 AI 的竞品宣布延期，原因是语音模块仍在测试。"
        let visible = "苹果 AI 优先向部分用户推送了测试版本，功能仍不完整。"
        let prompt = HarnessLockedText()
        let modelCalls = HarnessLockedCounter()
        let searchCalls = HarnessLockedCounter()
        let readCalls = HarnessLockedCounter()
        let json = """
        {"points":[{"text":"苹果 AI 竞品宣布延期，原因是语音模块仍在测试。","evidence":[{"index":1,"quote":"\(hidden)"}]}],"conflicts":[]}
        """
        let intent = harnessIntent(query: "苹果 AI 为什么延期？")
        let snapshot = ReaderAutoSearchEvidenceSnapshot(
            question: "苹果 AI 为什么延期？",
            intent: intent,
            sources: [
                harnessSource(
                    index: 1,
                    text: hidden + visible + String(repeating: " 补充说明。", count: 80),
                    title: "苹果 AI 报道"
                ),
            ],
            candidateCount: 1,
            readCount: 1,
            authorizationEpoch: 1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000),
            model: "test-model",
            thinking: .medium,
            visibleEvidence: [1: visible]
        )
        let deps = harnessDependencies(
            summarize: { request in
                modelCalls.increment()
                prompt.store(request.messages.map(\.content).joined(separator: "\n"))
                return AIChatResponse(text: json, truncated: false)
            },
            searchCalls: searchCalls,
            readCalls: readCalls
        )
        let result = await ReaderAutoSearchService(dependencies: deps)
            .retrySummary(snapshot: snapshot)

        XCTAssertNil(result.summary)
        XCTAssertEqual(result.outcome, .validation)
        XCTAssertEqual(result.dispatches, 2)
        XCTAssertEqual(modelCalls.current, 2)
        XCTAssertEqual(searchCalls.current, 0)
        XCTAssertEqual(readCalls.current, 0)
        XCTAssertTrue(prompt.current.contains(visible))
        XCTAssertFalse(prompt.current.contains(hidden))
        XCTAssertTrue(result.notes.contains(.quotesRejected))
    }

    func testH2RedeemableTimeoutDeliversOneOriginalFreezeAndFrozenRetryAvoidsNewIO() async throws {
        let searchCalls = HarnessLockedCounter()
        let readCalls = HarnessLockedCounter()
        let modelCalls = HarnessLockedCounter()
        let deps = harnessDependencies(
            summarize: { _ in
                let call = modelCalls.increment()
                if call == 1 { throw AIChatError.timeout }
                return AIChatResponse(text: harnessSummaryJSON(), truncated: false)
            },
            searchCalls: searchCalls,
            readCalls: readCalls
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        let runID = UUID()
        var deliveries: [ReaderSearchDelivery] = []
        var outerEvents: [ReaderAutoSearchEvent] = []
        for await event in service.run(
            query: "iPhone 17 销量",
            runID: runID,
            onDelivery: { delivery in
                deliveries.append(delivery)
            }
        ) {
            outerEvents.append(event)
        }

        XCTAssertEqual(modelCalls.current, 1)
        XCTAssertFalse(outerEvents.contains { event in
            if case .summary = event { return true }
            return false
        })
        let outerCompletions = outerEvents.compactMap { event -> ReaderAutoSearchCompletion? in
            if case .ended(.completed(let completion)) = event { return completion }
            return nil
        }
        XCTAssertEqual(outerCompletions.count, 1)
        XCTAssertEqual(outerCompletions.first?.diagnostics.summaryOutcome, .timeout)
        XCTAssertFalse(outerCompletions.first?.producedSummary ?? true)

        let frozenFrames = deliveries.filter { delivery in
            if case .evidenceFrozen = delivery.kind { return true }
            return false
        }
        XCTAssertEqual(frozenFrames.count, 1, "recoverable timeout must freeze exactly once")
        let frozenFrame = try XCTUnwrap(frozenFrames.first)
        let endedFrames = deliveries.filter { delivery in
            if case .ended = delivery.kind { return true }
            return false
        }
        XCTAssertEqual(endedFrames.count, 1, "H2 stream must have one terminal frame")
        let freezeIndex = try XCTUnwrap(deliveries.firstIndex { $0.seq == frozenFrame.seq })
        let endedIndex = try XCTUnwrap(deliveries.lastIndex { delivery in
            if case .ended = delivery.kind { return true }
            return false
        })
        XCTAssertLessThan(freezeIndex, endedIndex)
        XCTAssertEqual(deliveries.last?.seq, endedFrames.first?.seq)

        let replaced = try XCTUnwrap(deliveries.compactMap { delivery
            -> ReaderAutoSearchEvidenceSnapshot? in
            if case .evidenceReplaced(let snapshot) = delivery.kind { return snapshot }
            return nil
        }.last)
        var validator = ReaderSearchDeliveryValidator(runID: runID, authorizationEpoch: 1)
        for delivery in deliveries {
            XCTAssertEqual(validator.receive(delivery), .accepted)
        }
        XCTAssertNil(validator.protocolError)
        XCTAssertEqual(validator.frozenRevision, frozenFrame.revision)
        let frozen = try XCTUnwrap(validator.frozenSnapshot)
        XCTAssertEqual(frozen.visibleEvidence, replaced.visibleEvidence)
        XCTAssertEqual(frozen.sources, replaced.sources)
        XCTAssertEqual(frozen.question, replaced.question)
        XCTAssertTrue(frozen.visibleEvidence?[1]?.contains(harnessQuote) ?? false)
        XCTAssertNil(validator.completedSummary)

        let searchesBefore = searchCalls.current
        let readsBefore = readCalls.current
        XCTAssertGreaterThan(searchesBefore, 0)
        XCTAssertGreaterThan(readsBefore, 0)
        let retry = await service.retrySummary(snapshot: frozen)
        XCTAssertNotNil(retry.summary)
        XCTAssertEqual(retry.outcome, .success)
        XCTAssertEqual(retry.dispatches, 1)
        XCTAssertEqual(modelCalls.current, 2)
        XCTAssertEqual(searchCalls.current, searchesBefore, "frozen retry must not search again")
        XCTAssertEqual(readCalls.current, readsBefore, "frozen retry must not read pages again")
    }

    func testSubjectMismatchContentRejectionIsNoInsightAndNeverConnectionFailure() async throws {
        let modelCalls = HarnessLockedCounter()
        let quote = "苹果 AI 的竞品宣布延期，原因是语音模块仍在测试。"
        let body = "苹果 AI 公开了进展。"
            + quote
            + String(repeating: " 补充说明。", count: 80)
        let json = """
        {"points":[{"text":"苹果 AI 竞品宣布延期，原因是语音模块仍在测试。","evidence":[{"index":1,"quote":"\(quote)"}]}],"conflicts":[]}
        """
        let deps = harnessDependencies(
            summarize: { _ in
                modelCalls.increment()
                return AIChatResponse(text: json, truncated: false)
            },
            hitTitle: "苹果 AI 延期报道",
            hitSnippet: "苹果 AI 竞品延期 语音模块",
            read: { hit in
                .document(
                    ResearchDocument(
                        url: hit.url,
                        title: "苹果 AI 延期报道",
                        text: body,
                        source: .direct
                    )
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        var events: [ReaderAutoSearchEvent] = []
        for await event in service.run(
            query: "苹果 AI 为什么延期？",
            runID: UUID(),
            onDelivery: { _ in }
        ) {
            events.append(event)
        }

        XCTAssertEqual(modelCalls.current, 1)
        XCTAssertFalse(events.contains { event in
            if case .summary = event { return true }
            return false
        })
        guard case .ended(.completed(let completion)) = events.last else {
            return XCTFail("outer stream must end with diagnostics")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure)
        XCTAssertEqual(completion.diagnostics.reason, .subjectMismatch)
        XCTAssertTrue(completion.diagnostics.notes.contains(.noIncrement))

        var input = ReaderSearchFeedback.Input()
        input.phase = .completed
        input.hasWebRows = true
        input.isQuestion = true
        input.reason = completion.diagnostics.reason
        input.notes = completion.diagnostics.notes
        input.outcome = completion.diagnostics.summaryOutcome
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.textMismatch, nil))
        XCTAssertNotEqual(
            ReaderSearchFeedback.resolve(input),
            .notice(.summaryConnectionFailed, nil)
        )
    }

    func testUnsupportedDetailContentRejectionIsNoInsightAndNotConnectionFailure() async throws {
        let modelCalls = HarnessLockedCounter()
        let quote = "苹果 AI 语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。"
        let point = "语音功能延期，是因为多语言识别测试尚未完成。文字工具不受影响，仍按原计划开放。"
        let body = quote + String(repeating: " 补充说明。", count: 80)
        let json = """
        {"points":[{"text":"\(point)","evidence":[{"index":1,"quote":"\(quote)"}]}],"conflicts":[]}
        """
        let deps = harnessDependencies(
            summarize: { _ in
                modelCalls.increment()
                return AIChatResponse(text: json, truncated: false)
            },
            hitTitle: "苹果 AI 语音功能延期",
            hitSnippet: "苹果 AI 语音功能 多语言识别测试",
            read: { hit in
                .document(
                    ResearchDocument(
                        url: hit.url,
                        title: "苹果 AI 语音功能延期",
                        text: body,
                        source: .direct
                    )
                )
            }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        var events: [ReaderAutoSearchEvent] = []
        for await event in service.run(
            query: "苹果 AI",
            runID: UUID(),
            onDelivery: { _ in }
        ) {
            events.append(event)
        }

        XCTAssertEqual(modelCalls.current, 1)
        XCTAssertFalse(events.contains { event in
            if case .summary = event { return true }
            return false
        })
        guard case .ended(.completed(let completion)) = events.last else {
            return XCTFail("outer stream must end with diagnostics")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .noInsight)
        XCTAssertNil(completion.diagnostics.summaryFailure)
        XCTAssertEqual(completion.diagnostics.reason, .unsupportedDetail)
        XCTAssertTrue(completion.diagnostics.notes.contains(.noIncrement))

        var input = ReaderSearchFeedback.Input()
        input.phase = .completed
        input.hasWebRows = true
        input.isQuestion = false
        input.reason = completion.diagnostics.reason
        input.notes = completion.diagnostics.notes
        input.outcome = completion.diagnostics.summaryOutcome
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.noIncrement, nil))
        XCTAssertNotEqual(
            ReaderSearchFeedback.resolve(input),
            .notice(.summaryConnectionFailed, nil)
        )
    }

    func testTransportFailureStillClassifiesAsTransport() async throws {
        let modelCalls = HarnessLockedCounter()
        let deps = harnessDependencies(summarize: { _ in
            modelCalls.increment()
            throw AIChatError.transport("simulated transport failure")
        })
        let service = ReaderAutoSearchService(dependencies: deps)
        var events: [ReaderAutoSearchEvent] = []
        for await event in service.run(
            query: "iPhone 17 销量",
            runID: UUID(),
            onDelivery: { _ in }
        ) {
            events.append(event)
        }

        XCTAssertEqual(modelCalls.current, 1)
        guard case .ended(.completed(let completion)) = events.last else {
            return XCTFail("outer stream must end with diagnostics")
        }
        XCTAssertFalse(completion.producedSummary)
        XCTAssertEqual(completion.diagnostics.summaryDispatches, 1)
        XCTAssertEqual(completion.diagnostics.summaryOutcome, .transport)
        XCTAssertEqual(completion.diagnostics.summaryFailure?.outcome, .transport)
        XCTAssertEqual(completion.diagnostics.summaryFailure?.code, "transport")
        XCTAssertTrue(completion.diagnostics.notes.contains(.summaryFailed))
    }
}

#else

final class ReaderSearchHarnessAdapterTests: XCTestCase {
    func testDefaultBuildKeepsTheHarnessDisabledWithoutTheLocalPackage() {
        XCTAssertFalse(ReaderSearchHarnessAdapter.isAvailable)
        XCTAssertEqual(ReaderSearchHarnessAdapter.mapStageName("reading"), .checking)
    }
}

#endif
