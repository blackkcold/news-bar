import XCTest
import SwiftUI
@testable import NewsBar

final class ReaderSearchAppearanceTests: XCTestCase {
    private func source(
        index: Int,
        title: String = "示例来源",
        url: String? = nil,
        publishedAt: Date? = nil
    ) -> AISearchSource {
        AISearchSource(
            index: index,
            url: url ?? "https://source\(index).example/story",
            title: title,
            text: "页面正文",
            publishedAt: publishedAt
        )
    }

    private func point(
        id: Int,
        text: String = "已核实的要点",
        evidence: [Int],
        quotes: [String]
    ) -> ReaderAutoSearchSummary.Point {
        ReaderAutoSearchSummary.Point(
            id: id,
            text: text,
            evidence: evidence,
            quotes: quotes,
            support: .direct
        )
    }

    func testHitRectAndReadableFallback() {
        XCTAssertEqual(ReaderSearchMetrics.submitRect(railWidth: 340),
                       CGRect(x: 291, y: 51, width: 30, height: 30))
        XCTAssertEqual(ReaderSearchMetrics.submitRect(railWidth: 360),
                       CGRect(x: 311, y: 51, width: 30, height: 30))
        XCTAssertEqual(ReaderSearchSurface.resolve(retro: false, reduceTransparency: true,
                                                   increasedContrast: false, glassAvailable: true), .opaque)
    }

    func testMetricsDeriveFromSpecifiedRailsAndFieldGeometry() {
        XCTAssertEqual(ReaderSearchMetrics.headerHeight, 96)
        XCTAssertEqual(ReaderSearchMetrics.fieldTop, 48)
        XCTAssertEqual(
            ReaderSearchMetrics.searchFieldRect(railWidth: 340),
            CGRect(x: 16, y: 48, width: 308, height: 36)
        )
        XCTAssertEqual(
            ReaderSearchMetrics.searchFieldRect(railWidth: 360),
            CGRect(x: 16, y: 48, width: 328, height: 36)
        )
        XCTAssertEqual(
            ReaderSearchMetrics.submitVisualRect(railWidth: 340),
            CGRect(x: 294, y: 54, width: 24, height: 24)
        )
        XCTAssertEqual(
            ReaderSearchMetrics.submitVisualRect(railWidth: 360),
            CGRect(x: 314, y: 54, width: 24, height: 24)
        )
        XCTAssertEqual(ReaderSearchMetrics.searchFieldInputWidth(railWidth: 340), 271)
        XCTAssertEqual(ReaderSearchMetrics.searchFieldInputWidth(railWidth: 360), 291)
        XCTAssertEqual(ReaderSearchMetrics.cardTopMargin, 8)
        XCTAssertEqual(ReaderSearchMetrics.cardBottomMargin, 6)
        XCTAssertEqual(ReaderSearchMetrics.cardHorizontalPadding, 12)
        XCTAssertEqual(ReaderSearchMetrics.cardTopPadding, 8)
        XCTAssertEqual(ReaderSearchMetrics.cardBottomPadding, 10)
        XCTAssertEqual(ReaderSearchMetrics.cardCornerRadius, 14)
    }

