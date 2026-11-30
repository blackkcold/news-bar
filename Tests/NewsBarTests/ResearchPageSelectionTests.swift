import XCTest
@testable import NewsBar

/// The page-order rule and the on-topic measure behind it.
///
/// Both exist for one reason: the pass was reading authoritative pages about the
/// wrong story. Relevance to the topic falls the more pages a deep run reads
/// (4 pages 38%, 6 pages 21%, 7–8 pages 15%) because the ordering knew source
/// tier but not the story. These tests pin the two properties that make the fix
/// safe: matching pages go first, and **nothing is discarded**.
final class ResearchPageSelectionTests: XCTestCase {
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

    /// A page that talks about the topic outranks a page that does not, even
    /// when the unrelated page has the better source tier. This is the whole
    /// point: `SearchResultRanking` puts tier first, and tier does not know
    /// what the story is.
    func testTopicMatchingPageIsReadBeforeABetterTieredStranger() {
        // bbc.com is tier 1, example.org is tier 4 — ranking alone puts the
        // stranger first.
        let stranger = hit("https://www.bbc.com/news/story", title: "英国央行预计加息")
        let onTopic = hit("https://example.org/a", title: "央行取消贷款罚息利率上下限")

        let selected = ResearchPipeline.selectPages(
            [stranger, onTopic],
            topic: "央行取消贷款罚息利率上下限",
            limit: 2
        )

        XCTAssertEqual(selected.map(\.title).first, "央行取消贷款罚息利率上下限")
    }

    /// Reordering, never filtering. A topic that matches nothing must still fill
    /// its slots, or a thinly-covered story would produce an empty report where
    /// it used to produce a rough one.
    ///
    /// Distinct domains on purpose: `SearchResultRanking.deduplicated` keeps at
    /// most two hits per registrable domain, so same-domain fixtures would test
    /// that rule instead of this one.
    func testNothingMatchingStillFillsTheLimit() {
        let hits = [
            hit("https://example.org/a", title: "苹果发布会"),
            hit("https://another.example/b", title: "三星财报"),
            hit("https://third.example/c", title: "英伟达股价"),
        ]

        let selected = ResearchPipeline.selectPages(hits, topic: "央行罚息新规", limit: 3)

        XCTAssertEqual(selected.count, 3, "a filter would have returned none of these")
    }

    /// The limit still applies, and it is applied after the reordering, so the
    /// matching pages are the ones that survive it.
    func testLimitKeepsMatchingPagesAndDropsTheTail() {
        let hits = [
            hit("https://example.org/1", title: "苹果发布会"),
            hit("https://another.example/2", title: "三星财报"),
            hit("https://third.example/3", title: "央行罚息新规取消上下限"),
        ]

        let selected = ResearchPipeline.selectPages(hits, topic: "央行罚息新规取消上下限", limit: 2)

        XCTAssertEqual(selected.count, 2)
        XCTAssertTrue(
            selected.contains { $0.title.contains("央行罚息新规") },
            "the only matching page must survive the limit"
        )
    }

    /// A page that carries the topic in its snippet rather than its title still
    /// counts: search results routinely put the substance in the snippet.
    func testSnippetIsEnough() {
        let viaTitle = hit("https://example.org/a", title: "央行罚息新规取消上下限", snippet: "")
        let viaSnippet = hit(
            "https://another.example/b", title: "一篇标题不相关", snippet: "央行罚息新规取消上下限"
        )
        let neither = hit("https://third.example/c", title: "别的事", snippet: "毫无关系")

        let selected = ResearchPipeline.selectPages(
            [neither, viaSnippet, viaTitle],
            topic: "央行罚息新规取消上下限",
            limit: 3
        )

        XCTAssertEqual(selected.count, 3)
        XCTAssertEqual(
            selected.last?.title, "别的事",
            "the only unrelated page must come last"
        )
    }

