import XCTest
@testable import NewsBar

/// Key points on the first screen: the gates that decide which ones survive,
/// and the compatibility rule that keeps every older report readable.
///
/// The feature exists because the first screen was one prose block. Measured on
/// this machine, 43% of reports added two or fewer figures beyond the source
/// article, and the median overview is ten lines — a reader could not see the
/// substance without reading all of it. These tests pin the two properties that
/// make the cards worth their height: each one carries something checkable, and
/// a card with no verified quote is marked as background rather than passed off
/// as confirmed.
final class ResearchBriefTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func evidence(_ id: String, url: String) -> EvidenceItem {
        EvidenceItem(
            id: id,
            url: url,
            canonicalURL: ContentIdentity.canonicalURL(url),
            domain: URL(string: url)?.host ?? "",
            title: "T",
            publishedAt: nil,
            quote: "Q",
            quoteVerified: true,
            stance: .supports,
            tier: .major,
            syndicationGroup: nil,
            fetchedAt: now
        )
    }

    // MARK: - Substance gate

    /// A card that only restates the headline costs a line on the first screen
    /// and adds nothing. This is the gate that makes the row worth its height.
    func testCardWithoutASubstantiveDetailIsDropped() {
        let kept = ReportValidator.validatedBrief(
            [
                BriefItem(label: "影响", text: "政策影响深远，值得关注。"),
                BriefItem(label: "施行时间", text: "2027 年 3 月 21 日起施行。"),
            ],
            evidence: []
        )

        XCTAssertEqual(kept.count, 1, "a card with no figure, date or name is noise")
        XCTAssertEqual(kept.first?.label, "施行时间")
    }

    /// Chinese numerals must not satisfy the figure test.
    ///
    /// This targets `containsFigureDateOrAttribution`, the strict predicate.
    /// `Character.isNumber` is true for 一, 二, 三, so 一次 and 三家 would pass a
    /// `isNumber` check — the same trap that made timeline figure checking
    /// report false positives on Chinese titles.
    func testChineseNumeralsDoNotCountAsFigures() {
        XCTAssertFalse(
            ReportValidator.containsFigureDateOrAttribution("这是一次重要的政策调整，影响三家银行。"),
            "Chinese numerals must not satisfy the figure test"
        )
        XCTAssertTrue(
            ReportValidator.containsFigureDateOrAttribution("官方称「罚息由双方协商确定」。"),
            "an attributed name counts"
        )
        XCTAssertTrue(
            ReportValidator.containsFigureDateOrAttribution("涉及 1.2 万个充电宝。"),
            "an ASCII figure counts"
        )
    }

    /// A Chinese-only date is a date. 「十月」 has no ASCII digit but pins the
    /// card to a moment, which is exactly what the reader needs.
    func testChineseDateCounts() {
        XCTAssertTrue(ReportValidator.containsFigureDateOrAttribution("十月起施行。"))
        XCTAssertTrue(ReportValidator.containsFigureDateOrAttribution("十一月二十四日召开。"))
    }

    /// A bare 年 is not a date: 今年, 去年 and 明年 appear in any sentence about
    /// anything, so accepting them would pass everything.
    func testBareYearCharacterIsNotADate() {
        XCTAssertFalse(
            ReportValidator.containsFigureDateOrAttribution("今年的表现好于往年。"),
            "今年 is not a date; admitting it would defeat the predicate"
        )
    }

    /// A judgment about the story is not a fact from it.
    ///
    /// This is the density floor, which is what `hasSubstance` guarantees: a
    /// sentence built entirely of evaluation vocabulary is dropped. It is a
    /// sieve, not a proof — 「今年的表现好于往年」 survives it because it is not
    /// made of the listed phrases. The prompts carry the real requirement; this
    /// only stops a card that says nothing at all from taking a line.
    func testVacuousJudgmentIsDroppedByDensity() {
        XCTAssertFalse(ReportValidator.hasSubstance("政策影响深远，值得关注。"))
        XCTAssertFalse(ReportValidator.hasSubstance("这一情况值得注意。"))
        XCTAssertTrue(
            ReportValidator.hasSubstance("取消贷款罚息利率上下限。"),
            "the substance of a rule has no figure and must still survive"
        )
    }

    // MARK: - Evidence remapping

    /// The IDs a card cites must be the ones the report kept. A stale ID is
    /// dropped, and a card whose IDs all vanish becomes background instead of
    /// claiming verification it no longer has.
    func testStaleEvidenceIDsAreDroppedAndTheCardBecomesBackground() {
        let kept = ReportValidator.validatedBrief(
            [BriefItem(label: "内容", text: "取消上下限，涉及 1.2 万笔贷款。", evidenceIDs: ["E9"])],
            evidence: [evidence("E1", url: "https://example.org/a")]
        )

        XCTAssertEqual(kept.count, 1)
        XCTAssertTrue(
            kept.first?.evidenceIDs.isEmpty == true,
            "an ID that no longer exists must not survive as a citation"
        )
    }

    func testLiveEvidenceIDsSurvive() {
        let kept = ReportValidator.validatedBrief(
            [BriefItem(label: "内容", text: "取消上下限，涉及 1.2 万笔贷款。", evidenceIDs: ["E1"])],
            evidence: [evidence("E1", url: "https://example.org/a")]
        )

        XCTAssertEqual(kept.first?.evidenceIDs, ["E1"])
    }

    /// Duplicate cards are one card. The model occasionally repeats a point
    /// under two labels, and two rows saying the same thing is worse than one.
    func testDuplicateCardsCollapse() {
        let text = "2027 年 3 月 21 日起施行。"
        let kept = ReportValidator.validatedBrief(
            [
                BriefItem(label: "施行时间", text: text),
                BriefItem(label: "生效日期", text: text),
            ],
            evidence: []
        )

        XCTAssertEqual(kept.count, 1)
    }

    /// Five is the ceiling: at 620pt wide the row is ~290pt tall and the
    /// measured overview needs ~260pt. More than five would push the prose off
    /// the first screen, which is the failure the reading sheet was rewritten
    /// to remove.
    func testAtMostFiveCardsSurvive() {
        let cards = (1...8).map {
            BriefItem(label: "第 \($0) 条", text: "第 \($0) 条涉及 \($0) 项调整。")
        }
        XCTAssertEqual(ReportValidator.validatedBrief(cards, evidence: []).count, 5)
    }

    func testEmptyTextIsDropped() {
        let kept = ReportValidator.validatedBrief(
            [BriefItem(label: "空", text: "   ")],
            evidence: []
        )
        XCTAssertTrue(kept.isEmpty)
    }

    // MARK: - Compatibility

    /// Every report written before the field existed must decode, and must
    /// render exactly as it did. This is the rule that lets the change ship
    /// without touching 98 stored records.
    func testReportWithoutBriefDecodesToAnEmptyList() throws {
        let json = """
        {"summary":"一句话。","overview":"一段背景。","timeline":[],"sources":[]}
        """
        let report = try JSONDecoder().decode(BurstResearch.self, from: Data(json.utf8))
        XCTAssertTrue(report.brief.isEmpty)
    }

    func testBriefRoundTripsThroughJSON() throws {
        var report = BurstResearch(summary: "一句话。", overview: "一段背景。")
        report.brief = [
            BriefItem(label: "施行时间", text: "2027 年 3 月 21 日起施行。", angle: .next,
                      evidenceIDs: ["E1"]),
            BriefItem(label: "内容", text: "取消贷款罚息利率上下限。", angle: nil, evidenceIDs: []),
        ]

        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(BurstResearch.self, from: data)

        XCTAssertEqual(decoded.brief, report.brief)
        XCTAssertEqual(decoded.brief.first?.angle, .next)
        XCTAssertTrue(decoded.brief.last?.evidenceIDs.isEmpty == true)
    }

    // MARK: - Presentation

    /// Only the popup draws the cards. The workbench is a management surface
    /// with its own chapter list, and it shares this view — turning the cards on
    /// there would restyle a host outside this work.
    func testOnlyThePopupShowsBriefCards() {
        XCTAssertTrue(ResearchReportPresentation.popup.showsBriefCards)
        XCTAssertFalse(
            ResearchReportPresentation.workspace.showsBriefCards,
            "the workbench must look exactly as it did"
        )
    }

    // MARK: - Version digest

    /// A report whose cards changed is a different version. Without this the
    /// workspace would treat the new report as unchanged and never announce it.
    func testBriefParticipatesInTheVersionDigest() {
        var report = BurstResearch(summary: "一句话。", overview: "一段背景。")
        report.brief = [BriefItem(label: "A", text: "2027 年起施行。")]
        let before = WorkspaceReportDigest.make(report)

        report.brief = [BriefItem(label: "A", text: "2028 年起施行。")]
        XCTAssertNotEqual(
            WorkspaceReportDigest.make(report), before,
            "a changed key point is a changed report"
        )
    }

    func testDigestIsStableForTheSameBrief() {
        var report = BurstResearch(summary: "一句话。", overview: "一段背景。")
        report.brief = [BriefItem(label: "A", text: "2027 年起施行。", evidenceIDs: ["E2", "E1"])]
        let first = WorkspaceReportDigest.make(report)

        // Same content, IDs listed in a different order: the digest sorts them,
        // so a reordering alone must not look like a new version.
        report.brief = [BriefItem(label: "A", text: "2027 年起施行。", evidenceIDs: ["E1", "E2"])]
        XCTAssertEqual(WorkspaceReportDigest.make(report), first)
    }
}
