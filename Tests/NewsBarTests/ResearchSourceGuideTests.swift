import XCTest
@testable import NewsBar

/// The guided-source mechanism in four parts: which publisher a topic maps to,
/// how its query takes a slot without widening the budget, which hits are
/// allowed through, and what a hit buys back.
final class ResearchSourceGuideTests: XCTestCase {

    // MARK: - Table

    /// Every domain in the table was queried live on 2026-12-02 and returned
    /// on-topic material for its class. These five are the ones a reader would
    /// notice first if the mapping regressed.
    func testVerifiedSourcesMatchTheirTopics() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "2026 双十一 手机销量")?.domain,
            "counterpointresearch.com"
        )
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "10 月社会消费品零售总额")?.domain,
            "stats.gov.cn"
        )
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "金正恩抵达北京")?.domain,
            "fmprc.gov.cn"
        )
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "国庆档票房创新高")?.domain,
            "piaofang.maoyan.com"
        )
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "苹果发布会新品")?.domain,
            "ithome.com"
        )
    }

    /// The eight publishers added on 2026-12-02, one measured topic each. These
    /// are the headlines the live fetches actually matched; a regression sends
    /// the guided slot to the wrong publisher.
    func testPBCTargetsMonetaryPolicy() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "央行新规取消贷款罚息利率上下限")?.domain,
            "pbc.gov.cn"
        )
    }

    func testNEATargetsElectricityStatistics() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "10月全社会用电量同比增长1.6%")?.domain,
            "nea.gov.cn"
        )
    }

    func testMIITTargetsAutoIndustryStatistics() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "10月汽车产销同比下降9.2%")?.domain,
            "miit.gov.cn"
        )
    }

    func testCPCATargetsPassengerCarRetail() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "10月乘用车零售同比下降27.1%")?.domain,
            "cpcaauto.com"
        )
    }

    func testMEMTargetsDisasterBulletins() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "应急管理部发布10月全国自然灾害情况")?.domain,
            "mem.gov.cn"
        )
    }

    func testCMATargetsWeatherWarnings() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "中央气象台发布寒潮蓝色预警")?.domain,
            "cma.gov.cn"
        )
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "中央气象台发布暴雪橙色预警")?.domain,
            "cma.gov.cn"
        )
        // The same warning phrased without the outlet name must still route on
        // the warning phrase itself; otherwise the test above only proves the
        // first keyword matched.
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "气象台发布暴雪预警")?.domain,
            "cma.gov.cn"
        )
    }

    func testNHSATargetsDrugProcurement() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "第十二批国家药品集采开标")?.domain,
            "nhsa.gov.cn"
        )
    }

    func testSPBTargetsPostalVolume() {
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "前10个月快递业务量同比增长3.8%")?.domain,
            "spb.gov.cn"
        )
    }

    /// The new classes are phrases, not bare common nouns. A logistics story
    /// that never names the postal-volume series, and a drug story without the
    /// catalogue, keep their planned queries. Each line below is a homograph
    /// that a bare-noun keyword used to route to a government site: Blizzard the
    /// game, a metaphorical cold wave, generic procurement, a foreign central
    /// bank, a foreign carmaker's output, and an internal cyber drill.
    func testNewClassesDoNotMatchAdjacentStories() {
        XCTAssertNil(ResearchSourceGuide.target(for: "快递包装绿色化试点扩容"))
        XCTAssertNil(ResearchSourceGuide.target(for: "药品冷链运输标准发布"))
        XCTAssertNil(ResearchSourceGuide.target(for: "暴雪宣布国服回归"))
        XCTAssertNil(ResearchSourceGuide.target(for: "互联网行业裁员寒潮来袭"))
        XCTAssertNil(ResearchSourceGuide.target(for: "办公用品集采结果公布"))
        XCTAssertNil(ResearchSourceGuide.target(for: "日本央行宣布加息"))
        XCTAssertNil(ResearchSourceGuide.target(for: "丰田汽车产量下调"))
        XCTAssertNil(ResearchSourceGuide.target(for: "某单位网络安全应急响应演练"))
    }

    /// The new rules sit between the commerce and device rules. The seven topics
    /// the older tests route must keep their original targets; a change here
    /// means a new keyword class collided with an existing one.
    func testExistingTopicsKeepTheirOriginalTargets() {
        let routes = [
            ("2026 双十一 手机销量", "counterpointresearch.com"),
            ("10 月社会消费品零售总额", "stats.gov.cn"),
            ("金正恩抵达北京", "fmprc.gov.cn"),
            ("国庆档票房创新高", "piaofang.maoyan.com"),
            ("苹果发布会新品", "ithome.com"),
            ("10月CPI同比上涨", "stats.gov.cn"),
            ("10月 PPI 环比转正", "stats.gov.cn"),
        ]
        for (topic, domain) in routes {
            XCTAssertEqual(
                ResearchSourceGuide.target(for: topic)?.domain,
                domain,
                "topic moved to a new publisher: \(topic)"
            )
        }
    }

    /// An unrecognised topic keeps its model-planned queries. Guessing a
    /// publisher spends one of the pass's slots on a domain that probably has
    /// nothing about the story.
    func testUnknownTopicHasNoTarget() {
        XCTAssertNil(ResearchSourceGuide.target(for: "一件没有关键词的事"))
        XCTAssertNil(ResearchSourceGuide.target(for: ""))
    }

    func testQueryShape() throws {
        let topic = "2026 双十一 手机销量"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let text = ResearchSourceGuide.queryText(for: topic, target: target)

        XCTAssertTrue(text.hasPrefix("site:counterpointresearch.com "))
        XCTAssertTrue(text.hasSuffix(topic))
        XCTAssertFalse(text.contains("\n"))
    }

    /// A long headline plus `site:` is a phrase search that matches nothing, so
    /// the subject is clipped — but the query is never rewritten, because the
    /// results are quoted back to the reader as the page they asked about.
    func testLongHeadlineIsClippedNotRewritten() throws {
        let topic = "国务院新闻办就某某某重大政策有关情况举行新闻发布会并回答记者提问"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let text = ResearchSourceGuide.queryText(for: topic, target: target)
        let subject = ResearchSourceGuide.mainTopic(of: topic)

        XCTAssertEqual(subject.count, ResearchSourceGuide.maxTopicCharacters)
        XCTAssertEqual(text, "site:\(target.domain) \(subject)")
    }

    // MARK: - Slot reservation

    /// The guided query replaces the plan's last slot. Appending it was the
    /// v3.8.0 defect that printed "7 of 6", and it would also raise the request
    /// count, which this change is not allowed to do.
    func testTargetUsesAReservedSlotInsteadOfAddingOne() {
        let topic = "2026 双十一 手机销量"
        let limit = 6
        let english = "2026 Double 11 smartphone sales China"
        let plan = ResearchPlan(
            claims: [],
            queries: (1...limit).map { index in
                PlannedQuery(text: index == 2 ? english : "query \(index)")
            }
        )
        let queries = ResearchPipeline.resolvedQueries(
            plan: plan,
            title: topic,
            language: .zh,
            recency: .all,
            limit: limit,
            sourceTarget: ResearchSourceGuide.target(for: topic)
        )

        XCTAssertEqual(queries.count, limit, "appending would spend a seventh search")
        XCTAssertEqual(
            queries.first?.text,
            plan.queries.first?.text,
            "the event query the reader already has must stay first"
        )
        XCTAssertEqual(queries[1].siteDomain, "counterpointresearch.com")
        XCTAssertEqual(queries[1].text, "site:counterpointresearch.com \(english)")
        XCTAssertEqual(
            queries.dropFirst(2).map(\.text),
            Array(plan.queries.prefix(limit - 1).dropFirst()).map(\.text),
            "the last planned query gives up its slot; the guided query sits in the first wave"
        )
    }

    /// The demand gate can only stop after wave one, so the reserved slot must
    /// be inside wave one or a full first wave would silently drop it.
    func testGuidedQueryIsInTheFirstWave() throws {
        let topic = "2026 双十一手机销量"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let queries = [
            PlannedQuery(text: "2026 双十一 手机 销量"),
            PlannedQuery(text: "2026 Double 11 smartphone sales China"),
            PlannedQuery(text: "双十一 手机 销量 去年 对比"),
            PlannedQuery(text: "双十一 手机 品牌 销量 排名"),
            PlannedQuery(text: "双十一 手机 销量 补贴 政策"),
        ]

        let planned = ResearchPipeline.resolvedQueries(
            plan: ResearchPlan(claims: [], queries: queries),
            title: topic,
            language: .zh,
            recency: .all,
            limit: 6,
            sourceTarget: target
        )

        XCTAssertTrue(
            planned.prefix(ResearchPipeline.searchConcurrencyLimit).contains {
                $0.siteDomain != nil
            },
            "a demand stop after wave one would otherwise skip the guided query"
        )
    }

    func testTargetedHitUsesGatedURLs() {
        let page = makeHit(
            url: "https://counterpointresearch.com/cn/insights/china-smartphone-share",
            title: "China Smartphone Market Share: Quarterly"
        )

        XCTAssertFalse(ResearchPipeline.targetedHit(selected: [page], gatedURLs: []))
        XCTAssertFalse(
            ResearchPipeline.targetedHit(
                selected: [page],
                gatedURLs: ["https://other.example.com/a"]
            ),
            "a page on the target host from an ordinary query is not a guided hit"
        )
        XCTAssertTrue(
            ResearchPipeline.targetedHit(
                selected: [page],
                gatedURLs: [page.canonicalURL]
            )
        )
    }

    func testNoTargetLeavesThePlanUntouched() {
        let plan = fullPlan(4)
        let queries = ResearchPipeline.resolvedQueries(
            plan: plan,
            title: "一件没有关键词的事",
            language: .zh,
            recency: .all,
            limit: 4
        )

        XCTAssertEqual(queries.map(\.text), plan.queries.map(\.text))
    }

    /// A planner that returns fewer queries than the ceiling must not have the
    /// guided query padded on top of a full plan: the total still never exceeds
    /// `limit`.
    func testShortPlanNeverGrowsPastTheCeiling() {
        let topic = "2026 双十一 手机销量"
        let plan = ResearchPlan(
            claims: [],
            queries: [
                PlannedQuery(text: "query 1"),
                PlannedQuery(text: "2026 Double 11 smartphone sales China"),
            ]
        )
        let queries = ResearchPipeline.resolvedQueries(
            plan: plan,
            title: topic,
            language: .zh,
            recency: .all,
            limit: 4,
            sourceTarget: ResearchSourceGuide.target(for: topic)
        )

        XCTAssertEqual(queries.count, 3)
        XCTAssertLessThanOrEqual(queries.count, 4)
    }

    /// When planning failed and template queries stand in, a Chinese publisher
    /// still takes a reserved slot rather than becoming an extra search.
    func testTemplateFallbackAlsoReserves() {
        let topic = "10 月社会消费品零售总额"
        let queries = ResearchPipeline.resolvedQueries(
            plan: ResearchPlan(claims: [], queries: []),
            title: topic,
            language: .zh,
            recency: .all,
            limit: 4,
            sourceTarget: ResearchSourceGuide.target(for: topic)
        )

        XCTAssertEqual(queries.count, 4)
        XCTAssertEqual(queries[1].siteDomain, "stats.gov.cn")
    }

    // MARK: - Gates

    /// A provider that ignores the operator answers with whatever it likes.
    func testOffDomainHitIsRejected() {
        let hit = makeHit(url: "https://www.sohu.com/a/1", title: "双十一手机销量下滑")
        XCTAssertFalse(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "2026 双十一 手机销量"
            )
        )
    }

    /// Measured live: a `site:` query for a topic the publisher did not cover
    /// returned that publisher's articles about something else entirely.
    func testOnDomainButOffTopicHitIsRejected() {
        let hit = makeHit(
            url: "https://counterpointresearch.com/cn/insights/ai-chips",
            title: "中美 AI 芯片竞赛升级"
        )
        XCTAssertFalse(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "金正恩抵达北京"
            )
        )
    }

    /// The operator held and the domain was right, yet the results included a
    /// section index. A `site:` snippet is generated from the query, so the
    /// topic gate alone accepts it; only the path gate rejects it.
    func testSectionIndexIsRejectedEvenWhenItsSnippetEchoesTheQuery() {
        let section = makeHit(
            url: "https://counterpointresearch.com/cn/insights",
            title: "2026 双十一 手机销量 - Counterpoint",
            snippet: "2026 双十一 手机销量 研究报告"
        )
        XCTAssertFalse(
            ResearchPipeline.isTargetedHit(
                section,
                domain: "counterpointresearch.com",
                topic: "2026 双十一 手机销量"
            )
        )
    }

    /// A publisher whose front page is the data must not be rejected by the
    /// path gate: the box-office dashboard has a short path and is exactly the
    /// page worth reading.
    func testDataDashboardIsAcceptedForItsPublisher() {
        let dashboard = makeHit(
            url: "https://piaofang.maoyan.com/rankings/year",
            title: "2026年国庆档票房排行榜",
            snippet: "实时票房"
        )
        XCTAssertFalse(ResearchPipeline.isContentPath(dashboard.url))
        XCTAssertTrue(
            ResearchPipeline.isTargetedHit(
                dashboard,
                domain: "piaofang.maoyan.com",
                topic: "国庆档票房"
            )
        )
    }

    func testOnDomainOnTopicHitIsAccepted() {
        let hit = makeHit(
            url: "https://counterpointresearch.com/cn/insights/china-smartphone-sales",
            title: "双11智能手机销量同比增长8%"
        )
        XCTAssertTrue(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "2026 双十一 手机销量"
            )
        )
    }

    func testSubdomainMatchesButLookalikeDoesNot() {
        XCTAssertTrue(
            ResearchPipeline.matchesHost(
                "https://www.stats.gov.cn/sj/zxfb/x.html",
                domain: "stats.gov.cn"
            )
        )
        XCTAssertFalse(
            ResearchPipeline.matchesHost("https://notstats.gov.cn/a", domain: "stats.gov.cn")
        )
        XCTAssertFalse(ResearchPipeline.matchesHost("not a url", domain: "stats.gov.cn"))
    }

    // MARK: - Keyword boundaries

    /// Substring matching on Latin turned `ppi` into a match inside "shipping"
    /// and `gdp` into a match inside "GDPR". Both sent English headlines to the
    /// statistics bureau.
    func testLatinKeywordsMatchWholeWordsOnly() {
        XCTAssertNil(ResearchSourceGuide.target(for: "Apple shipping estimates slip"))
        XCTAssertNil(ResearchSourceGuide.target(for: "GDPR fine for Apple: 5% of revenue"))
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "10月CPI同比上涨")?.domain,
            "stats.gov.cn"
        )
        XCTAssertEqual(
            ResearchSourceGuide.target(for: "10月 PPI 环比转正")?.domain,
            "stats.gov.cn"
        )
    }

    /// Company names that are also everyday objects sent real headlines to a
    /// phone publisher: millet, the Sanxingdui site, apple futures. A missed
    /// topic costs nothing; a wrong one costs a search slot.
    func testHomographHeadlinesGetNoTarget() {
        XCTAssertNil(ResearchSourceGuide.target(for: "小米价格连续三月上涨 米农惜售"))
        XCTAssertNil(ResearchSourceGuide.target(for: "三星堆新发现：青铜面具首次出土"))
        XCTAssertNil(ResearchSourceGuide.target(for: "苹果期货主力合约涨3% 果农惜售"))
    }

    /// A seed headline can carry a line break. A query with a newline is not a
    /// phrase search on every provider, so the subject is flattened first.
    func testSubjectFlattensWhitespaceBeforeClipping() throws {
        let topic = "苹果发布会\n新品"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let text = ResearchSourceGuide.queryText(for: topic, target: target)

        XCTAssertFalse(text.contains("\n"))
        XCTAssertEqual(text, "site:ithome.com 苹果发布会 新品")
    }

    // MARK: - Gap budget

    /// A hit answers one angle with first-hand material, so the follow-up that
    /// would have chased it is not needed. A miss keeps the full budget: the
    /// pass already lost its slot, and shrinking the gap round as well would
    /// turn one bad guess into two.
    func testGapRoundShrinksOnlyOnAHit() {
        let deep = DepthProfile.profile(for: .deep)
        let standard = DepthProfile.profile(for: .standard)

        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: deep,
                targetedSearchHit: true,
                pageLimit: deep.gapPageCount
            ),
            deep.gapQueryCount - 1
        )
        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: deep,
                targetedSearchHit: false,
                pageLimit: deep.gapPageCount
            ),
            deep.gapQueryCount
        )
        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: standard,
                targetedSearchHit: true,
                pageLimit: standard.gapPageCount
            ),
            standard.gapQueryCount - 1
        )
        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: DepthProfile.profile(for: .quick),
                targetedSearchHit: true,
                pageLimit: 0
            ),
            0,
            "quick has no gap round to shrink"
        )
    }

    /// A query without a page slot is a search that cannot become evidence. The
    /// round must never dispatch more follow-ups than it can read and extract.
    func testGapQueriesNeverExceedThePageBudget() {
        let deep = DepthProfile.profile(for: .deep)

        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: deep,
                targetedSearchHit: false,
                pageLimit: 2
            ),
            2
        )
        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: deep,
                targetedSearchHit: false,
                pageLimit: 0
            ),
            0
        )
    }

    /// The automatic standard profile runs two queries: the event and one
    /// angle. The guided query already replaced that one angle, so taking the
    /// follow-up as well would leave the run with nothing but the event search.
    /// This profile keeps its gap round whether the guided query hit or missed.
    func testTwoQueryPlanKeepsItsGapRound() {
        let auto = DepthProfile.profile(for: .standard, isAutomatic: true)

        XCTAssertEqual(auto.queryCount, 2)
        XCTAssertLessThanOrEqual(auto.gapQueryCount, auto.gapPageCount)
        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: auto,
                targetedSearchHit: true,
                pageLimit: auto.gapPageCount
            ),
            auto.gapQueryCount
        )
        XCTAssertEqual(
            ResearchPipeline.gapQueryLimit(
                profile: auto,
                targetedSearchHit: false,
                pageLimit: auto.gapPageCount
            ),
            auto.gapQueryCount
        )
    }

    /// The profile's AI ceiling is derived, not chosen: planning, one extraction
    /// call per two pages, the synthesis reserve, and one call per two gap pages.
    /// This is the assertion that would have caught the deep profile promising a
    /// gap round it could not pay for.
    func testEveryProfileFundsItsOwnPlan() {
        for (depth, isAutomatic) in [
            (ResearchDepth.quick, false),
            (ResearchDepth.standard, false),
            (ResearchDepth.standard, true),
            (ResearchDepth.deep, false),
        ] {
            let profile = DepthProfile.profile(for: depth, isAutomatic: isAutomatic)
            XCTAssertEqual(
                profile.aiCallLimit,
                DepthProfile.requiredAICalls(
                    pageCount: profile.pageCount,
                    gapPageCount: profile.gapPageCount
                ),
                "\(depth)/auto=\(isAutomatic) does not fund its own plan"
            )
            XCTAssertGreaterThanOrEqual(
                profile.aiCallLimit,
                1 + (profile.pageCount + 1) / 2 + ResearchPipeline.reservedAICallsForSynthesis
            )
        }
    }

    // MARK: - Page shape

    /// The section gate runs for every query, not only the guided one: an index
    /// page costs a read slot no matter which query found it.
    func testSectionIndexIsDroppedForEveryQuery() {
        let hits = [
            makeHit(
                url: "https://counterpointresearch.com/cn/insights",
                title: "2026 双十一 手机销量 - Counterpoint"
            ),
            makeHit(
                url: "https://counterpointresearch.com/cn/insights/china-smartphone-sales",
                title: "双11智能手机销量同比增长8%"
            ),
        ]
        let unrestricted = PlannedQuery(text: "2026 双十一 手机销量")

        let gated = ResearchPipeline.gatedHits(
            hits,
            for: unrestricted,
            topic: "2026 双十一 手机销量"
        )

        XCTAssertEqual(gated.count, 1)
        XCTAssertTrue(gated[0].url.hasSuffix("china-smartphone-sales"))
    }

    /// Measured against this machine's 293 evidence URLs: these real article
    /// shapes must survive. A strict slug-length rule would drop every one of
    /// the BBC and Xinhua URLs, which is why the global gate uses an explicit
    /// section-word list instead.
    func testArticlePathsAreNotMistakenForSections() {
        let urls = [
            "https://www.bbc.com/zhongwen/articles/c63egjy85wq8o/simp",
            "https://www.news.cn/world/20261201/355da98739e14a68b48464af00815b91/c.html",
            "https://www.ithome.com/0/889/123.htm",
            "https://app.myzaker.com/news/article.php?pk=6b0696258e9f092c9f12e346",
            "https://abcnews.com/GMA/Wellness/fda-orders-new-warning/story?id=137981627",
        ]
        for url in urls {
            XCTAssertFalse(
                ResearchPipeline.isSectionPage(url),
                "rejected a real article: \(url)"
            )
        }
    }

    /// The guided path gate, measured on 2026-12-02. Nine real article shapes
    /// must pass; three of them (NEA's `c.html` and the two PBOC `index.html`
    /// pages) were rejected by the old short-word rule. Thirteen list shapes
    /// must fail, including a dated directory with no article leaf, even though two
    /// of them (`common_list.shtml`, `newslist.php`) are long enough for the old
    /// length rule.
    func testGuidedContentPathMatrix() {
        let articles = [
            "https://www.pbc.gov.cn/goutongjiaoliu/113456/113469/2026112715472222516/index.html",
            "https://www.pbc.gov.cn/jinrongshichangsi/147160/147173/2026112018581648603/index.html",
            "https://www.nea.gov.cn/20261123/c7b24ed8e9f84139bfdb5dc4a37325e2/c.html",
            "http://www.cpcaauto.com/newslist.php?types=csjd&id=4378",
            "https://www.miit.gov.cn/gxsj/tjfx/zbgy/qc/art/2026/art_dcf1d4bac0964f13b6eb4a3aa062fc65.html",
            "https://www.mem.gov.cn/xw/yjglbgzdt/202611/t20261116_739607.shtml",
            "https://www.cma.gov.cn/2011xwzx/2011xqxxw/2011xzytq/202612/t20261202_8171214.html",
            "https://www.nhsa.gov.cn/art/2026/11/14/art_14_23385.html",
            "https://www.spb.gov.cn/gjyzj/c100015/c100016/202611/957933c4110d4bc9b9332ad1676635d4.shtml",
        ]
        for url in articles {
            XCTAssertTrue(
                ResearchPipeline.isContentPath(url),
                "rejected a real article: \(url)"
            )
        }

        let lists = [
            "https://www.pbc.gov.cn/jinrongshichangsi/147160/147173/index.html",
            "https://www.nea.gov.cn/xwzx/nytj.htm",
            "http://www.cpcaauto.com/newslist.php?types=csjd",
            "https://www.spb.gov.cn/gjyzj/c100276/common_list.shtml",
            "https://www.miit.gov.cn/gxsj/tjfx/zbgy/qc/index.html",
            "https://www.mem.gov.cn/gk/tjsj/",
            "https://piaofang.maoyan.com/rankings/year",
            "https://www.nea.gov.cn/20261123/",
            "https://www.nea.gov.cn/20261123/index.html",
            "https://www.nea.gov.cn/20261123/list.html",
            "https://www.nea.gov.cn/20261123/news/",
            "https://www.nea.gov.cn/20261123/news/?id=1",
            "https://www.nea.gov.cn/12345678/news/",
        ]
        for url in lists {
            XCTAssertFalse(
                ResearchPipeline.isContentPath(url),
                "accepted a section page: \(url)"
            )
        }
    }

    func testPDFIsDroppedBeforeItCostsARead() {
        let pdf = "https://pdf.dfcfw.com/pdf/H2_AN202512021792600542_1.pdf"
        XCTAssertTrue(ResearchPipeline.isSectionPage(pdf))
        XCTAssertFalse(
            ResearchPipeline.isTargetedHit(
                makeHit(url: pdf, title: "2026 双十一 手机销量"),
                domain: "pdf.dfcfw.com",
                topic: "2026 双十一 手机销量"
            )
        )
    }

    /// A figure in the snippet is evidence the page can pay for its slot. Used
    /// only to order candidates inside the same relevance bucket: the no-figure
    /// page still fills a slot when there are not enough figures.
    func testFactBearingPageWinsInsideTheSameRelevanceBucket() {
        let hits = [
            makeHit(url: "https://a.example.com/a", title: "苹果发布会新品", snippet: "新品汇总"),
            makeHit(url: "https://b.example.com/b", title: "苹果发布会新品", snippet: "预约量 120 万台"),
        ]

        let selected = ResearchPipeline.selectPages(
            hits,
            topic: "苹果发布会新品",
            limit: 1
        )

        XCTAssertEqual(URL(string: selected[0].url)?.host, "b.example.com")
    }

    // MARK: - Anchors and language

    /// If the plan has no English phrasing, an English publisher's slot is
    /// skipped. A Chinese `site:` query is a guaranteed miss: measured on this
    /// machine, Counterpoint answered it with its annual shipment forecast and
    /// produced no first-hand row.
    func testEnglishTargetWithoutEnglishQuerySkipsTheSlot() throws {
        let topic = "2026 双十一手机销量"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let queries = [
            PlannedQuery(text: "2026 双十一 手机 销量"),
            PlannedQuery(text: "双十一 手机 品牌 排名"),
        ]

        let planned = ResearchPipeline.resolvedQueries(
            plan: ResearchPlan(claims: [], queries: queries),
            title: topic,
            language: .zh,
            recency: .all,
            limit: 6,
            sourceTarget: target
        )

        XCTAssertEqual(planned.map(\.text), queries.map(\.text))
        XCTAssertNil(planned.last?.siteDomain)
        XCTAssertNil(ResearchPipeline.issuedTargetDomain(in: planned, target: target))
    }

    /// The diagnostics field is derived from the final plan, not from the
    /// guide's lookup. An English target whose plan carries an English phrasing
    /// issues the guided query and names its domain; one that keeps the model's
    /// Chinese-only plan issues nothing and leaves the field nil.
    func testDiagnosticsTargetDomainRequiresAnIssuedGuidedQuery() throws {
        let topic = "2026 双十一手机销量"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let englishPlan = [
            PlannedQuery(text: "2026 双十一 手机 销量"),
            PlannedQuery(text: "China smartphone sales Double 11 2026"),
        ]

        let issued = ResearchPipeline.resolvedQueries(
            plan: ResearchPlan(claims: [], queries: englishPlan),
            title: topic,
            language: .zh,
            recency: .all,
            limit: 6,
            sourceTarget: target
        )
        XCTAssertEqual(
            ResearchPipeline.issuedTargetDomain(in: issued, target: target),
            "counterpointresearch.com"
        )
        XCTAssertNil(ResearchPipeline.issuedTargetDomain(in: issued, target: nil))
    }

    func testPlanningPromptAsksForEnglishQueryOnlyWhenNeeded() {
        let seed = ResearchPrompts.SeedContext(
            title: "2026 双十一手机销量",
            summary: "summary",
            sourceName: "weibo",
            url: nil,
            publishedAt: nil
        )
        let needed = ResearchPrompts.planningUserPrompt(
            seed: seed,
            trendContext: "",
            depth: .deep,
            recency: .all,
            language: .zh,
            needsEnglishQuery: true
        )
        let notNeeded = ResearchPrompts.planningUserPrompt(
            seed: seed,
            trendContext: "",
            depth: .deep,
            recency: .all,
            language: .zh
        )

        XCTAssertTrue(needed.contains("英文检索词"))
        XCTAssertFalse(notNeeded.contains("英文检索词"))
    }

    /// The plan's own English phrasing is the subject for an English publisher.
    /// A Chinese headline plus `site:` is a phrase search that returns the
    /// site's neighbouring articles.
    func testEnglishPublisherGetsThePlansEnglishSubject() throws {
        let topic = "2026 双十一手机销量"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        XCTAssertEqual(target.language, .en)
        let queries = [
            PlannedQuery(text: "2026 双十一 手机 销量"),
            PlannedQuery(text: "2026 Double 11 smartphone sales China"),
        ]

        let planned = ResearchPipeline.resolvedQueries(
            plan: ResearchPlan(claims: [], queries: queries),
            title: topic,
            language: .zh,
            recency: .all,
            limit: 4,
            sourceTarget: target
        )

        XCTAssertEqual(
            planned[1].text,
            "site:counterpointresearch.com 2026 Double 11 smartphone sales China"
        )
    }

    /// A Chinese publisher is never handed an English subject: the plan is not
    /// asked to translate, and the headline is the thing the reader asked about.
    func testChinesePublisherKeepsTheHeadlineSubject() throws {
        let topic = "10 月社会消费品零售总额"
        let target = try XCTUnwrap(ResearchSourceGuide.target(for: topic))
        let queries = [
            PlannedQuery(text: "10 月社会消费品零售总额"),
            PlannedQuery(text: "China retail sales October 2026"),
        ]

        let planned = ResearchPipeline.resolvedQueries(
            plan: ResearchPlan(claims: [], queries: queries),
            title: topic,
            language: .zh,
            recency: .all,
            limit: 4,
            sourceTarget: target
        )

        XCTAssertEqual(planned[1].text, "site:stats.gov.cn \(topic)")
    }

    func testSubjectIsRecoveredFromTheQuery() {
        XCTAssertEqual(
            ResearchSourceGuide.subject(in: "site:stats.gov.cn 社会消费品零售总额"),
            "社会消费品零售总额"
        )
        XCTAssertNil(ResearchSourceGuide.subject(in: "社会消费品零售总额"))
    }

    /// Measured on this machine: the Chinese `site:` query for the Double-11
    /// topic returned Counterpoint's annual shipment forecast, which shares
    /// `手机` with the headline and nothing else. The anchor gate rejects it.
    func testAnchorRejectsANeighbourArticleOnTheRightDomain() {
        let hit = makeHit(
            url: "https://counterpointresearch.com/cn/insights/2026-smartphone-shipment-forecast",
            title: "2026 年智能手机出货量预计出现近年来最大年度跌幅",
            snippet: "存储供应紧张与地缘风险成关键影响因素"
        )
        XCTAssertFalse(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "2026 双十一手机销量"
            )
        )
    }

    /// The same event spelled `双11` must still pass: the gate folds the two
    /// spellings before building bigrams.
    func testAnchorAcceptsTheEventWrittenWithDigits() {
        let hit = makeHit(
            url: "https://counterpointresearch.com/cn/insights/china-double-11-smartphone-sales",
            title: "双11手机销量同比下降17%，华为逆势增长29%",
            snippet: "Counterpoint 报告"
        )
        XCTAssertTrue(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "2026 双十一手机销量"
            )
        )
    }

    /// An English hit is judged against the English subject the query used.
    /// Judging it against the Chinese headline would reject every hit.
    func testEnglishHitIsJudgedAgainstTheEnglishSubject() {
        let hit = makeHit(
            url: "https://counterpointresearch.com/insights/china-double-11-smartphone-sales-drop",
            title: "China Double 11 smartphone sales drop 17% on weak demand",
            snippet: "Apple remained first"
        )
        XCTAssertTrue(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "2026 双十一手机销量",
                anchorText: "2026 Double 11 smartphone sales China"
            )
        )
        XCTAssertFalse(
            ResearchPipeline.isTargetedHit(
                hit,
                domain: "counterpointresearch.com",
                topic: "2026 双十一手机销量",
                anchorText: "2026 金正恩 抵达 北京"
            ),
            "an English page must not pass a Chinese subject it has nothing to do with"
        )
    }

    // MARK: - Selection

    /// A guided hit can be tier 3 (ithome, maoyan are not in the tier catalog),
    /// so a plain tier sort drops it. The guided host must be selected first.
    func testGuidedHostIsSelectedBeforeHigherTierHits() {
        let hits = [
            makeHit(url: "https://www.caixin.com/a/1", title: "苹果发布会新品汇总"),
            makeHit(url: "https://www.ithome.com/0/889/123.htm", title: "苹果发布会新品"),
        ]

        let selected = ResearchPipeline.selectPages(
            hits,
            topic: "苹果发布会新品",
            limit: 1,
            preferredDomain: "ithome.com"
        )

        XCTAssertEqual(URL(string: selected[0].url)?.host, "www.ithome.com")
    }

    /// The preference must not bypass the gates: an ordinary query's hit on the
    /// target host — here a channel page — cannot take the first slot and then
    /// count as a guided hit.
    func testSectionPageOnTargetHostIsNotPreferred() {
        let hits = [
            makeHit(url: "https://www.ithome.com/iphone/", title: "iPhone 频道"),
            makeHit(url: "https://www.caixin.com/a/1", title: "苹果发布会新品汇总"),
        ]

        let selected = ResearchPipeline.selectPages(
            hits,
            topic: "苹果发布会新品",
            limit: 1,
            preferredDomain: "ithome.com"
        )

        XCTAssertEqual(URL(string: selected[0].url)?.host, "www.caixin.com")
    }

    /// The gate is applied per query inside the search round. This pins the
    /// wiring rather than `isTargetedHit` alone: a plan element without a
    /// domain keeps all of its hits, and a restricted one keeps only gated
    /// hits of that domain.
    func testGatedHitsApplyOnlyToRestrictedQueries() {
        let hits = [
            makeHit(
                url: "https://counterpointresearch.com/cn/insights/china-smartphone-sales",
                title: "双11智能手机销量同比增长8%"
            ),
            makeHit(url: "https://www.sohu.com/a/1", title: "双十一手机销量下滑"),
        ]
        let restricted = PlannedQuery(
            text: "site:counterpointresearch.com 2026 双十一 手机销量",
            siteDomain: "counterpointresearch.com"
        )
        let unrestricted = PlannedQuery(text: "2026 双十一 手机销量")

        XCTAssertEqual(
            ResearchPipeline.gatedHits(hits, for: restricted, topic: "2026 双十一 手机销量").count,
            1
        )
        XCTAssertEqual(
            ResearchPipeline.gatedHits(hits, for: unrestricted, topic: "2026 双十一 手机销量").count,
            2
        )
    }

    // MARK: - Fixtures

    private func fullPlan(_ count: Int) -> ResearchPlan {
        ResearchPlan(
            claims: [],
            queries: (1...count).map {
                PlannedQuery(text: "query \($0)", recency: nil, angle: nil)
            }
        )
    }

    private func makeHit(url: String, title: String, snippet: String = "") -> SearchHit {
        SearchHit(
            url: url,
            title: title,
            snippet: snippet,
            publishedAt: nil,
            inlineContent: nil,
            provider: .tavily,
            providerRank: 1
        )
    }
}