    /// One shared token is not enough. This is the assertion that the coverage
    /// share could not make: a twelve-token topic scores 0.083 on a single
    /// match, so a page sharing only the generic word 央行 passed any threshold
    /// loose enough to admit real matches. Measured on this machine, sources
    /// that became evidence shared a median of 3 tokens, dropped ones 0.5.
    func testASingleSharedTokenIsNotEnough() {
        // Shares only 央行 with the topic.
        XCTAssertFalse(
            TopicFingerprint.isOnTopic("英国央行预计加息", topic: "央行取消贷款罚息利率上下限"),
            "a single generic word must not make a page look on-topic"
        )
        // Shares several.
        XCTAssertTrue(
            TopicFingerprint.isOnTopic("央行取消贷款罚息上下限", topic: "央行取消贷款罚息利率上下限")
        )
    }

    /// A one-token topic cannot share two, so the floor has to follow the topic.
    /// Otherwise a one-word story would match nothing and every page would lose
    /// its ordering — a silent return to the old behaviour.
    func testShortTopicUsesItsOwnTokenCount() {
        XCTAssertTrue(TopicFingerprint.isOnTopic("iPhone 发布会", topic: "iPhone"))
        XCTAssertFalse(TopicFingerprint.isOnTopic("三星财报", topic: "iPhone"))
    }

    // MARK: - Coverage

    func testCoverageIsZeroForAnUnrelatedPage() {
        XCTAssertEqual(
            TopicFingerprint.coverage(of: "央行罚息新规", in: "苹果发布新款手机"), 0,
            accuracy: 0.0001
        )
    }

    func testCoverageIsOneWhenEveryTopicTokenAppears() {
        // Same characters, so the bigram set is contained.
        XCTAssertEqual(
            TopicFingerprint.coverage(of: "央行罚息新规", in: "央行罚息新规全文"), 1,
            accuracy: 0.0001
        )
    }

    /// Coverage stays 1 on a long page while Jaccard collapses, which is why
    /// coverage is the measure and Jaccard is not: a real article is long, and
    /// Jaccard would have called every one of them unrelated.
    func testCoverageDoesNotCollapseOnALongPage() {
        let topic = "央行罚息新规"
        let longPage = "央行罚息新规出台。" + String(repeating: "市场对此反应平淡。", count: 50)

        XCTAssertEqual(TopicFingerprint.coverage(of: topic, in: longPage), 1, accuracy: 0.0001)
        XCTAssertLessThan(
            TopicFingerprint.similarity(topic, longPage), 0.5,
            "Jaccard dilutes with page length; this documents the asymmetry"
        )
    }

    func testEmptyTopicOrTextIsZero() {
        XCTAssertEqual(TopicFingerprint.coverage(of: "", in: "央行罚息新规"), 0, accuracy: 0.0001)
        XCTAssertEqual(TopicFingerprint.coverage(of: "央行罚息新规", in: ""), 0, accuracy: 0.0001)
        XCTAssertFalse(TopicFingerprint.isOnTopic("央行罚息新规", topic: ""))
        XCTAssertFalse(TopicFingerprint.isOnTopic("", topic: "央行罚息新规"))
    }

    // MARK: - Seed promotion

    /// The article the reader launched from must be read. Without this, 91% of
    /// reports on this machine described the story's context instead of the
    /// story: the seed URL was whitelisted for citation but never fetched.
    func testSeedPageIsReadFirst() {
        let seed = "https://36kr.com/p/4091496292416134"
        let selected = [
            hit("https://www.bbc.com/news/a", title: "英国央行预计加息"),
            hit("https://www.wsj.com/b", title: "中国央行释放不降息信号"),
        ]

        let promotion = ResearchPipeline.promotingSeed(
            selected,
            seedURL: seed,
            seedTitle: "8点1氪丨央行新规取消贷款罚息利率上下限",
            seedSnippet: "央行发布《人民币存贷款利率管理规定》",
            limit: 2
        )

        XCTAssertEqual(promotion.selected.first?.canonicalURL, ContentIdentity.canonicalURL(seed))
    }

