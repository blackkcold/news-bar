import XCTest
@testable import NewsBar

final class EvidenceRetrieverTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        var query: SearchQuery?
        var calls = 0
    }

    private func query(
        _ text: String,
        role: EvidenceQuery.Role = .original,
        recency: SearchRecency = .month
    ) -> EvidenceQuery {
        EvidenceQuery(text: text, recency: recency, role: role)
    }

    private func hit(_ number: Int, rank: Int? = nil) -> SearchHit {
        SearchHit(
            url: "https://source\(number).example/story",
            title: "Source \(number)",
            snippet: "",
            provider: .tavily,
            providerRank: rank ?? number
        )
    }

    private func plan(
        _ queries: [EvidenceQuery],
        recency: SearchRecency = .month
    ) -> EvidenceQueryPlan {
        EvidenceQueryPlan(queries: queries, recency: recency)
    }

    func testVariantsShareOneTicket() async {
        let ticket = SearchAttemptTicket(limit: 6)
        let result = await EvidenceRetriever.retrieve(
            plan: plan([
                query("a"),
                query("b", role: .clause),
                query("c", role: .quotedEntity),
            ]),
            search: { _, ticket in
                // The real router charges up to two dispatches per query. The
                // fake charges the same ceiling so the shared budget is visible.
                _ = ticket.consume()
                _ = ticket.consume()
                throw SearchUnavailableError(failures: [])
            },
            ticket: ticket,
            candidateCap: 6,
            language: .zh
        )
        XCTAssertEqual(ticket.used, 6)
        XCTAssertEqual(result.attemptsUsed, 6)
        XCTAssertTrue(result.searchUnavailable)
        XCTAssertEqual(result.outcomes.filter(\.failed).count, 3)
    }

    func testVariantFindsWhenOriginalIsEmpty() async {
        let found = hit(1)
        let result = await EvidenceRetriever.retrieve(
            plan: plan([
                query("original"),
                query("variant", role: .clause),
            ]),
            search: { query, _ in
                query.text == "original" ? [] : [found]
            },
            ticket: SearchAttemptTicket(limit: 6),
            candidateCap: 5,
            language: .zh
        )
        XCTAssertEqual(result.candidates.count, 1)
        XCTAssertEqual(result.candidates.first?.hit.url, found.url)
        XCTAssertEqual(result.candidates.first?.discoveredBy, .clause)
        XCTAssertEqual(result.foundCount, 1)
        XCTAssertFalse(result.searchUnavailable)
    }

    func testDuplicateHitsKeepTheBestRank() async {
        let weaker = hit(1, rank: 4)
        let better = hit(1, rank: 1)
        let result = await EvidenceRetriever.retrieve(
            plan: plan([
                query("original"),
                query("variant", role: .clause),
            ]),
            search: { query, _ in
                query.text == "original" ? [weaker] : [better]
            },
            ticket: SearchAttemptTicket(limit: 6),
            candidateCap: 5,
            language: .zh
        )
        XCTAssertEqual(result.candidates.count, 1)
        XCTAssertEqual(result.candidates.first?.hit.providerRank, 1)
        XCTAssertEqual(result.uniqueCount, 1)
    }

    func testSearchQueryUsesPlanRecencyAndCandidateCap() async {
        let box = Box()
        _ = await EvidenceRetriever.retrieve(
            plan: plan([query("今天的新消息", recency: .day)], recency: .day),
            search: { query, _ in
                box.query = query
                return []
            },
            ticket: SearchAttemptTicket(limit: 6),
            candidateCap: 5,
            language: .zh
        )
        XCTAssertEqual(box.query?.recency, .day)
        XCTAssertEqual(box.query?.maxResults, 5)
        XCTAssertEqual(box.query?.language, AppLanguage.zh.bcp47)
    }

    func testEmptyPlanDoesNotCallSearch() async {
        let box = Box()
        let result = await EvidenceRetriever.retrieve(
            plan: .empty,
            search: { _, _ in
                box.calls += 1
                return []
            },
            ticket: SearchAttemptTicket(limit: 6),
            candidateCap: 5,
            language: .zh
        )
        XCTAssertEqual(box.calls, 0)
        XCTAssertTrue(result.outcomes.isEmpty)
        XCTAssertFalse(result.searchUnavailable)
    }

    // MARK: - Candidate ordering

    /// The evidence score is now its own policy, but its ordering contract is
    /// unchanged: a page that shares the topic is read before a better-tiered
    /// page about something else. `bbc.com` grades above an unknown domain, so
    /// tier alone would put the stranger first.
    func testOnTopicPageSortsAheadOfABetterTieredStranger() async {
        let topic = "央行取消贷款罚息利率上下限"
        let stranger = SearchHit(
            url: "https://www.bbc.com/news/story",
            title: "英国央行预计加息",
            snippet: "",
            provider: .tavily,
            providerRank: 1
        )
        let onTopic = SearchHit(
            url: "https://example.org/a",
            title: "央行取消贷款罚息上下限",
            snippet: "",
            provider: .tavily,
            providerRank: 4
        )

        let result = await EvidenceRetriever.retrieve(
            plan: plan([query(topic)]),
            search: { _, _ in [stranger, onTopic] },
            ticket: SearchAttemptTicket(limit: 6),
            candidateCap: 5,
            language: .zh
        )

        XCTAssertEqual(
            result.candidates.map(\.hit.title),
            [onTopic.title, stranger.title]
        )
    }

    /// The per-domain cap is ordering, not filtering: the third page from one
    /// publisher moves behind the other domain and nothing is dropped.
    func testThirdPageFromOneDomainMovesBehindOtherDomains() async {
        let topic = "央行取消贷款罚息利率上下限"
        let crowded = (1...3).map { number in
            SearchHit(
                url: "https://example.org/story-\(number)",
                title: topic,
                snippet: "",
                provider: .tavily,
                providerRank: number
            )
        }
        let other = SearchHit(
            url: "https://another.example/story",
            title: topic,
            snippet: "",
            provider: .tavily,
            providerRank: 5
        )

        let result = await EvidenceRetriever.retrieve(
            plan: plan([query(topic)]),
            search: { _, _ in crowded + [other] },
            ticket: SearchAttemptTicket(limit: 6),
            candidateCap: 5,
            language: .zh
        )

        XCTAssertEqual(result.candidates.count, 4, "the cap must not drop a page")
        XCTAssertEqual(
            result.candidates.map(\.hit.canonicalURL),
            [
                crowded[0].canonicalURL,
                crowded[1].canonicalURL,
                other.canonicalURL,
                crowded[2].canonicalURL,
            ]
        )
    }
}
