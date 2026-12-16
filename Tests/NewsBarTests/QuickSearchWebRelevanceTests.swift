import XCTest
@testable import NewsBar

/// Web-list relevance, freshness and source ordering for the reader's unified
/// search. Pure data only: no router, no network, no page fetch.
final class QuickSearchWebRelevanceTests: XCTestCase {
    private func hit(
        _ title: String,
        url: String,
        snippet: String = "",
        publishedAt: Date? = nil,
        provider: SearchProviderID = .tavily,
        rank: Int = 1
    ) -> SearchHit {
        SearchHit(
            url: url,
            title: title,
            snippet: snippet,
            publishedAt: publishedAt,
            provider: provider,
            providerRank: rank
        )
    }

    func testFunctionWordAndSubstringAreNotRelevance() {
        let topic = TopicFingerprint.prepare("苹果 Apple at Work 活动")
        // "network" is not "work"; the shared "at" is a function word.
        XCTAssertFalse(
            TopicFingerprint.isSearchRelevant(
                TopicFingerprint.prepare("Network security at Apple"),
                topic: topic
            )
        )
        // The English programme name alone is the entity.
        XCTAssertTrue(
            TopicFingerprint.isSearchRelevant(
                TopicFingerprint.prepare("Apple at Work"),
                topic: topic
            )
        )
        // One shared script is not the whole topic.
        XCTAssertFalse(
            TopicFingerprint.isSearchRelevant(
                TopicFingerprint.prepare("Apple 发布会"),
                topic: topic
            )
        )
    }

    func testWebCandidateMarksNetworkPageAsOffTopic() {
        let candidates = QuickSearchRanker.rankWebHits(
            [hit("Network security at Apple", url: "https://network.example/a", snippet: "enterprise network")],
            query: "苹果 Apple at Work 活动"
        )
        XCTAssertEqual(candidates.count, 1)
        XCTAssertFalse(candidates[0].isOnTopic)
    }

    func testCanonicalEnglishPageIsOnTopic() {
        let candidates = QuickSearchRanker.rankWebHits(
            [hit(
                "Apple at Work - 商务方案",
                url: "https://programme.example/apple-at-work",
                snippet: "Apple at Work 企业方案"
            )],
            query: "苹果 Apple at Work 活动"
        )
        XCTAssertEqual(candidates.count, 1)
        XCTAssertTrue(candidates[0].isOnTopic)
        XCTAssertGreaterThanOrEqual(candidates[0].relevance, 0.5)
    }

    func testFreshnessBreaksATieOnlyAfterRelevance() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fresh = hit(
            "iPhone 17 销量快讯",
            url: "https://fresh.example/a",
            snippet: "iPhone 17 销量 数据",
            publishedAt: now.addingTimeInterval(-3_600)
        )
        let stale = hit(
            "iPhone 17 销量周报",
            url: "https://stale.example/b",
            snippet: "iPhone 17 销量 数据",
            publishedAt: now.addingTimeInterval(-60 * 86_400)
        )