    /// Replacing, not appending. Extraction runs exactly `pageCount` pages in
    /// batches of two, so an appended ninth page for a deep pass would be read
    /// and then never extracted — spending a page read for nothing.
    ///
    /// The displaced page is handed back rather than dropped: a seed that cannot
    /// be read must not cost the pass a whole source.
    func testSeedReplacesTheLastPageAndHandsBackTheDisplacedOne() {
        let seed = "https://36kr.com/p/4091496292416134"
        let selected = [
            hit("https://www.bbc.com/news/a", title: "A"),
            hit("https://www.wsj.com/b", title: "B"),
            hit("https://www.reuters.com/c", title: "C"),
        ]

        let promotion = ResearchPipeline.promotingSeed(
            selected,
            seedURL: seed,
            seedTitle: "Seed",
            seedSnippet: "seed snippet",
            limit: 3
        )

        XCTAssertEqual(
            promotion.selected.count, 3,
            "the list must not grow past the extraction budget"
        )
        XCTAssertEqual(promotion.selected.first?.canonicalURL, ContentIdentity.canonicalURL(seed))
        XCTAssertEqual(
            promotion.selected.map(\.title), ["Seed", "A", "B"],
            "the weakest page is the one that gives up its slot"
        )
        XCTAssertEqual(
            promotion.displaced?.title, "C",
            "the displaced page must stay available as a substitute"
        )
    }

    /// Search providers return the seed article constantly. Promoting it must
    /// move it, not duplicate it: two copies of one page would spend a slot to
    /// produce identical quotes.
    func testSeedAlreadyInResultsIsMovedNotDuplicated() {
        let seed = "https://36kr.com/p/4091496292416134"
        let selected = [
            hit("https://www.bbc.com/news/a", title: "A"),
            hit(seed, title: "Seed from search"),
            hit("https://www.wsj.com/b", title: "B"),
        ]

        let promotion = ResearchPipeline.promotingSeed(
            selected,
            seedURL: seed,
            seedTitle: "Seed",
            seedSnippet: "",
            limit: 3
        )

        XCTAssertEqual(promotion.selected.count, 3)
        XCTAssertEqual(
            promotion.selected.filter {
                $0.canonicalURL == ContentIdentity.canonicalURL(seed)
            }.count, 1,
            "one page, one slot"
        )
        XCTAssertEqual(promotion.selected.first?.title, "Seed from search")
        XCTAssertNil(
            promotion.displaced,
            "moving an existing hit displaces nothing"
        )
    }

    /// A trailing query string is the same article. `?f=rss` is exactly what
    /// the feed link carried on this machine's failing digest record.
    func testSeedWithQueryStringMatchesTheSearchResult() {
        let seedHit = "https://36kr.com/p/4091496292416134?f=rss"
        let clean = "https://36kr.com/p/4091496292416134"
        let selected = [hit(clean, title: "Seed from search")]

        let promotion = ResearchPipeline.promotingSeed(
            selected,
            seedURL: seedHit,
            seedTitle: "Seed",
            seedSnippet: "",
            limit: 2
        )

        XCTAssertEqual(promotion.selected.count, 1, "the same article must not occupy two slots")
    }

    /// No seed URL means nothing to promote, and the selection must be
    /// untouched — this is the behaviour every run had before the change.
    func testNoSeedLeavesSelectionUnchanged() {
        let selected = [
            hit("https://www.bbc.com/news/a", title: "A"),
            hit("https://www.wsj.com/b", title: "B"),
        ]

        let none = ResearchPipeline.promotingSeed(
            selected, seedURL: nil, seedTitle: "T", seedSnippet: "", limit: 2
        )
        XCTAssertEqual(none.selected.map(\.title), ["A", "B"])
        XCTAssertNil(none.displaced)

        // A URL that cannot be parsed is the same as no URL: guessing would
        // read some other page under the seed's name.
        let malformed = ResearchPipeline.promotingSeed(
            selected, seedURL: "not a url", seedTitle: "T", seedSnippet: "", limit: 2
        )
        XCTAssertEqual(malformed.selected.map(\.title), ["A", "B"])
        XCTAssertNil(malformed.displaced)
    }

    /// A list that is not full yet has nothing to give up.
    func testShortListDisplacesNothing() {
        let seed = "https://36kr.com/p/4091496292416134"
        let promotion = ResearchPipeline.promotingSeed(
            [hit("https://www.bbc.com/news/a", title: "A")],
            seedURL: seed,
            seedTitle: "Seed",
            seedSnippet: "",
            limit: 4
        )

        XCTAssertEqual(promotion.selected.map(\.title), ["Seed", "A"])
        XCTAssertNil(promotion.displaced)
    }
}