    func testSurfaceResolutionPrefersPaperThenAccessibilityThenGlass() {
        // Paper always wins, even on macOS 26 with all accessibility switches off.
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: true, reduceTransparency: false,
            increasedContrast: false, glassAvailable: true
        ), .paper)
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: true, reduceTransparency: true,
            increasedContrast: true, glassAvailable: false
        ), .paper)

        // Any accessibility switch beats glass.
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: false, reduceTransparency: true,
            increasedContrast: false, glassAvailable: true
        ), .opaque)
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: false, reduceTransparency: false,
            increasedContrast: true, glassAvailable: true
        ), .opaque)
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: false, reduceTransparency: true,
            increasedContrast: true, glassAvailable: true
        ), .opaque)

        // Native glass only when available; old systems use one material.
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: false, reduceTransparency: false,
            increasedContrast: false, glassAvailable: true
        ), .glass)
        XCTAssertEqual(ReaderSearchSurface.resolve(
            retro: false, reduceTransparency: false,
            increasedContrast: false, glassAvailable: false
        ), .material)
    }

    func testTopBackgroundResolvesThroughTheSamePolicy() {
        let opaque = ReaderSearchTopBackground(
            shape: RoundedRectangle(cornerRadius: 20, style: .continuous),
            retro: false,
            reduceTransparency: true,
            increasedContrast: false,
            glassAvailable: true
        )
        XCTAssertEqual(opaque.surface, .opaque)

        let paper = ReaderSearchTopBackground(
            shape: Rectangle(),
            retro: true,
            reduceTransparency: false,
            increasedContrast: false,
            glassAvailable: true
        )
        XCTAssertEqual(paper.surface, .paper)
    }

    func testCitationsCountOnlyActuallyCitedSourcesByIndex() {
        let uncited = source(index: 1, title: "没有被引用")
        let cited = source(index: 2, title: "被引用的来源")
        let value = ReaderSearchCitations.make(
            points: [
                point(id: 7, evidence: [2], quotes: ["  实际  引文 \n"])
            ],
            sources: [uncited, cited]
        )
        XCTAssertEqual(value.sourceCount, 1)
        XCTAssertEqual(value.entries.count, 1)
        let entry = value.entries[0]
        XCTAssertEqual(entry.pointID, 7)
        XCTAssertEqual(entry.sourceIndex, 2)
        XCTAssertEqual(entry.quote, "实际 引文")
        XCTAssertEqual(entry.sourceTitle, "被引用的来源")
        XCTAssertEqual(entry.sourceURL?.absoluteString, "https://source2.example/story")
        XCTAssertEqual(entry.id, "7|2|实际 引文")
    }

    func testTwoPointsCitingTheSameSourceCountOnceAndKeepTheirPairs() {
        let cited = source(index: 2, title: "同一来源")
        let value = ReaderSearchCitations.make(
            points: [
                point(id: 1, evidence: [2], quotes: ["第一句原句"]),
                point(id: 2, evidence: [2], quotes: ["第二句原句"])
            ],
            sources: [source(index: 1), cited]
        )
        XCTAssertEqual(value.sourceCount, 1)
        XCTAssertEqual(value.entries.map(\.pointID), [1, 2])
        XCTAssertEqual(value.entries(for: 1).map(\.quote), ["第一句原句"])
        XCTAssertEqual(value.entries(for: 2).map(\.quote), ["第二句原句"])
    }

    func testInvalidOrMismatchedPairsAreSkippedWithoutShiftingPositions() {
        let value = ReaderSearchCitations.make(
            points: [
                point(id: 1, evidence: [1, 2, 3], quotes: ["有效原句", "   ", ""]),
                point(id: 2, evidence: [], quotes: ["无证据编号"]),
                point(id: 3, evidence: [1], quotes: [])
            ],
            sources: [source(index: 1), source(index: 2), source(index: 3)]
        )
        XCTAssertEqual(value.sourceCount, 1)
        XCTAssertEqual(value.entries.count, 1)
        XCTAssertEqual(value.entries[0].pointID, 1)
        XCTAssertEqual(value.entries[0].sourceIndex, 1)
        XCTAssertEqual(value.entries[0].quote, "有效原句")

        // `quotes` being longer than `evidence` must not borrow the first quote
        // for another source or shift positions.
        let shorter = ReaderSearchCitations.make(
            points: [point(id: 4, evidence: [1, 2], quotes: ["只有一条"])],
            sources: [source(index: 1), source(index: 2)]
        )
        XCTAssertEqual(shorter.sourceCount, 1)
        XCTAssertEqual(shorter.entries.count, 1)
        XCTAssertEqual(shorter.entries[0].sourceIndex, 1)

        let none = ReaderSearchCitations.make(
            points: [point(id: 5, text: "未核实", evidence: [99], quotes: ["引文"])],
            sources: [source(index: 1)]
        )
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(none.sourceCount, 0)
    }

    func testDuplicatePairCollapsesButSameQuoteAcrossPointsStaysPaired() {
        let value = ReaderSearchCitations.make(
            points: [
                point(id: 1, evidence: [1, 1], quotes: ["同一原句", "同一原句"]),
                point(id: 2, evidence: [1], quotes: ["同一原句"])
            ],
            sources: [source(index: 1, title: "来源")]
        )
        XCTAssertEqual(value.sourceCount, 1)
        XCTAssertEqual(value.entries.count, 2)
        XCTAssertEqual(value.entries.map(\.pointID), [1, 2])
        XCTAssertEqual(Set(value.entries.map(\.id)).count, 2)
        XCTAssertEqual(value.entries.map(\.id), ["1|1|同一原句", "2|1|同一原句"])
    }

    func testSourceIndexIsMatchedNotArrayPosition() {
        let value = ReaderSearchCitations.make(
            points: [point(id: 1, evidence: [1], quotes: ["原句"])],
            sources: [
                source(index: 2, title: "第二个编号"),
                source(index: 1, title: "第一个编号")
            ]
        )
        XCTAssertEqual(value.sourceCount, 1)
        XCTAssertEqual(value.entries.count, 1)
        XCTAssertEqual(value.entries[0].sourceIndex, 1)
        XCTAssertEqual(value.entries[0].sourceTitle, "第一个编号")
    }

    func testSameTitleDifferentPagesKeepDistinctURLsAndUnsafeURLDropsOnlyLink() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let value = ReaderSearchCitations.make(
            points: [
                point(
                    id: 1,
                    evidence: [1, 2],
                    quotes: ["安全页面原句", "不安全页面原句"]
                )
            ],
            sources: [
                source(
                    index: 1,
                    title: "同名报道",
                    url: "https://one.example/a?utm_source=search",
                    publishedAt: date
                ),
                source(
                    index: 2,
                    title: "同名报道",
                    url: "http://insecure.example/b",
                    publishedAt: nil
                )
            ]
        )
        XCTAssertEqual(value.sourceCount, 2)
        XCTAssertEqual(value.entries.map(\.sourceTitle), ["同名报道", "同名报道"])
        XCTAssertEqual(value.entries[0].sourceURL?.host, "one.example")
        XCTAssertEqual(value.entries[0].sourcePublishedAt, date)
        XCTAssertNil(value.entries[1].sourceURL)
        XCTAssertNil(value.entries[1].sourcePublishedAt)
        XCTAssertEqual(value.entries[1].quote, "不安全页面原句")
        XCTAssertNotEqual(value.entries[0].id, value.entries[1].id)
    }

    func testLongEnglishTitleAndMissingDateArePreservedWithoutInventingMetadata() {
        let longTitle = String(repeating: "Long English headline ", count: 8)
            .trimmingCharacters(in: .whitespaces)
        let value = ReaderSearchCitations.make(
            points: [point(id: 1, evidence: [1], quotes: ["Supported sentence."])],
            sources: [
                source(index: 1, title: longTitle, url: "https://english.example/story", publishedAt: nil)
            ]
        )
        XCTAssertEqual(value.sourceCount, 1)
        XCTAssertEqual(value.entries.first?.sourceTitle, longTitle)
        XCTAssertNil(value.entries.first?.sourcePublishedAt)
        XCTAssertNotNil(value.entries.first?.sourceURL)
    }

    func testInsightCardOnlyPairsLeadingPointsWithValidCitations() {
        let cited = source(index: 1, title: "有效来源")
        let first = point(id: 1, text: "第一句。", evidence: [1], quotes: ["第一句。"])
        let unpaired = point(id: 2, text: "无引文。", evidence: [99], quotes: ["无引文。"])
        let later = point(id: 3, text: "后句。", evidence: [1], quotes: ["后句。"])

        let leading = ReaderSearchInsightCard.citationPairedPrefix(
            [first, unpaired, later],
            sources: [cited]
        )
        XCTAssertEqual(leading.map(\.id), [1])

        // Cannot skip an unpaired first point and publish a later paired one.
        let skippedFirst = ReaderSearchInsightCard.citationPairedPrefix(
            [unpaired, first],
            sources: [cited]
        )
        XCTAssertTrue(skippedFirst.isEmpty)

        let complete = ReaderSearchInsightCard.citationPairedPrefix(
            [first, later],
            sources: [cited]
        )
        XCTAssertEqual(complete.map(\.id), [1, 3])
    }

    func testInsightCardNoLinkAccessibilityNameDoesNotClaimToOpen() {
        let zh = ReaderSearchInsightCard.sourceAccessibilityLabel(
            index: 1,
            title: "示例来源",
            language: .zh
        )
        XCTAssertEqual(zh, "来源 1：示例来源")
        XCTAssertFalse(zh.contains("打开"))

        let en = ReaderSearchInsightCard.sourceAccessibilityLabel(
            index: 2,
            title: "Example Source",
            language: .en
        )
        XCTAssertEqual(en, "Source 2: Example Source")
        XCTAssertFalse(en.lowercased().contains("open"))
    }

    func testListHeaderAndNoLinkLabelsAreLocalized() {
        XCTAssertEqual(L10n.string("reader.quickSearch.section.results", language: .zh), "搜索结果")
        XCTAssertEqual(L10n.string("reader.quickSearch.section.results", language: .en), "Search results")
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourceNoLinkA11y", language: .zh, 1, "来源"),
            "来源 1：来源"
        )
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourceNoLinkA11y", language: .en, 1, "Source"),
            "Source 1: Source"
        )
    }

    func testLegacyAndNewCardInitializersStayAvailable() {
        let legacy = ReaderSearchInsightCard(
            points: [],
            sources: [],
            language: .zh,
            expanded: false,
            onToggleQuotes: {},
            onOpenSource: { _ in }
        )
        XCTAssertEqual(legacy.language, .zh)
        XCTAssertEqual(legacy.returnToSummaryRequest, 0)
        if case .complete = legacy.delivery {
            // default whole answer
        } else {
            XCTFail("legacy initializer must default to a complete delivery")
        }

        let prefixPoint = point(id: 1, text: "已核原句。", evidence: [1], quotes: ["已核原句。"])
        let prefix = ReaderSearchInsightCard(
            points: [],
            sources: [],
            language: .en,
            expanded: false,
            onToggleQuotes: {},
            onOpenSource: { _ in },
            returnToSummaryRequest: 3,
            delivery: .verifiedPrefix([prefixPoint])
        )
        XCTAssertEqual(prefix.returnToSummaryRequest, 3)
        if case .verifiedPrefix(let points) = prefix.delivery {
            XCTAssertEqual(points.first?.text, "已核原句。")
        } else {
            XCTFail("verified prefix delivery must be preserved")
        }
    }
}
