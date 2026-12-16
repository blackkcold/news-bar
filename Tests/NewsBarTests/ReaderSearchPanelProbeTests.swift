import CoreText
import XCTest
@testable import NewsBar

/// Offline characterization for the search-panel design. All facts are invented.
/// Never use a real router, reader, API key, app window, history or user's settings.
/// `PANEL` records a measurement, not a claim that the current outcome is desirable.
/// These strict assertions run as part of the normal isolated search suite;
/// NEWSBAR_PANEL_TRACE=1 additionally writes the fictional replay records.
final class ReaderSearchPanelProbeTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        XCTAssertTrue(TestIsolation.isActive)
    }

    private static let cause = "苹果 AI 语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。"
    private static let title = "苹果 AI 语音功能延期"
    private static let query = "苹果 ai"
    private static let progress = "苹果 AI 有哪些新进展？"
    private static let progressTitle = "苹果 AI 新进展：语音功能延期"
    private static let other = "其他厂商 AI 语音功能延期，预计下月继续测试。"
    private static let previewTitle = "苹果 AI 语音功能延期，文字工具仍按原计划开放"
    private static let previewPoint = "语音功能延期，是因为多语言识别测试尚未完成。"
    private static let localSentinel = "LOCAL_ONLY_PANEL_PROBE"
    private static let traceID = UUID().uuidString
    private static let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)

    /// SwiftPM can swallow stdout from a successful XCTest. Keep the trace
    /// opt-in, in a fresh directory under .build, and limited to fixed samples.
    private func record(_ row: String) throws {
        guard ProcessInfo.processInfo.environment["NEWSBAR_PANEL_TRACE"] == "1" else { return }
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/panel-probe-\(Self.traceID)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = try XCTUnwrap(row.split(separator: " ").dropFirst().first)
        try Data((row + "\n").utf8).write(to: folder.appendingPathComponent("\(name).txt"), options: .withoutOverwriting)
    }

    private struct Sample: Sendable {
        let id: String
        var question = ReaderSearchPanelProbeTests.query
        var title = ReaderSearchPanelProbeTests.title
        var quote = ReaderSearchPanelProbeTests.cause
        var point: String?
        var length = 500
        var quota = true
        var model = "fixture-model"
        var empty = false
        var readFailure = false
        var preface = ""
        var publishedAt: Date? = nil

        // Exactly `length` Swift Characters. Only neutral padding varies for the
        // length pairs. The mixed-page cases add a separate sentence before the quote.
        var body: String {
            let suffix = String(repeating: "附录列出公开材料的编排方式及文档目录。", count: 50)
            return String((preface + quote + suffix).prefix(length))
        }

        var json: String {
            if empty { return #"{"points":[],"conflicts":[]}"# }
            return """
            {"points":[{"text":"\(point ?? quote)","evidence":[{"index":1,"quote":"\(quote)"}]}],"conflicts":[]}
            """
        }
    }

    private struct Observation {
        let diagnostics: ReaderAutoSearchDiagnostics
        let point: ReaderAutoSearchSummary.Point?
    }

    /// Exercise real intent, candidate admission, page selection, evidence
    /// adoption, parse, validation and service completion. Only I/O is replaced.
    private func replay(_ sample: Sample) async throws -> Observation {
        XCTAssertTrue(TestIsolation.isActive)
        XCTAssertEqual(sample.body.count, sample.length)
        let deps = ReaderAutoSearchDependencies(
            authorize: { .granted(epoch: 7) },
            networkAvailable: { true },
            localSearch: { _ in
                (1...16).map {
                    ReaderAutoSearchLocalResult(id: "local-\($0)", title: Self.localSentinel, kind: .news)
                }
            },
            search: { _, _, ticket in
                _ = ticket.consume()
                let hit = SearchHit(
                    url: "https://fixture.example/article", title: sample.title,
                    snippet: "", publishedAt: sample.publishedAt,
                    provider: .tavily, providerRank: 1
                )
                return SearchBatch(hits: [hit], providers: [.tavily], attempts: 1, failovers: 0, fetchedAt: Self.fixedNow)
            },
            read: { hit in
                if sample.readFailure { return .failed(.timeout) }
                return .document(ResearchDocument(
                    url: hit.url, title: hit.title, text: sample.body,
                    publishedAt: sample.publishedAt,
                    fetchedAt: Self.fixedNow, source: .direct
                ))
            },
            summarize: { request in
                let prompt = request.messages.map(\.content).joined()
                XCTAssertFalse(prompt.contains(Self.localSentinel))
                XCTAssertTrue(prompt.contains(sample.quote))
                return AIChatResponse(text: sample.json, truncated: false)
            },
            canDispatchSummary: { sample.quota },
            searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            language: .zh,
            model: sample.model,
            now: { Self.fixedNow }
        )
        let service = ReaderAutoSearchService(dependencies: deps)
        var events: [ReaderAutoSearchEvent] = []
        for await event in service.run(query: sample.question) { events.append(event) }
        let locals = events.compactMap { event -> Int? in
            guard case .local(let batch) = event else { return nil }
            return batch.items.count
        }
        let summaries = events.compactMap { event -> ReaderAutoSearchSummary? in
            guard case .summary(let value) = event else { return nil }
            return value
        }
        let completion = try XCTUnwrap(events.last.flatMap { event -> ReaderAutoSearchCompletion? in
            guard case .ended(.completed(let end)) = event else { return nil }
            return end
        }, sample.id)
        let d = completion.diagnostics
        let point = summaries.first?.points.first
        try record("PANEL \(sample.id) | search=\(d.searchDispatches) candidates=\(d.candidateCount) "
            + "reads=\(d.readDispatches) pages=\(d.pageCount) adopted=\(d.adoptedCount) "
            + "model=\(d.summaryDispatches) outcome=\(d.summaryOutcome.rawValue) "
            + "notes=\(d.notes.map(\.rawValue).joined(separator: ",")) point=\(point?.text ?? "—")")
        XCTAssertEqual(locals, [16], sample.id)
        XCTAssertLessThanOrEqual(summaries.count, 1, sample.id)
        XCTAssertEqual(completion.producedSummary, point != nil, sample.id)
        XCTAssertEqual(d.summaryOutcome == .success, point != nil, sample.id)
        XCTAssertLessThanOrEqual(d.searchDispatches, 6, sample.id)
        XCTAssertLessThanOrEqual(d.readDispatches, 5, sample.id)
        XCTAssertLessThanOrEqual(d.summaryDispatches, 2, sample.id)
        if let point {
            XCTAssertEqual(point.evidence, [1], sample.id)
            XCTAssertEqual(point.quotes, [sample.quote], sample.id)
            XCTAssertTrue(sample.body.contains(sample.quote), sample.id)
        }
        return Observation(diagnostics: d, point: point)
    }

    @MainActor
    func testSixteenLocalHitsArePossibleBeforeAnySubmit() throws {
        let model = QuickSearchModel()
        let rows = (1...16).map {
            NewsItem(title: "苹果 AI 第 \($0) 篇样文", url: "https://local.example/\($0)", source: .weibo)
        }
        model.searchLocal(query: Self.query, newsItems: rows, readingHistory: [], archiveEntries: [])
        XCTAssertEqual(model.localSnapshot.primaryRows.count, 16)
        XCTAssertTrue(model.webHits.isEmpty)
        try record("PANEL L0 | local=\(model.localSnapshot.primaryRows.count) manualWeb=\(model.webHits.count)")
    }

    func testSubmittedTopicWithQuotedCause() async throws {
        let result = try await replay(Sample(id: "A1"))
        XCTAssertEqual(result.point?.text, Self.cause)
        XCTAssertEqual(result.diagnostics.summaryDispatches, 1)
    }

    func testQuestionAndAliasPairs() async throws {
        for sample in [
            Sample(id: "A2", question: "苹果 AI 为什么延期？"),
            Sample(id: "A3", question: "苹果 AI 语音功能为什么延期？"),
            Sample(id: "A4", question: "苹果AI"),
            Sample(id: "A5", question: "苹果 AI 有哪些新进展？"),
            Sample(id: "A6", title: "Apple Intelligence 语音功能延期"),
            Sample(id: "A7", title: "苹果智能语音功能延期"),
            Sample(id: "A8", quote: "Apple Intelligence 语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。"),
            Sample(id: "A9", title: "苹果发布新款手机保护壳", quote: "苹果发布新款手机保护壳，首批提供五种颜色。"),
            Sample(id: "A10", title: "其他厂商 AI 语音功能延期", quote: "其他厂商 AI 语音功能延期，预计下月继续测试。"),
            Sample(id: "A11", question: "苹果 AI 有哪些新进展"),
            Sample(id: "A12", question: "苹果 AI 新进展"),
            Sample(id: "A13", question: "苹果 AI 最新消息"),
            Sample(id: "A14", question: "苹果 AI 有哪些新进展？", title: "苹果 AI 新进展：语音功能延期"),
            Sample(id: "A15", question: "苹果 AI 有哪些新进展？", title: "苹果 AI 新进展：语音功能延期",
                   quote: "苹果 AI 新进展：语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。"),
        ] {
            let observed = try await replay(sample)
            if ["A9", "A10"].contains(sample.id) {
                XCTAssertEqual(observed.diagnostics.readDispatches, 0, sample.id)
                XCTAssertNil(observed.point, sample.id)
            }
            if sample.id == "A13" {
                XCTAssertEqual(observed.diagnostics.adoptedCount, 0, sample.id)
                XCTAssertEqual(observed.diagnostics.summaryDispatches, 0, sample.id)
                XCTAssertNil(observed.point, sample.id)
            }
            if ["A5", "A6", "A8", "A11", "A12", "A14"].contains(sample.id) {
                XCTAssertEqual(observed.diagnostics.adoptedCount, 1, sample.id)
                XCTAssertEqual(observed.diagnostics.summaryDispatches, 1, sample.id)
                XCTAssertNotNil(observed.point, sample.id)
            }
            if observed.point != nil {
                XCTAssertEqual(observed.diagnostics.summaryDispatches, 1, sample.id)
            }
        }
    }

    /// Bypass only the previous gates to distinguish "not retrieved" from
    /// "not adopted" and "not supported". This is NOT a second service run.
    func testWhichGateWouldStillRejectAnAlreadyFetchedSource() throws {
        let english = "Apple Intelligence 语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。"
        for sample in [
            Sample(id: "F1", question: "苹果 AI 有哪些新进展？"),
            Sample(id: "F2", title: "Apple Intelligence 语音功能延期", quote: english),
            Sample(id: "F3", title: "苹果 AI（Apple Intelligence）语音功能延期", quote: english),
            Sample(id: "F4", title: "苹果 AI（Apple Intelligence）语音功能延期",
                   quote: "苹果 AI（Apple Intelligence）语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。"),
            Sample(id: "F5", title: "苹果 AI 语音功能延期", quote: "苹果发布新款手机保护壳，首批提供五种颜色。"),
            Sample(id: "F6", question: "苹果 AI 为什么延期？"),
            Sample(id: "F7", question: "苹果 AI 有哪些新进展？", quote: "其他厂商 AI 语音功能延期，预计下月继续测试。"),
        ] {
            let policy = ReaderAutoSearchRelevance(query: sample.question)
            let source = AISearchSource(index: 1, url: "https://fixture.example/article",
                                        title: sample.title, text: sample.body)
            let result = ReaderAutoSearchSummaryBuilder.validate(
                payload: try XCTUnwrap(ReaderAutoSearchSummaryBuilder.parse(sample.json)),
                sources: [source], language: .zh, question: sample.question, leadTitle: sample.title
            )
            try record("PANEL \(sample.id) | title=\(policy.classify(sample.title)) "
                + "body=\(policy.classify(sample.body)) points=\(result.points.count) "
                + "notes=\(result.notes.map(\.rawValue).joined(separator: ","))")
            if sample.id == "F6" { XCTAssertEqual(result.points.count, 1) }
            if sample.id == "F5" || sample.id == "F7" {
                XCTAssertEqual(policy.classify(sample.body), .offTopic, sample.id)
            }
        }
    }

    /// Change only the hit title between G1 and G2. Keep the unrelated
    /// sentence intact, even when the pre-recorded response quotes it exactly.
    func testSubjectMismatchAcrossTheService() async throws {
        for sample in [
            Sample(id: "G1", question: Self.progress, quote: Self.other),
            Sample(id: "G2", question: Self.progress, title: Self.progressTitle, quote: Self.other),
            Sample(id: "G3", question: Self.progress, title: Self.progressTitle,
                   quote: "其他厂商 AI 语音功能延期，预计下月继续联调。"),
            Sample(id: "G4", title: Self.progressTitle, quote: Self.other),
            Sample(id: "G5", question: Self.progress, title: "其他厂商 AI 语音功能延期测试", quote: Self.other),
        ] {
            let result = try await replay(sample)
            XCTAssertEqual(result.diagnostics.adoptedCount, 0, sample.id)
            XCTAssertEqual(result.diagnostics.summaryDispatches, 0, sample.id)
            XCTAssertNil(result.point, sample.id)
            if sample.id == "G5" {
                XCTAssertEqual(result.diagnostics.candidateCount, 0, sample.id)
                XCTAssertEqual(result.diagnostics.readDispatches, 0, sample.id)
            }
        }
    }

    func testTokenBoundariesAndMockupWording() async throws {
        for sample in [
            Sample(id: "H1", title: "苹果 AI（Apple Intelligence）语音功能延期"),
            Sample(id: "H2", title: "苹果 AI （Apple Intelligence）语音功能延期"),
            Sample(id: "H3", title: "苹果 AI 语音功能延期，文字工具仍按原计划开放",
                   point: "语音功能延期，是因为多语言识别测试还没完成。文字工具不受影响，仍按原计划开放。"),
            Sample(id: "H4", title: "苹果 AI 语音功能延期，文字工具仍按原计划开放",
                   point: "语音功能延期，是因为多语言识别测试尚未完成。文字工具仍按原计划开放。"),
            Sample(id: "H5", title: "苹果 AI 语音功能延期，文字工具仍按原计划开放",
                   point: "语音功能延期的原因是多语言识别测试尚未完成。"),
            Sample(id: "H6", title: "苹果 AI 语音功能延期，文字工具仍按原计划开放",
                   point: "苹果 AI 语音功能延期，文字工具仍按原计划开放。"),
            Sample(id: "H7", title: Self.previewTitle,
                   point: "语音功能延期，是因为多语言识别测试还没完成。文字工具仍按原计划开放。"),
            Sample(id: "H8", title: Self.previewTitle,
                   point: "语音功能延期，是因为多语言识别测试尚未完成。文字工具不受影响，仍按原计划开放。"),
            Sample(id: "H9", title: Self.previewTitle, point: Self.previewPoint),
        ] {
            let result = try await replay(sample)
            if sample.id == "H6" { XCTAssertNil(result.point, "The lead headline is not an answer") }
            if sample.id == "H1" { XCTAssertEqual(result.point?.text, Self.cause) }
            if sample.id == "H2" { XCTAssertEqual(result.point?.text, Self.cause) }
            if sample.id == "H8" { XCTAssertNil(result.point, "未说明其他影响时不可写成“不受影响”") }
            if sample.id == "H9" {
                XCTAssertEqual(result.point?.text, Self.previewPoint)
                XCTAssertEqual(result.point?.quotes, [Self.cause])
            }
        }
    }

    func testStrictTimeWindowDatedControls() async throws {
        let question = "苹果 AI 本周有哪些新进展？"
        let dated = try await replay(Sample(
            id: "A13P", question: question,
            publishedAt: Self.fixedNow.addingTimeInterval(-3_600)
        ))
        XCTAssertEqual(dated.diagnostics.adoptedCount, 1)
        XCTAssertEqual(dated.diagnostics.summaryDispatches, 1)
        XCTAssertNotNil(dated.point)

        let undated = try await replay(Sample(id: "A13U", question: question))
        XCTAssertEqual(undated.diagnostics.adoptedCount, 0)
        XCTAssertEqual(undated.diagnostics.summaryDispatches, 0)
        XCTAssertNil(undated.point)

        let expired = try await replay(Sample(
            id: "A13E", question: question,
            publishedAt: Self.fixedNow.addingTimeInterval(-15 * 86_400)
        ))
        XCTAssertEqual(expired.diagnostics.adoptedCount, 0)
        XCTAssertEqual(expired.diagnostics.summaryDispatches, 0)
        XCTAssertNil(expired.point)
    }

    /// Even an otherwise on-topic article can mention another company's delay.
    /// The quoted sentence, not the preceding paragraph, must support the answer.
    func testMixedPageCannotLendItsSubjectToAnotherCompany() async throws {
        let introduction = "苹果 AI 本周更新了进度表。"
        for sample in [
            Sample(id: "J1", quote: Self.cause, preface: introduction),
            Sample(id: "J2", quote: "其他厂商 AI 语音功能延期的原因是多语言识别测试尚未完成，文字工具仍按原计划开放。",
                   preface: introduction),
            Sample(id: "J3", quote: "其他厂商 AI 语音功能延期，多语言识别测试尚未完成，文字工具仍按原计划开放。",
                   preface: introduction),
        ] {
            let result = try await replay(sample)
            if sample.id == "J1" {
                XCTAssertEqual(result.point?.text, Self.cause)
            } else {
                XCTAssertNil(result.point, sample.id)
                if sample.id == "J2" {
                    XCTAssertGreaterThan(result.diagnostics.readDispatches, 0, sample.id)
                }
            }
        }
    }

    func testBodyLengthPairsWithIdenticalEvidence() async throws {
        for length in [199, 200, 399, 400] {
            let result = try await replay(Sample(id: "B\(length)", length: length))
            XCTAssertEqual(result.diagnostics.candidateCount, 1)
            if length == 400 { XCTAssertEqual(result.point?.text, Self.cause) }
        }
    }

    func testTitleAndWordingPairs() async throws {
        for sample in [
            Sample(id: "C1", title: Self.cause),
            Sample(id: "C2", point: "苹果 AI 语音功能延期。"),
            Sample(id: "C3", point: "多语言识别测试尚未完成，文字工具仍按原计划开放。"),
            Sample(id: "C4", point: "苹果 AI 语音功能推迟上线，是因为多语种识别尚未测完。"),
            Sample(id: "C5", point: "苹果 AI 语音功能延期的原因是供应商停止供货。"),
            Sample(id: "C6", question: "苹果 AI 语音功能为什么延期？", point: "多语言识别测试尚未完成。"),
            Sample(id: "C7", question: "苹果 AI 语音功能为什么延期？", point: "苹果 AI 语音功能延期的原因是多语言识别测试尚未完成。"),
        ] {
            let result = try await replay(sample)
            if sample.id == "C1" || sample.id == "C2" {
                XCTAssertNil(result.point)
                XCTAssertEqual(result.diagnostics.summaryDispatches, 1)
                XCTAssertTrue(result.diagnostics.notes.contains(.noIncrement))
            }
            if sample.id == "C5" { XCTAssertNil(result.point, "Do not invent a supply disruption") }
        }
    }

    func testMissingSummaryHasDistinctReasonsAndBoundedCost() async throws {
        let noModel = try await replay(Sample(id: "D1", model: ""))
        XCTAssertEqual(noModel.diagnostics.readDispatches, 0)
        XCTAssertEqual(noModel.diagnostics.summaryDispatches, 0)
        let quota = try await replay(Sample(id: "D2", quota: false))
        XCTAssertTrue(quota.diagnostics.notes.contains(.summaryQuota))
        XCTAssertEqual(quota.diagnostics.summaryDispatches, 0)
        let empty = try await replay(Sample(id: "D3", empty: true))
        XCTAssertEqual(empty.diagnostics.summaryOutcome, .noInsight)
        XCTAssertEqual(empty.diagnostics.summaryDispatches, 1)
        let timeout = try await replay(Sample(id: "D4", readFailure: true))
        XCTAssertNil(timeout.point)
        XCTAssertEqual(timeout.diagnostics.summaryDispatches, 0)
    }

    func testPriceGuardAndAddedInformation() async throws {
        let query = "美国电脑价格同比上涨 10.5%"
        for (id, quote) in [
            ("E1", "美国电脑价格同比上涨 10.5%，进口零部件关税推高了整机成本。"),
            ("E2", "美国电脑价格同比上涨 35.5%，进口零部件关税推高了整机成本。"),
            ("E3", "美国电脑价格环比上涨 10.5%，进口零部件关税推高了整机成本。"),
        ] {
            let result = try await replay(Sample(id: id, question: query, title: query, quote: quote))
            if id == "E1" {
                XCTAssertEqual(result.point?.text, quote)
            } else {
                XCTAssertNil(result.point)
                XCTAssertTrue(result.diagnostics.notes.contains(.metricMismatch))
                XCTAssertEqual(result.diagnostics.summaryDispatches, 0)
            }
        }
        // Reuse the reported wording as invented inputs, not as a recovered
        // article. A different statistic is not evidence for the stated price.
        let average = try await replay(Sample(
            id: "E4", question: query, title: query, quote: "美国 PC 平均销售价格同比上涨 35.5%。"
        ))
        XCTAssertNil(average.point, "E4")
        XCTAssertEqual(average.diagnostics.summaryDispatches, 0, "E4")
        let stocks = try await replay(Sample(
            id: "E5", question: query, title: "美国股市双周展望", quote: "美国股市双周展望，银行板块交易量连续五日上涨。"
        ))
        XCTAssertEqual(stocks.diagnostics.candidateCount, 0, "E5")
        XCTAssertEqual(stocks.diagnostics.readDispatches, 0, "E5")
        XCTAssertNil(stocks.point, "E5")

        // Same number, same direction, same period: a price index is not an
        // average selling price. The same index with a new cause is answerable.
        let indexQuery = "美国电脑价格指数同比上涨 10.5%"
        let averagePrice = try await replay(Sample(
            id: "E6", question: indexQuery, title: indexQuery,
            quote: "美国 PC 平均售价同比上涨 10.5%，进口零部件关税推高了整机成本。"
        ))
        XCTAssertNil(averagePrice.point, "E6")
        XCTAssertEqual(averagePrice.diagnostics.summaryDispatches, 0, "E6")
        XCTAssertTrue(averagePrice.diagnostics.notes.contains(.metricMismatch), "E6")
        let sameIndex = try await replay(Sample(
            id: "E7", question: indexQuery, title: indexQuery,
            quote: "美国电脑价格指数同比上涨 10.5%，进口零部件关税推高了整机成本。"
        ))
        XCTAssertNotNil(sameIndex.point, "E7")
    }

    /// Measure wrap opportunities, not pixels in a SwiftUI screenshot. CoreText
    /// needs no NSWindow; a system-font measurement cannot verify Liquid Glass.
    func testProposedTypeScaleLeavesTwoFullResultRows() throws {
        let summary = "语音功能延期，是因为多语言识别测试还没完成。文字工具不受影响，仍按原计划开放。"
        let headline = "苹果 AI 语音功能延期，文字工具仍按原计划开放"
        func lines(_ text: String, size: CGFloat, width: CGFloat) throws -> Int {
            let font = try XCTUnwrap(CTFontCreateUIFontForLanguage(.system, size, "zh-Hans" as CFString))
            let attributed = NSAttributedString(
                string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            let typesetter = CTTypesetterCreateWithAttributedString(attributed)
            var start = 0
            var count = 0
            while start < attributed.length {
                let take = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
                guard take > 0 else { throw CocoaError(.formatting) }
                start += take
                count += 1
            }
            return count
        }
        func measure(_ text: String, at width: Int, prefix: String) throws {
            let usable = CGFloat(width - 32)
            let summaryLines = try lines(text, size: 15, width: usable)
            let titleLines = try lines(headline, size: 13, width: usable)
            // 96 top area, 28 summary label/source, 24 paragraph gaps,
            // 32 results bar; each row has 16 metadata, 4 gap, 20 vertical inset.
            let used = 96 + 28 + 24 + 32 + 22 * summaryLines + 2 * (18 * titleLines + 40)
            try record("PANEL \(prefix)\(width) | text=\(Int(usable)) summaryLines=\(summaryLines) "
                + "titleLines=\(titleLines) budgetWithTwoRows=\(used)/450")
            XCTAssertLessThanOrEqual(summaryLines, 4)
            XCTAssertLessThanOrEqual(titleLines, 2)
            XCTAssertLessThanOrEqual(used, 450)
        }
        for width in [340, 360] {
            try measure(summary, at: width, prefix: "T")
            try measure(Self.previewPoint, at: width, prefix: "V")
        }
    }
}
