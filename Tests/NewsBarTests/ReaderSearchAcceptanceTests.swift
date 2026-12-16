import CryptoKit
import XCTest
@testable import NewsBar

/// §7.2 held-out bilingual acceptance data, locked before running. Only mock
/// I/O is used; the real ReaderAutoSearchService path runs unchanged.
private enum ReaderSearchHoldout {
    static let expectedSHA256 = "59a73be3bfe35d48afd377e3b76d957dbc94a0bd0796df3bddd3b29c68b96d48"

    static let raw = """
Z01|澄海港渡轮复航|澄海港渡轮复航|澄海港渡轮复航后，夜间班次改从东码头出发，乘客需在蓝色候船厅验票。
Z02|青屿图书馆为什么闭馆？|青屿图书馆临时闭馆|青屿图书馆临时闭馆的原因是西楼消防管线漏水，预约读者可在南门归还图书。
Z03|松岳相机 K8 对焦升级|松岳相机 K8 对焦升级|松岳相机 K8 对焦升级新增飞鸟追踪模式，用户可用机身侧键切换识别目标。
Z04|溪桥步道开放|溪桥步道开放|溪桥步道开放后，骑行者须从北坡入口进入，南侧木桥仅供步行游客使用。
Z05|林野客车 E6 交付|林野客车 E6 开始交付|林野客车 E6 开始交付，首批车辆将用于机场接驳，车厢后部设有行李架。
Z06|蓝杉耳机 R5 降噪|蓝杉耳机 R5 降噪更新|蓝杉耳机 R5 降噪更新加入风噪识别，骑行模式下仍会保留周围的警报声。
Z07|云帆剧院音乐季|云帆剧院音乐季将在秋天开幕。|云帆剧院音乐季将在秋天开幕。
Z08|琥珀电车新线|琥珀电车新线开始载客试运行。|琥珀电车新线开始载客试运行。
Z09|墨河相机 P6 召回|墨河相机 P6 召回通报|墨河相机 P6 的竞品因电池触点松动宣布召回，厂方将免费更换电池仓。
Z10|银桦耳机 T8 维修|银桦耳机 T8 维修公告|银桦耳机 T9 的维修范围扩大至北部地区，用户可免费更换充电盒。|=|银桦耳机 T8 公布维修流程。
Z11|白沙港货运量|白沙港货运量公布|白沙港货运量同比增加 18%，新增货源主要来自沿海工厂的机械设备。|白沙港货运量同比增加 8%，新增货源主要来自沿海工厂的机械设备。
Z12|雨海快线通车|雨海快线通车时间调整|雨海快线可能推迟通车，运营方将在隧道验收后公布具体日期。|雨海快线确定推迟通车，运营方将在隧道验收后公布具体日期。
E01|Northmere ferry service|Northmere ferry service resumes|Northmere ferry service resumes with evening sailings from the east pier and a ticket desk inside the old customs hall.
E02|Why did Redpine Museum close?|Redpine Museum closes temporarily|Redpine Museum closed because a pipe burst above the main gallery and water reached the storage rooms below.
E03|Cedarcam Q7 autofocus update|Cedarcam Q7 autofocus update|The Cedarcam Q7 autofocus update adds bird tracking and lets photographers switch subjects with a button on the lens.
E04|Brightvale trail opening|Brightvale trail opening|The Brightvale trail opening brings a separate entrance for cyclists while the wooden bridge remains reserved for pedestrians.
E05|Stonebird H4 bus deliveries|Stonebird H4 bus deliveries begin|Stonebird H4 bus deliveries begin with airport shuttles equipped with luggage racks and a boarding ramp near the rear door.
E06|Snowfern V3 battery replacement|Snowfern V3 battery replacement|The Snowfern V3 battery replacement program includes prepaid shipping and a loan unit for customers in remote districts.
E07|Amberwick theatre festival|The Amberwick theatre festival will open in autumn.|The Amberwick theatre festival will open in autumn.
E08|Pinecliff tram line|The Pinecliff tram line has begun passenger trials.|The Pinecliff tram line has begun passenger trials.
E09|Lakegrove K3 camera recall|Lakegrove K3 camera recall notice|A rival of the Lakegrove K3 camera announced a recall because its battery latch can loosen during transport.
E10|Frostbell N5 repairs|Frostbell N5 repairs announced|Frostbell N6 repairs now include replacement charging cases for customers in northern districts.|=|Frostbell N5 repairs were announced at the meeting.
E11|Westmarsh port cargo volume|Westmarsh port cargo volume released|Westmarsh port cargo volume rose by 16% as local factories shipped more machine parts by sea.|Westmarsh port cargo volume rose by 6% as local factories shipped more machine parts by sea.
E12|Elmshore rail opening|Elmshore rail opening date|The Elmshore rail opening may be delayed until the tunnel passes its final safety inspection.|The Elmshore rail opening will be delayed until the tunnel passes its final safety inspection.
"""