        let ranked = QuickSearchRanker.rankWebHits([stale, fresh], query: "iPhone 17 销量 数据", now: now)
        XCTAssertEqual(ranked.map(\.hit.url), [fresh.url, stale.url])
        XCTAssertEqual(ranked.first?.isOnTopic, true)
    }

    func testFirstPartyBreaksATieWithinTheSameAgeBucket() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let age = now.addingTimeInterval(-3_600)
        let official = hit(
            "iPhone 17 销量数据公布",
            url: "https://www.reuters.com/tech/iphone-17",
            snippet: "iPhone 17 销量 数据",
            publishedAt: age
        )
        let blog = hit(
            "iPhone 17 销量观察",
            url: "https://blog.example/iphone-17",
            snippet: "iPhone 17 销量 数据",
            publishedAt: age
        )

        let ranked = QuickSearchRanker.rankWebHits([blog, official], query: "iPhone 17 销量", now: now)
        XCTAssertEqual(ranked.first?.hit.url, official.url)
        XCTAssertEqual(ranked.first?.tier, .primary)
    }

    // MARK: - Automatic side-window admission

    func testAutomaticRelevanceRejectsRegionAndChangeVerbOnlyStory() {
        let relevance = ReaderAutoSearchRelevance(query: "美国电脑价格同比上涨 10.5%")

        // The reported failure: a US stock outlook shares only "美国" and the
        // generic change verb "上涨".
        XCTAssertFalse(relevance.matches("美国股市双周展望"))
        XCTAssertFalse(relevance.matches("美国股市双周展望：主要股指普遍上涨，市场情绪回暖"))
        XCTAssertFalse(relevance.matches("美国电脑价格同比上涨 12%"), "a different statistic must not stand in")
        XCTAssertFalse(relevance.matches("美国电脑价格同比下降 10.5%"), "the direction must agree")
        XCTAssertTrue(relevance.matches("美国电脑价格同比上涨 10.5%"))

        XCTAssertEqual(relevance.classify("美国股市双周展望"), .offTopic)
        XCTAssertEqual(
            relevance.classify("美国股市双周展望：标普500指数上涨12%"),
            .offTopic,
            "an unrelated page with a different number is not a metric mismatch"
        )
        XCTAssertEqual(
            relevance.classify("美国电脑价格同比上涨 35.5%"),
            .metricMismatch
        )
        XCTAssertEqual(
            relevance.classify("美国电脑价格环比上涨 10.5%"),
            .metricMismatch,
            "an explicit different basis on the same number is a data disagreement"
        )
        XCTAssertEqual(
            relevance.classify("美国电脑价格今日上涨 10.5%"),
            .relevant,
            "ordinary day granularity is not a basis conflict"
        )
        XCTAssertEqual(
            relevance.classify("美国电脑价格同比上涨 10.5%，环比上涨 0.8%"),
            .relevant,
            "the asked number plus a differently-based background stays usable"
        )
    }

    func testAutomaticRelevanceKeepsAliasesAndScriptVariants() {
        let relevance = ReaderAutoSearchRelevance(query: "美国电脑价格同比上涨 10.5%")

        // "PC" is the same object as "电脑"; traditional text is the same text.
        XCTAssertTrue(relevance.matches("美国 PC 价格同比上涨 10.5%"))
        XCTAssertTrue(relevance.matches("美國電腦價格同比上漲 10.5%"))
        XCTAssertTrue(relevance.matches("US computer prices rose 10.5% year over year"))
        XCTAssertTrue(ReaderAutoSearchRelevance(query: "电脑").matches("PC"))

        // "US"/"USA" are not anchors on their own.
        let english = ReaderAutoSearchRelevance(
            query: "US computer prices rose 10.5% year over year"
        )
        XCTAssertFalse(english.matches("US stocks rise 10.5%"))
    }

    func testAnotherModelInTheSameSeriesIsNotOnTopic() {
        let relevance = ReaderAutoSearchRelevance(query: "iPhone 17 销量")

        XCTAssertFalse(relevance.matches("iPhone 销量同比增长"))
        XCTAssertTrue(relevance.matches("iPhone17 销量同比增长"))
        XCTAssertFalse(relevance.matches("iPhone 16 销量同比增长 18%"))
        XCTAssertEqual(relevance.classify("iPhone 16 销量同比增长 18%"), .offTopic)
        XCTAssertTrue(relevance.matches("iPhone 17 销量同比增长 18%"))
    }

    func testAutomaticClassificationDistinguishesObjectFromBasis() {
        let policy = ReaderAutoSearchRelevance(query: "美国电脑价格同比上涨 10.5%")
        XCTAssertEqual(policy.classify("PC 销量同比增长百分之十点五"), .metricMismatch)
        XCTAssertEqual(policy.classify("PC 价格环比上涨0.8%"), .metricMismatch)
        XCTAssertEqual(policy.classify("PC 价格同比上涨10.5%，另作背景：环比下降0.8%"), .relevant)
        XCTAssertEqual(policy.classify("PC 价格一季度同比上涨百分之十点五"), .relevant)
        XCTAssertFalse(ReaderAutoSearchRelevance(query: "USA prices rise").matches("USA prices rise"))
    }

    func testReprintsDoNotConsumeIndependentCandidateSlots() {
        var pool = ReaderAutoSearchAggregator.CandidatePool(limit: 24, maxPerDomain: 2)
        let copies = (1...50).map {
            hit("iPhone 17 销量数据公布", url: "https://copy\($0).example/a",
                snippet: "iPhone 17 销量同比增长百分之十八，市场份额提升")
        }
        let independent = hit("iPhone 17 欧洲销量追踪", url: "https://other.example/b",
                              snippet: "本周渠道数据按地区拆分")
        let policy = ReaderAutoSearchRelevance(query: "iPhone 17 销量")
        XCTAssertTrue(pool.insert(copies + [independent], policy: policy, localURLs: []))
        XCTAssertEqual(pool.hits.map(\.url), [copies[0].url, independent.url])
    }

    func testAutomaticRelevanceKeepsOneSideOfAComparison() {
        let relevance = ReaderAutoSearchRelevance(query: "iPhone 17 vs Galaxy S24 哪个好")

        XCTAssertTrue(relevance.matches("Galaxy S24 同价位销量排名第二"))
        XCTAssertTrue(relevance.matches("iPhone 17 首周销量数据公布"))
        XCTAssertFalse(relevance.matches("今天新能源车发布会现场"))
    }

    func testAutomaticRelevanceRespectsAnExplicitYear() {
        let relevance = ReaderAutoSearchRelevance(query: "2026 新能源车 销量")

        XCTAssertFalse(relevance.matches("2025年新能源车销量同比增长"))
        XCTAssertTrue(relevance.matches("2026年新能源车销量同比增长"))
    }

    func testAutomaticAdmissionDropsAnUnrelatedBatch() {
        let relevance = ReaderAutoSearchRelevance(query: "美国电脑价格同比上涨 10.5%")
        let ranked = QuickSearchRanker.rankWebHits(
            [
                hit(
                    "美国股市双周展望",
                    url: "https://market.example/a",
                    snippet: "美股主要指数普遍上涨，市场情绪回暖"
                ),
                hit(
                    "国际油价周报",
                    url: "https://oil.example/b",
                    snippet: "原油价格波动，交易员关注库存"
                ),
            ],
            query: "美国电脑价格同比上涨 10.5%",
            admission: .automatic(relevance)
        )

        XCTAssertTrue(ranked.allSatisfy { !$0.isOnTopic })
        XCTAssertTrue(QuickSearchRanker.admitAutomaticCandidates(ranked).isEmpty)
    }

    func testAutomaticAdmissionKeepsOneRepresentativeForAReprint() {
        let title = "iPhone 17 销量数据公布"
        let snippet = "iPhone 17 销量同比增长百分之十八，市场份额提升"
        let original = hit(title, url: "https://one.example/a", snippet: snippet)
        let copy = hit(title, url: "https://two.example/a", snippet: snippet)
        let relevance = ReaderAutoSearchRelevance(query: "iPhone 17 销量")

        let ranked = QuickSearchRanker.rankWebHits(
            [original, copy],
            query: "iPhone 17 销量",
            admission: .automatic(relevance)
        )
        XCTAssertEqual(ranked.count, 2)
        XCTAssertNotNil(ranked.first(where: { $0.duplicateOf != nil }))

        let admitted = QuickSearchRanker.admitAutomaticCandidates(ranked)
        XCTAssertEqual(admitted.count, 1, "one document keeps one representative")
        XCTAssertNil(admitted.first?.duplicateOf)
    }

    // MARK: - Model extraction

    func testMeasuredQuantityIsNotAProductModel() {
        let intent = analyze("iPhone 17 销量同比增长 10.5%")

        XCTAssertEqual(intent.models.map { $0.lowercased() }, ["iphone 17"])
        XCTAssertFalse(intent.isComparison)
        XCTAssertTrue(intent.comparisonSides.isEmpty)
        XCTAssertEqual(intent.kind, .number)
    }

    func testLongDigitRunsAndUnitsDoNotBecomeModels() {
        let longDigits = "iPhone 17 销量 " + String(repeating: "9", count: 180) + "%"
        XCTAssertEqual(
            ReaderAutoSearchIntentDetector.productModels(in: longDigits),
            ["iPhone 17"]
        )
        XCTAssertTrue(
            ReaderAutoSearchIntentDetector.productModels(in: "美国电脑价格同比上涨 10.5%").isEmpty
        )
        XCTAssertTrue(
            ReaderAutoSearchIntentDetector.productModels(in: "销量 10 万台").isEmpty
        )
        XCTAssertTrue(ReaderAutoSearchIntentDetector.productModels(in: "Apple 2026").isEmpty)
        XCTAssertTrue(ReaderAutoSearchIntentDetector.productModels(in: "Apple 20%").isEmpty)
        XCTAssertTrue(ReaderAutoSearchIntentDetector.productModels(in: "小米15%").isEmpty)
        for text in ["Apple 20 %", "Apple20％", "小米15万台", "Apple 20 million", "Apple Q1"] {
            XCTAssertTrue(ReaderAutoSearchIntentDetector.productModels(in: text).isEmpty, text)
        }
    }

    func testModelSpacingAndFourDigitModelsSurvive() {
        let xiaomi = ReaderAutoSearchIntentDetector.productModels(in: "X Fold6 和 PC2545")
        XCTAssertEqual(xiaomi, ["X Fold6", "PC2545"])

        let comparison = ReaderAutoSearchIntentDetector.productModels(
            in: "iPhone 17 vs Galaxy S24"
        )
        XCTAssertEqual(comparison, ["iPhone 17", "Galaxy S24"])
        XCTAssertFalse(comparison.contains { $0.lowercased().hasPrefix("vs") })

        XCTAssertTrue(
            ReaderAutoSearchIntentDetector.productModels(in: "RTX 5090 性能").contains("RTX 5090")
        )
        XCTAssertTrue(
            ReaderAutoSearchIntentDetector.productModels(in: "PC 2545 价格").contains("PC 2545")
        )
    }

    func testCrossScriptModelsArePreserved() {
        let models = ReaderAutoSearchIntentDetector.productModels(in: "小米15 和 华为P70 对比")

        XCTAssertTrue(models.contains { $0.lowercased() == "小米15" })
        XCTAssertTrue(models.contains { $0.lowercased() == "华为p70" })
    }

    func testPhraseComparisonKeepsOnlyARealSide() {
        let oneRealSide = analyze("X Fold6 对比 价格")
        XCTAssertTrue(oneRealSide.isComparison)
        XCTAssertEqual(oneRealSide.comparisonSides, ["X Fold6"])

        let noRealSide = analyze("价格 对比 销量 增长 10.5%")
        XCTAssertTrue(noRealSide.isComparison)
        XCTAssertTrue(noRealSide.comparisonSides.isEmpty)
    }

    // MARK: - Subject-first automatic relevance

    func testAutomaticCandidateEvaluatesTitleAndSnippetSeparately() {
        let policy = ReaderAutoSearchRelevance(query: "苹果 AI 有哪些新进展？")
        var sides: Set<String> = []
        let glued = policy.evaluateCandidate(
            title: "Apple", snippet: "Intelligence 更新", coveredSides: &sides
        )
        XCTAssertEqual(glued.0, .offTopic)

        let washed = policy.evaluateCandidate(
            title: "其他厂商 AI 语音功能延期", snippet: "苹果 AI 语音功能更新", coveredSides: &sides
        )
        XCTAssertEqual(washed.0, .offTopic)

        let matched = policy.evaluateCandidate(
            title: "苹果 AI 语音功能延期", snippet: "多语言识别测试进展", coveredSides: &sides
        )
        XCTAssertEqual(matched.0, .relevant)
    }

    func testSubjectAndAliasBoundaries() {
        let policy = ReaderAutoSearchRelevance(query: "苹果 AI 有哪些新进展？")
        XCTAssertTrue(policy.matches("苹果 AI 语音功能延期"))
        XCTAssertTrue(policy.matches("苹果AI语音功能延期"))
        XCTAssertTrue(policy.matches("Apple Intelligence 语音功能延期"))
        XCTAssertTrue(policy.matches("苹果 AI （Apple Intelligence）语音功能延期"))
        XCTAssertFalse(policy.matches("其他厂商 AI 语音功能延期"))
        XCTAssertFalse(policy.matches("Pineapple Intelligence 语音功能延期"))
        XCTAssertFalse(policy.matches("苹果 AIO 语音功能延期"))
        XCTAssertFalse(policy.matches("apple … intelligence 语音功能延期"))

        let subject = ReaderAutoSearchSubject(query: "苹果 AI 有哪些新进展？")
        XCTAssertEqual(subject.relation(to: "苹果 AI 语音功能延期。"), .same)
        XCTAssertEqual(subject.relation(to: "Apple Intelligence 语音功能延期。"), .same)
        XCTAssertEqual(subject.relation(to: "其他厂商 AI 语音功能延期。"), .different)
        XCTAssertEqual(subject.relation(to: "苹果 AI 的竞品宣布延期。"), .different)
        XCTAssertEqual(subject.relation(to: "原因是多语言识别测试尚未完成。"), .omitted)
        XCTAssertEqual(subject.relation(to: "苹果 AI 与星河 AI 共同更新了提示。"), .ambiguous)

        let unknown = ReaderAutoSearchSubject(query: "星河 AI 有哪些新进展？")
        XCTAssertEqual(unknown.relation(to: "星河 AI 语音功能延期。"), .same)
        XCTAssertEqual(unknown.relation(to: "苹果 AI 语音功能延期。"), .different)

        XCTAssertEqual(
            ReaderAutoSearchSubject(query: "AI 有哪些新进展？").relation(to: "其他厂商 AI 语音功能延期。"),
            .unconstrained
        )
        XCTAssertEqual(
            ReaderAutoSearchSubject(query: "iPhone 17 vs Galaxy S24 哪个好").relation(to: "Galaxy S24 销量"),
            .unconstrained
        )
    }

    func testModelSubjectKeepsCrossModelComparisonsUsable() {
        let policy = ReaderAutoSearchRelevance(query: "iPhone 17 销量")
        XCTAssertTrue(policy.matches("iPhone 17 首周销量领先 Galaxy S24"))
        XCTAssertTrue(policy.matches("Galaxy S24 首周销量落后于 iPhone 17"))
        XCTAssertFalse(policy.matches("iPhone 16 首周销量同比增长 12%"))

        let subject = ReaderAutoSearchSubject(query: "iPhone 17 销量")
        XCTAssertTrue(subject.isModelSubject)
        XCTAssertEqual(subject.relation(to: "iPhone 17 首周销量领先 Galaxy S24。"), .same)
        XCTAssertEqual(subject.relation(to: "iPhone 17 的竞品 Galaxy S24 宣布延期。"), .ambiguous)
    }

    func testQuestionShellAndComparisonText() {
        XCTAssertEqual(
            ReaderAutoSearchSubject.comparisonText("请问 苹果 AI 有哪些新进展？", isQuery: true),
            "苹果 ai"
        )
        XCTAssertFalse(
            ReaderAutoSearchSubject.comparisonText("有哪些新进展", isQuery: true).isEmpty
        )
        XCTAssertEqual(
            ReaderAutoSearchSubject.comparisonText("Apple（Intelligence）", isQuery: false),
            "apple intelligence"
        )
        XCTAssertEqual(
            ReaderAutoSearchSubject.comparisonText("苹果 AI（Apple Intelligence）", isQuery: false),
            "苹果 ai apple intelligence"
        )
        XCTAssertEqual(
            ReaderAutoSearchSubject.comparisonText("−2.1% 与 10.5% ¥100 iPhone 17", isQuery: false),
            "−2.1% 与 10.5% ¥100 iphone 17"
        )
        // The original wording still drives the answer kind and recency.
        XCTAssertEqual(analyze("苹果 AI 有哪些新进展？").kind, .event)
        XCTAssertEqual(analyze("苹果 AI 有哪些新进展？").recency, analyze("苹果 AI").recency)
    }

    func testOmittedSubjectQuoteNeedsSameParagraphPreviousSentence() {
        let subject = ReaderAutoSearchSubject(query: "苹果 AI 为什么延期？")
        let quote = "原因是多语言识别测试尚未完成。"
        func context(full: String, previous: String?) -> QuoteContext {
            QuoteContext(
                sourceIndex: 1,
                range: full.startIndex..<full.endIndex,
                quotedSentence: quote,
                fullSentence: full,
                previousSentence: previous
            )
        }
        XCTAssertTrue(
            subject.allowsQuote(
                context(full: quote, previous: "苹果 AI 语音功能延期。"), point: quote
            )
        )
        XCTAssertFalse(
            subject.allowsQuote(context(full: quote, previous: nil), point: quote)
        )
        XCTAssertFalse(
            subject.allowsQuote(
                context(
                    full: "其他厂商 AI 语音功能延期的原因是测试未完成。",
                    previous: "苹果 AI 语音功能延期。"
                ),
                point: quote
            )
        )
        XCTAssertFalse(
            subject.allowsQuote(
                context(
                    full: "苹果 AI 的竞品宣布延期，原因是语音模块仍在测试。",
                    previous: "苹果 AI 公开了进展。"
                ),
                point: quote
            )
        )
    }

    private func analyze(_ query: String) -> ReaderAutoSearchIntent {
        ReaderAutoSearchIntentDetector.analyze(
            query: query,
            networkAllowed: true,
            authorization: .granted(epoch: 1)
        )
    }
}
