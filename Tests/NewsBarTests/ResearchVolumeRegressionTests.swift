import XCTest
@testable import NewsBar

/// Regressions for the six defects the second review found.
///
/// Every one of these was a real bug in the first implementation, not a
/// hypothetical: the substitute page was read and thrown away, key points
/// dropped their evidence IDs so verified cards were drawn as background, the
/// same-article check merged two different articles, the safety net did not
/// cover the new field, the evidence-card ceiling squeezed out the gap round,
/// and the popup's most important type was its smallest.
///
/// Each test names the defect it pins, so a future change that reintroduces one
/// fails with an explanation rather than a bare assertion.
final class ResearchVolumeRegressionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func hit(
        _ url: String,
        title: String,
        snippet: String = "snippet",
        rank: Int = 1
    ) -> SearchHit {
        SearchHit(
            url: url, title: title, snippet: snippet, publishedAt: nil,
            inlineContent: nil, provider: .tavily, providerRank: rank
        )
    }

    /// The reuse signature must carry the live prompt version.
    ///
    /// This is the test that actually guards the version gate. Comparing two
    /// hand-built `ResearchReuseSignature` values with different versions passes
    /// no matter what the launcher does — the struct is simply unequal. What
    /// matters is whether the value the launcher *produces* reads
    /// `ResearchPrompts.version`, because a hard-coded constant there means every
    /// prompt fix would never reach a stored report while all the tests stayed
    /// green.
    ///
    /// Verified by mutation: pinning the field in `makeSignature` to `3` left the
    /// whole suite green before this existed.
    @MainActor
    func testReuseSignatureReadsTheLivePromptVersion() {
        let signature = WorkspaceResearchLauncher.makeSignature(
            subjectID: "s", depth: .standard, settings: AppSettings()
        )
        XCTAssertEqual(signature.promptVersion, ResearchPrompts.version)
        XCTAssertNotEqual(
            signature.promptVersion, 3,
            "3 was the pre-change version; a stored report from it must not be reused"
        )
    }

    // MARK: - C1: the displaced page must survive

    /// The substitute page is handed back by `promotingSeed` and read by the
    /// caller. The first implementation appended it to `readDocuments` but left
    /// it out of the selection, so `orderedDocuments` — which is built from the
    /// selection — dropped it. The read was paid for and thrown away, turning a
    /// one-page trade into a one-page *loss* plus a wasted fetch.
    ///
    /// The invariant this test pins: whatever `promotingSeed` returns as
    /// `displaced` must be usable as a reading slot. It checks the contract at
    /// the function boundary, which is where the first version broke it.
    func testDisplacedPageIsAlwaysAReadableSlot() {
        let seed = "https://36kr.com/p/4091496292416134"
        let selected = [
            hit("https://www.bbc.com/news/a", title: "A"),
            hit("https://www.wsj.com/b", title: "B"),
            hit("https://www.reuters.com/c", title: "C"),
        ]

        let promotion = ResearchPipeline.promotingSeed(
            selected, seedURL: seed, seedTitle: "Seed", seedSnippet: "", limit: 3
        )

        let displaced = try? XCTUnwrap(promotion.displaced)
        XCTAssertNotNil(displaced, "a full list must hand back what it displaced")
        XCTAssertEqual(displaced?.title, "C")
        // It must not also still be in the selection, or it would occupy two
        // slots and the list would grow past the extraction budget.
        XCTAssertFalse(
            promotion.selected.contains { $0.canonicalURL == displaced?.canonicalURL },
            "the displaced page left the selection; it comes back only as a substitute"
        )
        XCTAssertEqual(promotion.selected.count, 3)
    }

    // MARK: - C2: key points keep their evidence through the merge

    /// `mergeSameURL` folds a page down to one evidence row and remaps the rest.
    /// A key point citing a folded ID must be remapped too, or it loses its
    /// citation and is drawn as background — telling the reader a verified point
    /// was not verified. After the extraction change a page yields two or three
    /// quotes, so most IDs need remapping and this is the common case, not an
    /// edge one.
    func testKeyPointEvidenceIsRemappedNotJustFiltered() {
        let kept = ReportValidator.validatedBrief(
            [BriefItem(label: "内容", text: "取消上下限，涉及 1.2 万笔贷款。", evidenceIDs: ["E7"])],
            evidence: [
                EvidenceItem(
                    id: "E6", url: "https://example.org/a",
                    canonicalURL: "https://example.org/a", domain: "example.org",
                    title: "T", publishedAt: nil, quote: "Q", quoteVerified: true,
                    stance: .supports, tier: .major, syndicationGroup: nil, fetchedAt: now
                ),
            ],
            idRemap: ["E7": "E6"]
        )

        XCTAssertEqual(
            kept.first?.evidenceIDs, ["E6"],
            "a folded ID must be remapped to the row that survived, not dropped"
        )
    }

    /// Two folded IDs pointing at the same row are one citation.
    func testRemappedKeyPointDoesNotRepeatTheSameID() {
        let kept = ReportValidator.validatedBrief(
            [BriefItem(label: "内容", text: "取消上下限，涉及 1.2 万笔贷款。", evidenceIDs: ["E7", "E8"])],
            evidence: [
                EvidenceItem(
                    id: "E6", url: "https://example.org/a",
                    canonicalURL: "https://example.org/a", domain: "example.org",
                    title: "T", publishedAt: nil, quote: "Q", quoteVerified: true,
                    stance: .supports, tier: .major, syndicationGroup: nil, fetchedAt: now
                ),
            ],
            idRemap: ["E7": "E6", "E8": "E6"]
        )

        XCTAssertEqual(kept.first?.evidenceIDs, ["E6"])
    }

    /// An ID that maps nowhere is still dropped: the quote is gone, so the card
    /// really is background.
    func testUnmappedMissingIDStillBecomesBackground() {
        let kept = ReportValidator.validatedBrief(
            [BriefItem(label: "内容", text: "取消上下限，涉及 1.2 万笔贷款。", evidenceIDs: ["E99"])],
            evidence: [],
            idRemap: [:]
        )
        XCTAssertEqual(kept.first?.evidenceIDs, [])
    }

    // MARK: - I1: container pages must not be merged by query

    /// `article.html` is exactly twelve characters, so a bare length floor
    /// admitted it. `/news/article.html?id=1` and `?id=2` were then judged the
    /// same article, and `promotingSeed` kept the search hit and dropped the
    /// seed — reading a page the reader never opened while never fetching the
    /// one they did.
    func testContainerPagesWithQueryAreDifferentArticles() {
        XCTAssertFalse(
            ResearchPipeline.isSameArticle(
                "https://a.example/news/article.html?id=1",
                "https://a.example/news/article.html?id=2"
            ),
            "a container page is identified by its query, not its path"
        )
        XCTAssertFalse(
            ResearchPipeline.isSameArticle(
                "https://a.example/xxgk/default.aspx?id=1024",
                "https://a.example/xxgk/default.aspx?id=2048"
            )
        )
        XCTAssertFalse(
            ResearchPipeline.isSameArticle(
                "https://a.example/c/content.html?id=7",
                "https://a.example/c/content.html?id=8"
            )
        )
    }

    /// A page-extension component that carries a number is a story id, so the
    /// query is decoration there.
    func testPageWithNumericIDIsStillOneArticle() {
        XCTAssertTrue(
            ResearchPipeline.isSameArticle(
                "https://a.example/story/20261130.html?f=rss",
                "https://a.example/story/20261130.html"
            )
        )
    }

    /// The case this whole helper exists for must keep working.
    func testFeedQueryOnSlugArticleStillMatches() {
        XCTAssertTrue(
            ResearchPipeline.isSameArticle(
                "https://36kr.com/p/4091496292416134?f=rss",
                "https://36kr.com/p/4091496292416134"
            )
        )
    }

    // MARK: - I4: the safety net covers the first screen

    /// Key points are drawn above everything else, so pipeline vocabulary there
    /// is the worst leak in the report. A card carrying a figure passes the
    /// substance gate, which leaves the safety net as the only defence.
    func testDirtyKeyPointNeverReachesTheReport() {
        var report = BurstResearch(summary: "正常概要", overview: "正常背景。")
        report.brief = [
            BriefItem(label: "施行时间", text: "据证据卡 E3，条款自 2027 年起施行。", evidenceIDs: ["E3"]),
            BriefItem(label: "新规内容", text: "取消贷款罚息利率上下限。"),
        ]

        let cleaned = ReaderFacingText.enforce(report)

        XCTAssertEqual(cleaned.brief.map(\.label), ["新规内容"])
    }

    /// The draft path runs on a fresh synthesis, before a report exists. Without
    /// it a new run could leak what a stored one cannot.
    func testDraftPathAlsoSeesKeyPoints() {
        var draft = ResearchDraft()
        draft.summary = "正常概要"
        draft.brief = [BriefItem(label: "A", text: "证据卡显示条款自 2027 年起施行。")]

        XCTAssertTrue(
            ReaderFacingText.findings(in: draft).contains { $0.field.hasPrefix("brief") }
        )
    }

    // MARK: - I5: the card ceiling leaves room for the gap round

    /// The gap round's candidates are appended after the first pass. A ceiling
    /// of 24 was enough for 0.75 quotes per page, but the extraction change asks
    /// for two to three, so the first pass alone could fill 24 and `prefix(24)`
    /// dropped every follow-up — the evidence that exists specifically to answer
    /// the questions the first pass could not, each paid for with a second
    /// search.
    func testCardCeilingLeavesRoomForTheGapRound() {
        XCTAssertGreaterThan(
            ResearchPipeline.maximumEvidenceCards, 24,
            "24 is what the first pass alone can produce; the gap round needs room above it"
        )
        // Deep: four extraction batches of two pages, three quotes each.
        let firstPassMaximum = 4 * 2 * 3
        XCTAssertGreaterThan(
            ResearchPipeline.maximumEvidenceCards, firstPassMaximum,
            "the ceiling must exceed what the first pass can produce, or follow-ups never fit"
        )
    }

    /// Raising the ceiling must not renumber anything: the cards and the
    /// validator both number from the same ordered candidate list, so a
    /// different order would point the model's E-numbers at other quotes.
    func testCardNumberingStaysSequentialAndOrdered() {
        let candidates = (1...40).map { index in
            EvidenceCandidate(
                url: "https://example.org/\(index)",
                title: "T\(index)",
                quote: "第 \(index) 条事实，包含数字 \(index)。",
                claim: "c",
                stance: .supports,
                fetchedAt: now
            )
        }
        let cards = ResearchPipeline.evidenceCards(from: candidates)

        XCTAssertEqual(cards.count, ResearchPipeline.maximumEvidenceCards)
        XCTAssertEqual(cards.first?.id, "E1")
        XCTAssertEqual(cards.last?.id, "E\(ResearchPipeline.maximumEvidenceCards)")
        XCTAssertEqual(
            cards.map(\.id), (1...cards.count).map { "E\($0)" },
            "numbering must be a gapless run from E1"
        )
    }

    // MARK: - I6: a truncated extraction is stated, not silent

    /// A truncated extraction reply is cut mid-object, so the parser returns nil
    /// and the whole batch disappears. The first implementation recorded nothing:
    /// no partial flag, no limitation, no retry — a page of evidence lost without
    /// a trace while the report looked complete.
    ///
    /// The pipeline records it through `state`, and the limitation text is what
    /// the reader sees. This asserts the text exists for the truncation case, so
    /// the fact has somewhere to appear.
    func testTruncationHasAReaderFacingLimitation() {
        let key = "research.limitation.truncated"
        let zh = L10n.string(key, language: .zh)
        XCTAssertNotEqual(zh, key, "a missing translation would print the raw key")
        XCTAssertFalse(zh.isEmpty)
    }
}