    struct Sample: Sendable {
        let id: String
        let query: String
        let title: String
        let quote: String
        let point: String
        let intro: String
        let expectedAnswer: Bool
        let language: AppLanguage
        let canonical: String

        var body: String {
            let filler = language == .zh
                ? "附：本文档索引列出公开资料的编排、栏目和版本记录，与上述事项无关。"
                : "Appendix: the document index lists public filing categories, archive dates and revision notes unrelated to the statement above. "
            var text = intro + quote
            if language == .en { text += " " }
            while text.count < 550 {
                text += filler
                if language == .en { text += " " }
            }
            return String(text.prefix(550))
        }
    }

    static let samples: [Sample] = {
        var result: [Sample] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count >= 4 else { continue }
            let id = parts[0]
            let query = parts[1]
            let title = parts[2]
            let quote = parts[3]
            var point = parts.count > 4 ? parts[4] : ""
            if point.isEmpty || point == "=" { point = quote }
            let intro = parts.count > 5 ? parts[5] : ""
            let expectedAnswer = (Int(id.dropFirst()) ?? 99) <= 6
            let language: AppLanguage = id.hasPrefix("Z") ? .zh : .en
            let canonical = [id, query, title, quote, point, intro, expectedAnswer ? "yes" : "no"]
                .joined(separator: "|")
            result.append(Sample(
                id: id, query: query, title: title, quote: quote, point: point,
                intro: intro, expectedAnswer: expectedAnswer, language: language,
                canonical: canonical
            ))
        }
        return result
    }()

    static var canonicalRecord: String {
        samples.map(\.canonical).joined(separator: "\n")
    }

    static var sha256: String {
        SHA256.hash(data: Data(canonicalRecord.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

private final class HoldoutLockedCounter: @unchecked Sendable {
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

@MainActor
private final class HoldoutDeliveryBox {
    var deliveries: [ReaderSearchDelivery] = []
}

@MainActor
final class ReaderSearchAcceptanceTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)
    private let localSentinel = "LOCAL_ONLY_HOLDOUT"

    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(ceil(fraction * Double(sorted.count))) - 1))
        return sorted[index]
    }

    private func jsonString(_ value: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [value], options: [])
        let text = String(decoding: data, as: UTF8.self)
        return String(text.dropFirst().dropLast())
    }

    func testLockedBilingual24OnBuiltInServicePath() async {
        await runAcceptance(mode: "builtin", useH2: false)
    }

#if NEWSBAR_AI_CORE
    func testLockedBilingual24OnH2AdapterPath() async {
        XCTAssertTrue(ReaderSearchHarnessAdapter.isAvailable,
                      "H2 acceptance must compile and run with the real AI Core bridge")
        await runAcceptance(mode: "h2", useH2: true)
    }
