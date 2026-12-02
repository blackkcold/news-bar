import XCTest
@testable import NewsBar

/// The three rules that make the search budget buy distinct material instead of
/// the same story six ways: which angles a topic can support, one page per
/// publisher, and a declared angle never being searched twice.
final class ResearchSearchShapeTests: XCTestCase {

    // MARK: - Topic kind

    func testPoliticalTopicRejectsMarketAngles() {
        let kind = ResearchTopicKind.classify("金正恩抵达北京")

        XCTAssertEqual(kind, .political)
        XCTAssertTrue(kind.supports(.time))
        XCTAssertTrue(kind.supports(.cause))
        XCTAssertTrue(kind.supports(.next))
        XCTAssertFalse(kind.supports(.compare), "a state visit has no competitor set")
        XCTAssertFalse(kind.supports(.structure), "a state visit has no market share")
    }

    func testBusinessTopicKeepsEveryAngle() {
        let kind = ResearchTopicKind.classify("2026 双十一 手机销量")

        XCTAssertEqual(kind, .business)
        for angle in ResearchAngle.allCases {
            XCTAssertTrue(kind.supports(angle), "\(angle) is meaningful for a sales topic")
        }
    }

    func testEntertainmentTopicRejectsMarketAngles() {
        let kind = ResearchTopicKind.classify("星光大赏首批阵容官宣")

        XCTAssertEqual(kind, .entertainment)
        XCTAssertFalse(kind.supports(.structure))
        XCTAssertFalse(kind.supports(.compare))
        XCTAssertTrue(kind.supports(.next))
    }

    func testUnmatchedTopicStaysGeneralAndKeepsEveryAngle() {
        let kind = ResearchTopicKind.classify("一件没有关键词的事")

        XCTAssertEqual(kind, .general)
        for angle in ResearchAngle.allCases {
            XCTAssertTrue(kind.supports(angle), "unknown topics must not lose angles")
        }
    }

    // MARK: - Gap angles

    func testPoliticalTopicSkipsStructureAndCompareInTheGapRound() {
        let angles = ResearchPipeline.gapAngles(
            covered: [],
            partial: [],
            topicKind: .political
        )

        XCTAssertFalse(angles.contains(.structure))
        XCTAssertFalse(angles.contains(.compare))
        XCTAssertTrue(angles.contains(.time))
        XCTAssertTrue(angles.contains(.cause))
        XCTAssertTrue(angles.contains(.next))
    }

    func testDefaultTopicKindStillCoversEveryAngle() {
        let angles = ResearchPipeline.gapAngles(covered: [], partial: [])

        XCTAssertEqual(Set(angles), Set(ResearchAngle.allCases))
    }

