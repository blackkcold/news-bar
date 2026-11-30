import XCTest
@testable import NewsBar

final class ReportValidatorTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 12))!
    }

    private func method() -> ResearchMethod {
        ResearchMethod(
            providers: ["tavily"],
            queries: ["某事件 时间线"],
            pagesRead: 2,
            recency: "30d",
            generatedAt: now,
            promptVersion: ResearchPrompts.version,
            failovers: 0
        )
    }

    private func document(
        _ url: String,
        title: String,
        text: String,
        publishedAt: Date? = nil,
        source: PageContentSource = .firecrawl
    ) -> ResearchDocument {
        ResearchDocument(
            url: url,
            title: title,
            text: text,
            publishedAt: publishedAt,
            fetchedAt: now,
            source: source
        )
    }

    private func input(
        draft: ResearchDraft,
        candidates: [EvidenceCandidate],
        documents: [ResearchDocument],
        allowedURLs: Set<String>? = nil,
        searchStatus: BurstSearchStatus = .succeeded,
        pagesRead: Int = 2,
        truncated: Bool = false,
        plannedClaims: [String] = []
    ) -> ReportValidationInput {
        var documentsByURL: [String: ResearchDocument] = [:]
        for document in documents {
            documentsByURL[document.canonicalURL] = document
        }
        let allowed = allowedURLs ?? Set(documents.map(\.canonicalURL))
            .union(candidates.map { ContentIdentity.canonicalURL($0.url) })
        return ReportValidationInput(
            draft: draft,
            candidates: candidates,
            plannedClaims: plannedClaims,
            documents: documentsByURL,
            allowedURLs: allowed,
            searchStatus: searchStatus,
            pagesRead: pagesRead,
            truncated: truncated,
            depth: .standard,
            method: method(),
            now: now,
            language: .en
        )
    }

    // MARK: - Quotes

    func testQuoteVerifierHitRatio() {
        let quote = "第一段引文内容足够长……第二段引文内容也足够长"
        let onlyFirst = "正文开头。第一段引文内容足够长。结尾。"
        XCTAssertFalse(QuoteVerifier.verified(quote: quote, in: onlyFirst))

        let both = "第一段引文内容足够长，第二段引文内容也足够长。"
        XCTAssertTrue(QuoteVerifier.verified(quote: quote, in: both))

        XCTAssertFalse(QuoteVerifier.verified(quote: "短引文", in: "短引文"))
    }

    // MARK: - Evidence

    func testEvidenceOutsideAllowedURLsIsDropped() {
        let candidate = EvidenceCandidate(
            url: "https://evil.example.com/story",
            title: "Untrusted",
            quote: "这是一段足够长的引文内容。",
            claim: "某事发生",
            stance: .supports,
            fetchedAt: now
        )
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: [candidate],
                documents: [],
                allowedURLs: ["https://www.reuters.com/story"]
            )
        )

        XCTAssertTrue(report.evidence.isEmpty)
        XCTAssertEqual(report.verification?.verdict, .unverified)
    }

    func testSameURLMergesEvidenceAndRemapsIDs() {
        let url = "https://www.reuters.com/story"
        let text = "公司确认新品将于十月发布。渠道随后确认了到货时间。"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "渠道随后确认了到货时间。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.claims = [
            ClaimCheck(claim: "十月发布", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: text)]
            )
        )

        XCTAssertEqual(report.evidence.count, 1)
        XCTAssertEqual(report.evidence.first?.id, "E1")
        XCTAssertEqual(report.verification?.claims.first?.evidenceIDs, ["E1"])
        XCTAssertTrue(report.evidence.first?.quoteVerified == true)
    }

    // MARK: - Timeline

    func testTimelineKeepsNodesWithoutResolvableEvidenceAndLowersConfidence() {
        let url = "https://www.reuters.com/story"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.timeline = [
            TimelineNode(date: "2026-10-01", title: "发布", detail: "发布", evidenceIDs: ["E1"]),
            TimelineNode(date: "2026-10-02", title: "无据", detail: "无据", evidenceIDs: []),
            TimelineNode(date: "2026-10-03", title: "坏引用", detail: "坏引用", evidenceIDs: ["E404"]),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: "公司确认新品将于十月发布。")]
            )
        )

        XCTAssertEqual(report.timeline.map(\.title), ["发布", "无据", "坏引用"])
        XCTAssertEqual(report.timeline.first?.evidenceIDs, ["E1"])
        XCTAssertEqual(report.timeline.dropFirst().map(\.confidence), [.low, .low])
        XCTAssertTrue(report.limitations.contains(L10n.string("research.limitation.noTimeline", language: .en)))
        XCTAssertTrue(
            report.limitations.contains(
                L10n.string("research.limitation.unverifiedTimeline", language: .en, 2)
            )
        )
    }

    func testTimelineNormalizesModelEvidenceIDs() {
        let url = "https://www.reuters.com/story"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.timeline = [
            TimelineNode(date: "2026-10-01", title: "一", detail: "一", evidenceIDs: [" e1 "]),
            TimelineNode(date: "2026-10-02", title: "二", detail: "二", evidenceIDs: ["1"]),
            TimelineNode(date: "2026-10-03", title: "三", detail: "三", evidenceIDs: ["E01"]),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: "公司确认新品将于十月发布。")]
            )
        )

        XCTAssertEqual(report.timeline.map(\.evidenceIDs), [["E1"], ["E1"], ["E1"]])
    }

    func testTimelineDuplicatePrefersSourcedNode() {
        let url = "https://www.reuters.com/story"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.timeline = [
            TimelineNode(date: "2026-10-01", title: "发布", detail: "无来源版本", evidenceIDs: []),
            TimelineNode(date: "2026-10-01", title: "发布", detail: "有来源版本", evidenceIDs: ["E1"]),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: "公司确认新品将于十月发布。")]
            )
        )

        XCTAssertEqual(report.timeline.count, 1)
        XCTAssertEqual(report.timeline.first?.detail, "有来源版本")
        XCTAssertEqual(report.timeline.first?.evidenceIDs, ["E1"])
    }

    func testOnlyUnverifiedTimelineIsInsufficient() {
        let url = "https://www.reuters.com/story"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.timeline = [
            TimelineNode(date: "2026-10-01", title: "无据", detail: "无据", evidenceIDs: ["E404"]),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: "公司确认新品将于十月发布。")]
            )
        )

        XCTAssertEqual(report.timeline.count, 1)
        XCTAssertTrue(report.timeline.first?.evidenceIDs.isEmpty == true)
        XCTAssertTrue(
            report.limitations.contains(
                L10n.string("research.limitation.insufficient", language: .en)
            )
        )
    }

    func testEvidenceCardIDsStayAlignedWithValidatedEvidence() {
        let validURL = "https://www.reuters.com/story"
        let allowed = Set([ContentIdentity.canonicalURL(validURL)])
        let candidates = [
            EvidenceCandidate(
                url: "https://evil.example.com/story",
                title: "Untrusted",
                quote: "这是一段足够长的引文内容。",
                claim: "某事发生",
                stance: .supports,
                fetchedAt: now
            ),
            EvidenceCandidate(
                url: "https://other.example.com/story",
                title: "Empty quote",
                quote: "\u{200B}",
                claim: "某事发生",
                stance: .supports,
                fetchedAt: now
            ),
            EvidenceCandidate(
                url: validURL,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        let eligible = EvidenceIdentity.ordered(candidates, allowedURLs: allowed)
        let cards = ResearchPipeline.evidenceCards(from: eligible)
        XCTAssertEqual(cards.map(\.id), ["E1"])
        XCTAssertEqual(cards.first?.url, validURL)

        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.timeline = [
            TimelineNode(date: "2026-10-01", title: "发布", detail: "发布", evidenceIDs: [cards[0].id]),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(validURL, title: "Reuters", text: "公司确认新品将于十月发布。")],
                allowedURLs: allowed
            )
        )

        XCTAssertEqual(report.evidence.map(\.id), ["E1"])
        XCTAssertEqual(report.timeline.first?.evidenceIDs, ["E1"])
    }

    func testTimelineSortsAndMergesSameDayTitle() {
        let url = "https://www.reuters.com/story"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.timeline = [
            TimelineNode(date: "2026-10-05", title: "后续", detail: "后续", evidenceIDs: ["E1"]),
            TimelineNode(date: "2026-10-01", title: "发布", detail: "发布", evidenceIDs: ["E1"]),
            TimelineNode(date: "2026-10-05", title: "后续", detail: "重复", evidenceIDs: ["E1"]),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: "公司确认新品将于十月发布。")]
            )
        )

        XCTAssertEqual(report.timeline.map(\.title), ["发布", "后续"])
        XCTAssertEqual(report.timeline.first?.sortDate.map { TimelineDateParser.dayKey($0, calendar: calendar) }, "2026-10-01")
    }

    func testOutOfRangeDateIsClearedAndConfidenceLowered() {
        let url = "https://www.reuters.com/story"
        let candidates = [
            EvidenceCandidate(
                url: url,
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "概述"
        draft.timeline = [
            TimelineNode(
                date: "1970-01-01",
                title: "旧日期",
                detail: "旧日期",
                sortDate: Date(timeIntervalSince1970: 0),
                precision: .day,
                evidenceIDs: ["E1"],
                confidence: .high
            ),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "Reuters", text: "公司确认新品将于十月发布。")]
            )
        )

        XCTAssertNil(report.timeline.first?.sortDate)
        XCTAssertEqual(report.timeline.first?.confidence, .medium)
    }

    // MARK: - Verdict

    // MARK: - Angle persistence

    /// The angle label has to survive validation, not just extraction.
    ///
    /// `EvidenceItem.angle` defaults to nil, so every `EvidenceItem(...)` rebuild
    /// that omits it silently erases the label. Two places did: the same-URL
    /// merge (a verified quote replacing an unverified one) and the syndication
    /// grouping pass. Both were verified by mutation — putting `angle:` back out
    /// of either leaves the suite green while the stored report has no labels,
    /// which is the second reason 89.8% of this machine's reports had zero angle
    /// coverage.
    func testAngleSurvivesTheVerifiedQuoteRebuild() {
        let url = "https://www.reuters.com/story"
        let quote = "去年同期的销量是 2,840 万台，今年降至 2,400 万台。"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "销量下降", status: .supports, evidenceIDs: ["E1"], note: ""),
        ]
        // Same URL twice: the first candidate is unverified (its quote is not in
        // the document), the second is, so the merge takes the verified branch
        // and rebuilds the item.
        let candidates = [
            EvidenceCandidate(
                url: url, title: "销量", quote: "这句话不在页面里。", claim: "销量下降",
                stance: .supports, angle: .time, fetchedAt: now
            ),
            EvidenceCandidate(
                url: url, title: "销量", quote: quote, claim: "销量下降",
                stance: .supports, angle: .compare, fetchedAt: now
            ),
        ]
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "销量", text: quote)]
            )
        )

        XCTAssertEqual(report.evidence.count, 1, "one URL is one item")
        XCTAssertTrue(
            report.evidence.first?.quoteVerified == true,
            "the fixture must take the verified branch, or this tests the wrong path"
        )
        XCTAssertNotNil(
            report.evidence.first?.angle,
            "the verified-quote rebuild dropped the angle label"
        )
        XCTAssertEqual(
            report.evidence.first?.angle, .compare,
            "the incoming label wins: it belongs to the quote that was kept"
        )
    }

    /// A label the stored item already has must not be erased by a later
    /// candidate that carries none.
    ///
    /// The fixture is the only shape that exercises `item.angle ?? existing.angle`:
    /// the stored item is unverified but labelled, the incoming one is verified
    /// but unlabelled. The verified branch rebuilds the item, so a bare
    /// `angle: item.angle` would write nil over a label that was already known.
    func testAngleIsNotErasedByAnUnlabelledDuplicate() {
        let url = "https://www.reuters.com/story"
        let quote = "排名方面，前五名全部是 iPhone。"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "排名靠前", status: .supports, evidenceIDs: ["E1"], note: ""),
        ]
        let candidates = [
            // Unverified (its quote is not on the page) but already labelled.
            EvidenceCandidate(
                url: url, title: "排名", quote: "这句话不在页面里。", claim: "排名靠前",
                stance: .supports, angle: .structure, fetchedAt: now
            ),
            // Verified, but the model did not label it.
            EvidenceCandidate(
                url: url, title: "排名", quote: quote, claim: "排名靠前",
                stance: .supports, angle: nil, fetchedAt: now
            ),
        ]
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [document(url, title: "排名", text: quote)]
            )
        )

        XCTAssertEqual(report.evidence.count, 1)
        XCTAssertTrue(
            report.evidence.first?.quoteVerified == true,
            "the fixture must take the verified branch, or the merge is not exercised"
        )
        XCTAssertEqual(
            report.evidence.first?.angle, .structure,
            "an incoming item without a label must not erase the one already stored"
        )
    }

    /// The syndication grouping pass rebuilds every grouped item. It was the
    /// third place the label disappeared.
    func testAngleSurvivesSyndicationGrouping() {
        let urlA = "https://www.bbc.com/news/articles/cm15ekqvlezeo"
        let urlB = "https://www.bbc.co.uk/news/articles/cm15ekqvlezeo"
        let quote = "该公司确认交易已完成，金额为 12 亿美元。"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "交易完成", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]
        let candidates = [
            EvidenceCandidate(
                url: urlA, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, angle: .structure, fetchedAt: now
            ),
            EvidenceCandidate(
                url: urlB, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, angle: .structure, fetchedAt: now
            ),
        ]
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(urlA, title: "交易完成", text: quote),
                    document(urlB, title: "交易完成", text: quote),
                ]
            )
        )

        XCTAssertEqual(
            report.evidence.compactMap(\.syndicationGroup).count, 2,
            "the fixture must actually group, or this tests the wrong path"
        )
        XCTAssertTrue(
            report.evidence.allSatisfy { $0.angle == .structure },
            "syndication grouping dropped the angle label"
        )
    }

    private func confirmableDraft() -> ResearchDraft {
        var draft = ResearchDraft()
        draft.summary = "两家独立媒体确认了发布。"
        draft.overview = "公司发布新品，随后多家媒体确认。"
        draft.claims = [
            ClaimCheck(claim: "十月发布", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]
        draft.timeline = [
            TimelineNode(date: "2026-10-01", title: "发布", detail: "公司发布新品", evidenceIDs: ["E1"]),
            TimelineNode(date: "2026-10-02", title: "确认", detail: "第二家媒体确认", evidenceIDs: ["E2"]),
            TimelineNode(date: "2026-10-03", title: "跟进", detail: "后续报道", evidenceIDs: ["E1"]),
        ]
        return draft
    }

    private func confirmableCandidates(refutesSecond: Bool = false) -> [EvidenceCandidate] {
        [
            EvidenceCandidate(
                url: "https://www.reuters.com/story",
                title: "Reuters",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
            EvidenceCandidate(
                url: "https://www.bbc.com/story",
                title: "BBC",
                quote: refutesSecond ? "公司否认了十月发布的说法。" : "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: refutesSecond ? .refutes : .supports,
                fetchedAt: now
            ),
        ]
    }

    private func confirmableDocuments() -> [ResearchDocument] {
        [
            document("https://www.reuters.com/story", title: "Reuters", text: "公司确认新品将于十月发布。"),
            document("https://www.bbc.com/story", title: "BBC", text: "公司确认新品将于十月发布。"),
        ]
    }

    func testConfirmedVerdictWithTwoIndependentTierOneSources() {
        let report = ReportValidator.validate(
            input(draft: confirmableDraft(), candidates: confirmableCandidates(), documents: confirmableDocuments())
        )

        XCTAssertEqual(report.verification?.verdict, .confirmed)
        XCTAssertEqual(report.verification?.strength, 3)
        XCTAssertEqual(report.verification?.independentSources, 2)
        XCTAssertEqual(report.verification?.claims.first?.status, .supports)
        XCTAssertEqual(report.searchStatus, .succeeded)
        XCTAssertEqual(report.promptVersion, ResearchPrompts.version)
    }

    /// A research house's own measurement now counts as a first-party source.
    ///
    /// This is the end-to-end consequence of the catalog change, and it is the
    /// reason for it: before, Counterpoint was an unknown domain (tier 3), so a
    /// claim it supported alone plus one industry outlet stayed `.unclear` and
    /// the report could never reach a verified verdict — while telling the
    /// reader a first-hand sales measurement was as weak as a reblog of it.
    func testResearchHouseMeasurementReachesMostlyConfirmed() {
        let researchURL = "https://counterpointresearch.com/en/insights/china-double-11-smartphone-sales"
        let outletURL = "https://www.sohu.com/a/1102272645_120491808"
        let quote = "2026年双十一期间中国智能手机销量同比下降17%。"

        var draft = ResearchDraft()
        draft.summary = "销量同比下降。"
        draft.overview = "调研机构发布数据，行业媒体报道。"
        draft.claims = [
            ClaimCheck(claim: "双十一手机销量同比下降", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]

        let candidates = [
            EvidenceCandidate(
                url: researchURL,
                title: "Counterpoint Research",
                quote: quote,
                claim: "双十一手机销量同比下降",
                stance: .supports,
                fetchedAt: now
            ),
            EvidenceCandidate(
                url: outletURL,
                title: "搜狐科技",
                quote: quote,
                claim: "双十一手机销量同比下降",
                stance: .supports,
                fetchedAt: now
            ),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(researchURL, title: "Counterpoint Research", text: quote),
                    document(outletURL, title: "搜狐科技", text: quote),
                ]
            )
        )

        XCTAssertEqual(report.verification?.verdict, .mostlyConfirmed)
        // One tier-1 domain and no third independent domain: strength 2, not 3.
        XCTAssertEqual(report.verification?.strength, 2)
        XCTAssertEqual(report.verification?.claims.first?.status, .supports)
        // The reader-visible warning about weak sourcing must be gone, since a
        // first-party measurement is now among the sources.
        XCTAssertFalse(
            report.limitations.contains(L10n.string("research.limitation.lowTier", language: .en))
        )
    }

    /// The promotion must not lift everything else with it: an industry outlet
    /// on its own still cannot certify a claim, and the low-tier warning still
    /// fires for that report.
    func testIndustryOutletAloneStillStaysUnverified() {
        let quote = "据行业媒体报道，双十一手机销量同比下降。"
        var draft = ResearchDraft()
        draft.summary = "销量下降。"
        draft.overview = "行业媒体报道。"
        draft.claims = [
            ClaimCheck(claim: "双十一手机销量同比下降", status: .supports, evidenceIDs: ["E1"], note: ""),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: [
                    EvidenceCandidate(
                        url: "https://www.sohu.com/a/1",
                        title: "搜狐科技",
                        quote: quote,
                        claim: "双十一手机销量同比下降",
                        stance: .supports,
                        fetchedAt: now
                    ),
                ],
                documents: [document("https://www.sohu.com/a/1", title: "搜狐科技", text: quote)]
            )
        )

        XCTAssertEqual(report.verification?.verdict, .unverified)
        XCTAssertEqual(report.verification?.strength, 0)
        XCTAssertTrue(
            report.limitations.contains(L10n.string("research.limitation.lowTier", language: .en))
        )
    }

    func testMixedVerdictWhenTierOneSourcesDisagree() {
        let report = ReportValidator.validate(
            input(
                draft: confirmableDraft(),
                candidates: confirmableCandidates(refutesSecond: true),
                documents: [
                    document("https://www.reuters.com/story", title: "Reuters", text: "公司确认新品将于十月发布。"),
                    document("https://www.bbc.com/story", title: "BBC", text: "公司否认了十月发布的说法。"),
                ]
            )
        )

        XCTAssertEqual(report.verification?.verdict, .mixed)
        XCTAssertEqual(report.verification?.claims.first?.status, .unclear)
    }

    func testPagesReadZeroForcesUnverified() {
        let report = ReportValidator.validate(
            input(
                draft: confirmableDraft(),
                candidates: confirmableCandidates(),
                documents: confirmableDocuments(),
                pagesRead: 0
            )
        )

        XCTAssertEqual(report.verification?.verdict, .unverified)
        XCTAssertTrue(report.limitations.contains(L10n.string("research.limitation.notOnline", language: .en)))
    }

    func testSearchFailureForcesUnverified() {
        let report = ReportValidator.validate(
            input(
                draft: confirmableDraft(),
                candidates: confirmableCandidates(),
                documents: confirmableDocuments(),
                searchStatus: .failed
            )
        )

        XCTAssertEqual(report.verification?.verdict, .unverified)
    }

    func testSyndicatedCopiesCountAsOneIndependentSource() {
        let body = String(repeating: "同一篇通稿的正文内容，用于识别转载。", count: 40)
        let urlA = "https://www.reuters.com/story"
        let urlB = "https://www.bbc.com/story"
        let candidates = [
            EvidenceCandidate(
                url: urlA,
                title: "公司发布新品",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
            EvidenceCandidate(
                url: urlB,
                title: "公司发布新品",
                quote: "公司确认新品将于十月发布。",
                claim: "十月发布",
                stance: .supports,
                fetchedAt: now
            ),
        ]
        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "十月发布", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(urlA, title: "公司发布新品", text: body),
                    document(urlB, title: "公司发布新品", text: body),
                ]
            )
        )

        XCTAssertEqual(report.evidence.compactMap(\.syndicationGroup).count, 2)
        XCTAssertEqual(report.verification?.independentSources, 1)
        XCTAssertNotEqual(report.verification?.verdict, .confirmed)
    }

    // MARK: - Publisher identity

    /// BBC serves one article on two domains under the same path. Before the
    /// publisher catalog these counted as two independent sources, and a report
    /// citing both could reach `confirmed` on one newsroom.
    ///
    /// The path comparison is what makes this work on snippet-only evidence:
    /// both duplicates on this machine had no full page text, so a body
    /// similarity check could never merge them.
    func testSamePublisherSameStoryCountsOnce() {
        let path = "/news/articles/cm15ekqvlezeo"
        let urlA = "https://www.bbc.com\(path)"
        let urlB = "https://www.bbc.co.uk\(path)"
        let quote = "该公司确认交易已完成。"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "交易完成", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]
        let candidates = [
            EvidenceCandidate(
                url: urlA, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, fetchedAt: now
            ),
            EvidenceCandidate(
                url: urlB, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, fetchedAt: now
            ),
        ]
        // Snippets, not pages: the real duplicates were snippet-only, and this
        // is the case the body-similarity path cannot solve.
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(urlA, title: "交易完成", text: quote, source: .snippet),
                    document(urlB, title: "交易完成", text: quote, source: .snippet),
                ]
            )
        )

        XCTAssertEqual(report.evidence.compactMap(\.syndicationGroup).count, 2)
        XCTAssertEqual(
            report.verification?.independentSources, 1,
            "bbc.com and bbc.co.uk are one newsroom, not two"
        )
        XCTAssertNotEqual(
            report.verification?.verdict, .confirmed,
            "one newsroom must not satisfy a two-independent-source threshold"
        )
    }

    /// Two different articles from one publisher are still two pages, but only
    /// one source. They must not be marked as syndicated copies either: the
    /// evidence inspector renders "syndicated copy merged" from that flag, and
    /// these are not copies.
    func testSamePublisherDifferentStoriesAreNotMerged() {
        let urlA = "https://www.bbc.com/news/articles/cm15ekqvlezeo"
        let urlB = "https://www.bbc.co.uk/news/articles/zz99different"
        let quote = "该公司确认交易已完成。"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "交易完成", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]
        let candidates = [
            EvidenceCandidate(
                url: urlA, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, fetchedAt: now
            ),
            EvidenceCandidate(
                url: urlB, title: "另一条报道", quote: quote, claim: "交易完成",
                stance: .supports, fetchedAt: now
            ),
        ]
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(urlA, title: "交易完成", text: quote, source: .snippet),
                    document(urlB, title: "另一条报道", text: quote, source: .snippet),
                ]
            )
        )

        XCTAssertTrue(
            report.evidence.compactMap(\.syndicationGroup).isEmpty,
            "different stories from one publisher are not syndicated copies"
        )
        XCTAssertEqual(
            report.verification?.independentSources, 1,
            "one publisher is still one independent source"
        )
        // The verdict assertion is the one that matters: it is the only place
        // that catches the key-space slip in `independentPublishers(for:stance:)`.
        // Verified by mutation — reverting that one function to `item.domain`
        // left all 28 tests green while it promoted exactly this scenario from
        // `unverified` to `mostlyConfirmed` (strength 2, claim `.supports`),
        // because `supportPublishers` regained two members and the claim passed the
        // "two supporting sources" gate. The source count still displayed 1, so
        // the report would have looked cautious while claiming to be mostly
        // confirmed by one newsroom.
        XCTAssertEqual(
            report.verification?.verdict, .unverified,
            "one newsroom cannot support a claim twice over"
        )
        XCTAssertEqual(
            report.verification?.strength, 0,
            "no strength may be granted on a single publisher's word"
        )
    }

    /// A shared path across two *different* publishers is a coincidence, not a
    /// copy. `example.com/story` and `other.com/story` are two newsrooms.
    func testSamePathAcrossDifferentPublishersIsNotMerged() {
        let path = "/news/articles/cm15ekqvlezeo"
        let urlA = "https://www.reuters.com\(path)"
        let urlB = "https://www.bbc.com\(path)"
        let quote = "该公司确认交易已完成。"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "交易完成", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]
        let candidates = [
            EvidenceCandidate(
                url: urlA, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, fetchedAt: now
            ),
            EvidenceCandidate(
                url: urlB, title: "交易完成", quote: quote, claim: "交易完成",
                stance: .supports, fetchedAt: now
            ),
        ]
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(urlA, title: "交易完成", text: quote, source: .snippet),
                    document(urlB, title: "交易完成", text: quote, source: .snippet),
                ]
            )
        )

        XCTAssertTrue(
            report.evidence.compactMap(\.syndicationGroup).isEmpty,
            "the path rule must only apply within one publisher"
        )
        XCTAssertEqual(report.verification?.independentSources, 2)
    }

    /// Xinhua's two domains are one agency; China News Service is a *different*
    /// agency and must stay independent. Merging them would delete a source.
    func testXinhuaIsOnePublisherButChinaNewsServiceIsNot() {
        let quote = "访问于当日结束。"
        let urls = [
            "https://www.news.cn/20261118/d197bc6781384fc7ae8218c78c022ae9/c.html",
            "https://app.xinhuanet.com/news/article.html?articleId=20261118fab1af22263a42bb9a",
            "https://www.chinanews.com.cn/gn/2026/11-18/10733813.shtml",
        ]

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "访问结束", status: .supports, evidenceIDs: ["E1", "E2", "E3"], note: ""),
        ]
        let candidates = urls.map { url in
            EvidenceCandidate(
                url: url, title: "访问结束", quote: quote, claim: "访问结束",
                stance: .supports, fetchedAt: now
            )
        }
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: urls.map { document($0, title: "访问结束", text: quote, source: .snippet) }
            )
        )

        XCTAssertEqual(
            report.verification?.independentSources, 2,
            "Xinhua's two domains collapse to one; China News Service stays its own source"
        )
    }

    /// Two different newsrooms running one wire story are still one source, but
    /// only provable from full pages: a shared snippet is one sentence, and one
    /// sentence is not evidence that two articles are the same article.
    ///
    /// Both titles are deliberately **equal**: with different titles the title
    /// gate would reject the pair before the body check ever ran, and this test
    /// would pass without exercising the `isFullText` guard it exists for.
    /// Verified by mutation — deleting that guard used to keep this test green.
    func testSnippetBodiesNeverMergeAcrossPublishers() {
        let quote = "公司确认新品将于十月发布。"
        let urlA = "https://www.reuters.com/story"
        let urlB = "https://www.bbc.com/story"

        var draft = confirmableDraft()
        draft.claims = [
            ClaimCheck(claim: "十月发布", status: .supports, evidenceIDs: ["E1", "E2"], note: ""),
        ]
        let candidates = [
            EvidenceCandidate(
                url: urlA, title: "公司发布新品", quote: quote, claim: "十月发布",
                stance: .supports, fetchedAt: now
            ),
            EvidenceCandidate(
                url: urlB, title: "公司发布新品", quote: quote, claim: "十月发布",
                stance: .supports, fetchedAt: now
            ),
        ]
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: candidates,
                documents: [
                    document(urlA, title: "公司发布新品", text: quote, source: .snippet),
                    document(urlB, title: "公司发布新品", text: quote, source: .snippet),
                ]
            )
        )

        XCTAssertTrue(
            report.evidence.compactMap(\.syndicationGroup).isEmpty,
            "a snippet cannot prove two articles are the same article"
        )
        XCTAssertEqual(report.verification?.independentSources, 2)
    }

    /// The strength count has to use the same key space as the source count.
    /// When only the set changed, this loop still compared against
    /// `item.domain`, matched nothing, and demoted every confirmed report to
    /// strength 1 — without failing a single test.
    func testStrengthIsCountedInPublisherKeySpace() {
        let report = ReportValidator.validate(
            input(
                draft: confirmableDraft(),
                candidates: confirmableCandidates(),
                documents: confirmableDocuments()
            )
        )

        XCTAssertEqual(report.verification?.verdict, .confirmed)
        XCTAssertEqual(
            report.verification?.strength, 3,
            "two independent tier-1 publishers; a key-space mismatch would read as strength 1"
        )
    }

    /// The slug rule must reject container paths. If it compared whole paths,
    /// a query-driven site would merge every article it publishes.
    func testStoryPathRejectsContainerPathsAndAcceptsSlugs() {
        XCTAssertEqual(
            ReportValidator.storyPath("https://www.bbc.com/news/articles/cm15ekqvlezeo"),
            "cm15ekqvlezeo"
        )
        XCTAssertEqual(
            ReportValidator.storyPath("https://www.bbc.co.uk/news/articles/cm15ekqvlezeo"),
            "cm15ekqvlezeo"
        )
        // Container pages share a path but are not one story.
        XCTAssertEqual(ReportValidator.storyPath("https://a.example/news/articles"), "")
        XCTAssertEqual(ReportValidator.storyPath("https://a.example/"), "")
        XCTAssertEqual(ReportValidator.storyPath("https://a.example/news/article.html"), "")

        // The query is dropped on purpose, and *that* is what this asserts: the
        // same slug behind two different queries is one story. The previous
        // version of this check used `article.html?id=1`, which returns "" only
        // because `article` is shorter than the 12-character floor — it proved
        // nothing about the query.
        XCTAssertEqual(
            ReportValidator.storyPath("https://a.example/news/cm15ekqvlezeo?id=1"),
            ReportValidator.storyPath("https://a.example/news/cm15ekqvlezeo?id=2"),
            "publisher-specific query parameters must not split one story"
        )
        XCTAssertEqual(
            ReportValidator.storyPath("https://a.example/news/cm15ekqvlezeo?syn-25a6b1a6=1"),
            "cm15ekqvlezeo",
            "the tracking parameter ft.com keeps must not change the key"
        )
        // A real slug does differ, and that is what keeps two articles apart.
        XCTAssertNotEqual(
            ReportValidator.storyPath("https://a.example/news/cm15ekqvlezeo"),
            ReportValidator.storyPath("https://a.example/news/zz99different")
        )
        // A bare word is a container, not an id, even when it is long enough.
        XCTAssertEqual(
            ReportValidator.storyPath("https://a.example/news/breaking-news-today"),
            "",
            "a long word without a number is a section page, not a story"
        )
    }

    func testTruncationAddsLimitation() {
        let report = ReportValidator.validate(
            input(
                draft: confirmableDraft(),
                candidates: confirmableCandidates(),
                documents: confirmableDocuments(),
                truncated: true
            )
        )

        XCTAssertTrue(report.limitations.contains(L10n.string("research.limitation.truncated", language: .en)))
    }

    /// A quantitative timeline title is the most useful line on the popup's
    /// first screen and the easiest one to fabricate. The validator is where
    /// the deterministic check belongs: the model never grades its own numbers.
    func testUnsupportedTitleNumberAddsLimitationWithoutDroppingTheNode() {
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "背景。"
        draft.timeline = [
            TimelineNode(
                date: "2026-10-01",
                title: "销量降 17%",
                detail: "",
                evidenceIDs: ["E1"],
                confidence: .high
            )
        ]

        let quote = "公司确认新品将于十月发布，未披露具体幅度。"
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: [
                    EvidenceCandidate(
                        url: "https://www.reuters.com/a",
                        title: "Reuters",
                        quote: quote,
                        claim: "发布",
                        stance: .supports,
                        publishedAt: now
                    )
                ],
                documents: [document("https://www.reuters.com/a", title: "Reuters", text: quote)],
                plannedClaims: ["发布"]
            )
        )

        XCTAssertEqual(report.timeline.count, 1, "An unsupported number warns; it does not delete evidence.")
        XCTAssertEqual(report.timeline.first?.title, "销量降 17%")
        XCTAssertEqual(report.timeline.first?.evidenceIDs, ["E1"])
        XCTAssertTrue(
            report.limitations.contains(
                L10n.string("research.limitation.unverifiedFigures", language: .en)
            )
        )
    }

    /// A supported number must not trigger the warning, or the line becomes
    /// noise on every report that happens to quote a figure correctly.
    func testSupportedTitleNumberDoesNotAddLimitation() {
        var draft = ResearchDraft()
        draft.summary = "摘要"
        draft.overview = "背景。"
        draft.timeline = [
            TimelineNode(
                date: "2026-10-01",
                title: "销量 2840 万台",
                detail: "",
                evidenceIDs: ["E1"],
                confidence: .high
            )
        ]

        let quote = "今年双十一手机销量 2,840 万台，同比下降。"
        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: [
                    EvidenceCandidate(
                        url: "https://www.reuters.com/a",
                        title: "Reuters",
                        quote: quote,
                        claim: "销量",
                        stance: .supports,
                        publishedAt: now
                    )
                ],
                documents: [document("https://www.reuters.com/a", title: "Reuters", text: quote)],
                plannedClaims: ["销量"]
            )
        )

        XCTAssertFalse(
            report.limitations.contains(
                L10n.string("research.limitation.unverifiedFigures", language: .en)
            )
        )
    }

    func testZeroEvidenceProducesNoClaimsEvenWhenClaimsWerePlanned() {
        var draft = ResearchDraft()
        draft.summary = "背景梳理"
        draft.overview = "公司预告新品，细节未确认。"
        draft.claims = [
            ClaimCheck(claim: "计划中的主张", status: nil, evidenceIDs: [], note: "")
        ]

        let report = ReportValidator.validate(
            input(
                draft: draft,
                candidates: [],
                documents: [],
                searchStatus: .succeeded,
                pagesRead: 0,
                plannedClaims: ["计划中的主张"]
            )
        )

        // A claim without evidence is a question, not a conclusion. The UI
        // shows an evidence-gap card instead of "5 claims · 0 evidence".
        XCTAssertEqual(report.verification?.claims.count, 0)
        XCTAssertEqual(report.verification?.verdict, .unverified)
        XCTAssertEqual(report.verification?.strength, 0)
        XCTAssertTrue(
            report.limitations.contains(
                L10n.string("research.limitation.noEvidence", language: .en)
            )
        )
    }
}