#endif

    private func runAcceptance(mode: String, useH2: Bool) async {
        XCTAssertEqual(ReaderSearchHoldout.samples.count, 24)
        XCTAssertEqual(ReaderSearchHoldout.sha256, ReaderSearchHoldout.expectedSHA256,
                       "locked canonical record changed before running")
        guard ReaderSearchHoldout.sha256 == ReaderSearchHoldout.expectedSHA256 else { return }

        var processed = 0
        var correctAnswered = 0
        var missedPositive = 0
        var negativeReturned = 0
        var negativeRejected = 0
        var totalSearchDispatches = 0
        var totalModelCalls = 0
        var maxSummaryDispatches = 0
        var leakedTotal = 0
        var missingTotal = 0
        var durations: [Double] = []

        for sample in ReaderSearchHoldout.samples {
            processed += 1
            let calls = HoldoutLockedCounter()
            let leaked = HoldoutLockedCounter()
            let missing = HoldoutLockedCounter()
            let payload = """
            {"points":[{"text":\(jsonString(sample.point)),"evidence":[{"index":1,"quote":\(jsonString(sample.quote))}]}],"conflicts":[]}
            """
            let local = (0..<16).map {
                ReaderAutoSearchLocalResult(id: "local-\($0)", title: self.localSentinel, kind: .news)
            }
            let hitURL = "https://fixture.example/article"
            let deps = ReaderAutoSearchDependencies(
                authorize: { .granted(epoch: 7) },
                networkAvailable: { true },
                localSearch: { _ in local },
                search: { _, _, ticket in
                    _ = ticket.consume()
                    return SearchBatch(
                        hits: [SearchHit(
                            url: hitURL, title: sample.title, snippet: "",
                            publishedAt: nil, provider: .tavily, providerRank: 1
                        )],
                        providers: [.tavily], attempts: 1, failovers: 0,
                        fetchedAt: self.fixedNow
                    )
                },
                read: { hit in
                    .document(ResearchDocument(
                        url: hit.url, title: hit.title, text: sample.body,
                        publishedAt: nil, fetchedAt: self.fixedNow, source: .direct
                    ))
                },
                summarize: { request in
                    calls.increment()
                    let prompt = request.messages.map(\.content).joined(separator: "\n")
                    if prompt.contains(self.localSentinel) { leaked.increment() }
                    if !prompt.contains(sample.quote) { missing.increment() }
                    return AIChatResponse(text: payload, truncated: false)
                },
                canDispatchSummary: { true },
                searchSettings: ReaderAutoSearchSearchSettings(
                    enabledProviders: [.tavily], automaticDailyLimit: 20
                ),
                language: sample.language,
                model: "holdout-fixture-model",
                now: { self.fixedNow }
            )
            let service = ReaderAutoSearchService(dependencies: deps)
            let runID = UUID()
            let deliveryBox = HoldoutDeliveryBox()
            let started = Date()
            var events: [ReaderAutoSearchEvent] = []
            if useH2 {
                let stream = await MainActor.run {
                    service.run(query: sample.query, runID: runID, onDelivery: { delivery in
                        deliveryBox.deliveries.append(delivery)
                    })
                }
                for await event in stream { events.append(event) }
            } else {
                for await event in service.run(query: sample.query) { events.append(event) }
            }
            let elapsed = Date().timeIntervalSince(started) * 1_000
            durations.append(elapsed)

            let deliveries = deliveryBox.deliveries
            let outerSummaries = events.compactMap { event -> ReaderAutoSearchSummary? in
                if case .summary(let value) = event { return value }
                return nil
            }
            let deliverySummaries = deliveries.compactMap { delivery -> ReaderAutoSearchSummary? in
                if case .complete(let summary) = delivery.kind { return summary }
                return nil
            }
            let deliveryEnded = deliveries.compactMap { delivery -> ReaderAutoSearchEnd? in
                if case .ended(let end) = delivery.kind { return end }
                return nil
            }
            let endedEvents = events.filter { event in
                if case .ended = event { return true }
                return false
            }
            let outerCompletions = events.compactMap { event -> ReaderAutoSearchCompletion? in
                if case .ended(.completed(let completion)) = event { return completion }
                return nil
            }
            XCTAssertEqual(endedEvents.count, 1, "\(sample.id): outer stream needs one terminal")
            guard let completion = outerCompletions.first, outerCompletions.count == 1 else {
                XCTFail("\(sample.id): missing or duplicate completed terminal")
                continue
            }
            let diagnostics = completion.diagnostics

            let summary: ReaderAutoSearchSummary?
            if useH2 {
                XCTAssertFalse(deliveries.isEmpty, "\(sample.id): H2 must use ordered delivery")
                XCTAssertTrue(outerSummaries.isEmpty,
                              "\(sample.id): outer summary must not replace delivery")
                XCTAssertEqual(deliveryEnded.count, 1, "\(sample.id): one delivered terminal")
                if let last = deliveries.last, case .ended = last.kind {
                    // Terminal is the final frame.
                } else {
                    XCTFail("\(sample.id): delivered terminal must be last")
                }
                if let ended = deliveryEnded.first {
                    guard case .completed = ended else {
                        XCTFail("\(sample.id): delivered terminal must be completed")
                        continue
                    }
                }
                let expectedCompleteCount = sample.expectedAnswer ? 1 : 0
                XCTAssertEqual(deliverySummaries.count, expectedCompleteCount,
                               "\(sample.id): delivered complete count")
                summary = deliverySummaries.last
                var validator = ReaderSearchDeliveryValidator(runID: runID, authorizationEpoch: 7)
                for delivery in deliveries {
                    XCTAssertEqual(validator.receive(delivery), .accepted, "\(sample.id)")
                }
                XCTAssertNil(validator.protocolError, "\(sample.id): delivery validation")
                XCTAssertNotNil(validator.terminalEnd, "\(sample.id): delivery terminal")
                if sample.expectedAnswer {
                    let frozenFrames = deliveries.filter { delivery in
                        if case .evidenceFrozen = delivery.kind { return true }
                        return false
                    }
                    XCTAssertEqual(frozenFrames.count, 1, "\(sample.id): one real freeze")
                    let frozenFrame = frozenFrames.first
                    let frozenIndex = deliveries.firstIndex { $0.seq == frozenFrame?.seq }
                    let completeIndex = deliveries.lastIndex { delivery in
                        if case .complete = delivery.kind { return true }
                        return false
                    }
                    let endedIndex = deliveries.count - 1
                    if let frozenIndex, let completeIndex {
                        XCTAssertLessThan(frozenIndex, completeIndex,
                                          "\(sample.id): freeze must precede complete")
                        XCTAssertLessThan(completeIndex, endedIndex,
                                          "\(sample.id): complete must precede ended")
                    } else {
                        XCTFail("\(sample.id): missing freeze or complete frame")
                    }
                    XCTAssertNotNil(validator.frozenSnapshot, "\(sample.id): frozen snapshot")
                    XCTAssertEqual(validator.frozenRevision, frozenFrame?.revision)
                    XCTAssertEqual(validator.completedSummary, summary)
                    if let frozen = validator.frozenSnapshot {
                        XCTAssertTrue(frozen.visibleEvidence?[1]?.contains(sample.quote) ?? false,
                                      "\(sample.id): frozen window must carry the original quote")
                    }
                } else {
                    XCTAssertNil(validator.completedSummary)
                    XCTAssertFalse(deliveries.contains { delivery in
                        switch delivery.kind {
                        case .verifiedUnit, .complete: return true
                        default: return false
                        }
                    }, "\(sample.id): negative sample must not publish a point")
                }
            } else {
                XCTAssertTrue(deliveries.isEmpty, "\(sample.id): builtin path must not use delivery")
                XCTAssertEqual(outerSummaries.count, sample.expectedAnswer ? 1 : 0,
                               "\(sample.id): builtin summary count")
                summary = outerSummaries.last
            }

            let point = summary?.points.first
            totalSearchDispatches += diagnostics.searchDispatches
            totalModelCalls += calls.current
            maxSummaryDispatches = max(maxSummaryDispatches, diagnostics.summaryDispatches)
            leakedTotal += leaked.current
            missingTotal += missing.current

            XCTAssertEqual(calls.current, diagnostics.summaryDispatches,
                           "\(sample.id): hidden model dispatch")
            XCTAssertLessThanOrEqual(diagnostics.summaryDispatches, 1,
                                     "\(sample.id): one summary dispatch at most")
            XCTAssertEqual(diagnostics.searchDispatches, 2,
                           "\(sample.id): original and preplanned expansion searches must both run")
            XCTAssertEqual(leaked.current, 0, "\(sample.id): local-only row leaked into prompt")
            XCTAssertEqual(missing.current, 0, "\(sample.id): locked quote missing from prompt")

            let outcome: String
            if sample.expectedAnswer {
                let validPositive = point != nil
                    && summary?.points.count == 1
                    && point?.text == sample.point
                    && point?.quotes == [sample.quote]
                    && point?.evidence == [1]
                    && summary?.conflicts.isEmpty == true
                    && summary?.sources.count == 1
                    && summary?.sources.first?.url == hitURL
                    && summary?.sources.first?.title == sample.title
                    && completion.producedSummary
                    && diagnostics.summaryOutcome == .success
                    && diagnostics.summaryDispatches == 1
                XCTAssertTrue(validPositive, "\(sample.id): wrong or incomplete positive answer")
                if validPositive {
                    correctAnswered += 1
                    outcome = "correct_answer"
                } else {
                    missedPositive += 1
                    outcome = point == nil ? "positive_missing" : "positive_wrong"
                }
            } else {
                let validNegative = point == nil
                    && summary == nil
                    && !completion.producedSummary
                    && diagnostics.summaryOutcome != .success
                XCTAssertTrue(validNegative, "\(sample.id): negative sample escaped rejection")
                if point != nil || summary != nil {
                    negativeReturned += 1
                    outcome = "negative_returned"
                } else {
                    negativeRejected += 1
                    outcome = "correct_reject"
                }
            }
            print("HOLDOUT \(mode) \(sample.id) lang=\(sample.language.rawValue) expected=\(sample.expectedAnswer ? "yes" : "no") "
                + "outcome=\(outcome) search=\(diagnostics.searchDispatches) summary=\(diagnostics.summaryDispatches) "
                + "calls=\(calls.current) candidates=\(diagnostics.candidateCount) adopted=\(diagnostics.adoptedCount) "
                + "state=\(diagnostics.summaryOutcome.rawValue) notes=\(diagnostics.notes.map(\.rawValue)) "
                + "ms=\(String(format: "%.2f", elapsed)) point=\(point?.text ?? "nil")")
        }
        let p50 = percentile(durations, 0.50)
        let p95 = percentile(durations, 0.95)
        print("HOLDOUT-GRID \(mode) correctAnswered=\(correctAnswered) missedPositive=\(missedPositive) "
            + "negativeReturned=\(negativeReturned) negativeRejected=\(negativeRejected) "
            + "searchDispatches=\(totalSearchDispatches) modelCalls=\(totalModelCalls) "
            + "maxSummaryDispatches=\(maxSummaryDispatches) leakedLocal=\(leakedTotal) "
            + "missingQuoteInPrompt=\(missingTotal) p50ms=\(String(format: "%.3f", p50)) "
            + "p95ms=\(String(format: "%.3f", p95))")
        XCTAssertEqual(processed, 24)
        XCTAssertEqual(correctAnswered, 12, "all 12 positives must answer correctly")
        XCTAssertEqual(missedPositive, 0, "no wrong positive answer may be tolerated")
        XCTAssertEqual(negativeReturned, 0, "negative holdout must never return an answer")
        XCTAssertEqual(negativeRejected, 12, "all 12 negatives must be rejected")
        XCTAssertEqual(totalSearchDispatches, 48)
        XCTAssertEqual(leakedTotal, 0, "local-only rows must never enter the prompt")
        XCTAssertEqual(missingTotal, 0, "the locked quote must stay in the prompt")
        XCTAssertLessThanOrEqual(maxSummaryDispatches, 1)
    }
}