    /// A plan that already declared an angle already searched for it. Text
    /// comparison alone misses the paraphrase case, which buys the same pages
    /// a second time.
    func testDeclaredAngleIsNotSearchedAgain() {
        let queries = ResearchPipeline.gapQueries(
            title: "2026 双十一 手机销量",
            angles: [.time, .cause],
            language: .zh,
            excluding: [],
            excludingAngles: [.time],
            limit: 2
        )

        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first?.angle, .cause)
    }

    func testGapQueryCarriesItsAngle() {
        let queries = ResearchPipeline.gapQueries(
            title: "2026 双十一 手机销量",
            angles: [.compare],
            language: .zh,
            excluding: [],
            limit: 1
        )

        XCTAssertEqual(queries.first?.angle, .compare)
    }

    // MARK: - Page diversity

    func testOnePagePerHostBeforeAnyRepeat() {
        let hits = [
            hit("https://www.sohu.com/a/1", title: "双十一手机销量下滑"),
            hit("https://www.sohu.com/a/2", title: "双十一手机销量下滑转载"),
            hit("https://news.qq.com/a/1", title: "双十一手机销量榜"),
            hit("https://www.ifeng.com/a/1", title: "双十一手机销量战报"),
        ]

        let selected = ResearchPipeline.selectPages(hits, topic: "双十一手机销量", limit: 3)

        XCTAssertEqual(selected.count, 3)
        let hosts = selected.compactMap { URL(string: $0.url)?.host }
        XCTAssertEqual(Set(hosts).count, 3, "three slots must be three publishers")
    }

    /// A story carried by two outlets must still fill every slot: diversity is a
    /// preference, not a filter that shrinks the read budget.
    func testRemainingSlotsAreFilledFromUsedHosts() {
        let hits = [
            hit("https://www.sohu.com/a/1", title: "双十一手机销量下滑"),
            hit("https://www.sohu.com/a/2", title: "双十一手机销量转载"),
            hit("https://news.qq.com/a/1", title: "双十一手机销量榜"),
            hit("https://news.qq.com/a/2", title: "双十一手机销量榜二"),
        ]

        let selected = ResearchPipeline.selectPages(hits, topic: "双十一手机销量", limit: 4)

        XCTAssertEqual(selected.count, 4, "a thin topic must not under-read")
    }

    // MARK: - Demand-driven waves

    /// Once the pool can fill every reading slot and contains a first-tier
    /// publisher, another query cannot improve the page set. This is the only
    /// place the second wave can be skipped without cancelling work in flight.
    func testFirstRoundStopsWhenThePoolCanFillEverySlot() {
        let hits = [
            hit("https://www.xinhuanet.com/a/123456", title: "2026 双十一手机销量 数据"),
            hit("https://alpha.com/b", title: "2026 双十一手机销量 分析"),
            hit("https://beta.com/c", title: "2026 双十一手机销量 报告"),
            hit("https://gamma.com/d", title: "2026 双十一手机销量 观察"),
        ]

        XCTAssertTrue(
            ResearchPipeline.shouldStopFirstRound(
                hits,
                topic: "2026 双十一手机销量",
                pageCount: 4
            )
        )
    }

    /// A full pool of tier-3 reprints is not a good report. The second wave may
    /// still find a first- or second-tier publisher, so it runs.
    func testFirstRoundKeepsSearchingWhenOnlyTierThreeSourcesFillThePool() {
        let hits = ["alpha.com", "beta.com", "gamma.com", "delta.com"].map { host in
            hit("https://\(host)/a", title: "2026 双十一手机销量 分析")
        }

        XCTAssertFalse(
            ResearchPipeline.shouldStopFirstRound(
                hits,
                topic: "2026 双十一手机销量",
                pageCount: 4
            )
        )
    }

    func testFirstRoundKeepsSearchingWhenThePoolIsShort() {
        let hits = [
            hit("https://www.xinhuanet.com/a/123456", title: "2026 双十一手机销量 数据"),
            hit("https://alpha.com/b", title: "2026 双十一手机销量 分析"),
        ]

        XCTAssertFalse(
            ResearchPipeline.shouldStopFirstRound(
                hits,
                topic: "2026 双十一手机销量",
                pageCount: 4
            )
        )
    }

    /// Two hits from one host fill one slot, not two. Counting them as two would
    /// stop the round before the page budget was actually full.
    func testEligibleHitsCountOnePagePerHost() {
        let hits = [
            hit("https://alpha.com/1", title: "2026 双十一手机销量 分析"),
            hit("https://alpha.com/2", title: "2026 双十一手机销量 报告"),
            hit("https://beta.com/3", title: "2026 双十一手机销量 观察"),
            hit("https://gamma.com/4", title: "2026 双十一手机销量 数据"),
        ]

        XCTAssertEqual(
            ResearchPipeline.eligibleHits(hits, topic: "2026 双十一手机销量").count,
            3
        )
    }

    func testEligibleHitsDropSectionIndexes() {
        let hits = [
            hit("https://alpha.com/news", title: "2026 双十一手机销量 频道"),
            hit("https://beta.com/2026/11/story-123456", title: "2026 双十一手机销量 报告"),
        ]

        XCTAssertEqual(
            ResearchPipeline.eligibleHits(hits, topic: "2026 双十一手机销量").count,
            1
        )
    }

    // MARK: - Reported queries

    /// The method section lists what was searched, not what was planned. Without
    /// this the demand gate would save three requests and still tell the reader
    /// all six were sent.
    func testReportedQueriesListOnlyWhatWasDispatched() {
        let planned = (1...5).map { PlannedQuery(text: "q\($0)") }

        XCTAssertEqual(
            ResearchPipeline.reportedQueries(
                planned: planned,
                dispatchedEventCount: 3,
                gapQueries: ["gap1", "gap2"],
                isIncremental: false
            ),
            ["q1", "q2", "q3", "gap1", "gap2"]
        )
    }

    func testIncrementalReportKeepsThePriorQueryList() {
        let planned = (1...2).map { PlannedQuery(text: "p\($0)") }

        XCTAssertEqual(
            ResearchPipeline.reportedQueries(
                planned: planned,
                dispatchedEventCount: 0,
                gapQueries: [],
                isIncremental: true
            ),
            ["p1", "p2"]
        )
    }

    func testReportedQueriesClampToThePlan() {
        let planned = (1...2).map { PlannedQuery(text: "q\($0)") }

        XCTAssertEqual(
            ResearchPipeline.reportedQueries(
                planned: planned,
                dispatchedEventCount: 9,
                gapQueries: [],
                isIncremental: false
            ),
            ["q1", "q2"]
        )
    }

    private func hit(
        _ url: String,
        title: String,
        snippet: String = "snippet",
        rank: Int = 1
    ) -> SearchHit {
        SearchHit(
            url: url,
            title: title,
            snippet: snippet,
            publishedAt: nil,
            inlineContent: nil,
            provider: .tavily,
            providerRank: rank
        )
    }
}
