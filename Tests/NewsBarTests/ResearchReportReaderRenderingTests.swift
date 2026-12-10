import AppKit
import SwiftUI
import XCTest
@testable import NewsBar

/// One rasterized render.
///
/// Equality is *pixel* equality: the PNG encoder can split zlib blocks
/// differently between runs, so two encodings of the same pixels differ
/// byte-for-byte. Comparing the encoded data made the differential tests flaky.
/// `count` stays the PNG size the existing "did anything draw" assertions were
/// tuned against.
private struct RenderedImage: Equatable {
    let png: Data
    let pixels: Data

    var count: Int { png.count }

    static func == (lhs: RenderedImage, rhs: RenderedImage) -> Bool {
        lhs.pixels == rhs.pixels
    }
}

@MainActor
final class ResearchReportReaderRenderingTests: XCTestCase {
    private let sizes = [
        NSSize(width: 620, height: 560),
        NSSize(width: 760, height: 760),
    ]

    func testPopupRendersShortAndLongReportsAcrossReaderWidthsAndAppearances() throws {
        let output = try researchTestDirectory()
        let short = BurstResearch(summary: "确认发布时间，渠道已开始备货。", timeline: [
            TimelineNode(date: "11月25日", title: "发布公告", detail: "确认适用范围。")
        ])
        let long = BurstResearch(
            summary: String(repeating: "这是一段需要换行并且完整滚动的长摘要，包含核验依据和不同来源的表述。", count: 42),
            sources: ["https://example.org/" + String(repeating: "long-english-address-", count: 13)]
        )
        let cases: [(String, AppTheme, ColorScheme, NSSize, DynamicTypeSize, BurstResearch)] = [
            ("popup-default-short-light", .modern, .light, sizes[1], .large, short),
            ("popup-narrow-long-dark", .modern, .dark, sizes[0], .large, long),
            ("popup-wide-long-retro", .retroEditorial, .light, NSSize(width: 1150, height: 850), .accessibility2, long),
        ]
        XCTAssertEqual(ResearchReportPresentation.popup.maximumBodyWidth, 640)
        XCTAssertEqual(ResearchReportPresentation.popup.bodyFontSize, 16)
        XCTAssertEqual(ResearchReportPresentation.popup.secondaryFontSize, 12.5)
        XCTAssertFalse(ResearchReportPresentation.popup.showsChapterNumbers)
        XCTAssertFalse(ResearchReportPresentation.popup.showsChapterCounts)
        XCTAssertNil(ResearchReportPresentation.workspace.maximumBodyWidth)
        XCTAssertEqual(ResearchReportPresentation.popup.scalingBodyFont(by: 1.35).bodyFontSize, 21.6)
        XCTAssertEqual(ResearchReportPresentation.popup.scalingBodyFont(by: 1.35).secondaryFontSize, 16.875)
        XCTAssertNil(ResearchReportPresentation.workspace.scalingBodyFont(by: 1.35).bodyFontSize)
        for (name, theme, scheme, size, type, report) in cases {
            try render(
                state: name, theme: theme, size: size, output: output, colorScheme: scheme,
                content: popupReader(report).environment(\.dynamicTypeSize, type)
            )
        }
    }

    /// The popup pins one body size, but a 10.5pt note must not become the
    /// same size as the 14pt summary: that flattens the dense chapters. Two
    /// tiers, both scaled by the same factor, and the workbench untouched.
    func testPopupBodyAndSecondaryFontsKeepTheirTwoLevelHierarchy() {
        let popup = ResearchReportPresentation.popup
        XCTAssertEqual(popup.fontSize(14), 16)
        XCTAssertEqual(popup.fontSize(11.5), 12.5)
        XCTAssertEqual(popup.fontSize(10.5), 12.5)
        XCTAssertNotEqual(popup.fontSize(14), popup.fontSize(10.5))
        XCTAssertGreaterThan(popup.fontSize(14), popup.fontSize(10.5))

        let scaled = popup.scalingBodyFont(by: DynamicTypeSize.accessibility2.readerTextScale)
        let bodyRatio = scaled.fontSize(14) / popup.fontSize(14)
        let secondaryRatio = scaled.fontSize(10.5) / popup.fontSize(10.5)
        XCTAssertEqual(bodyRatio, secondaryRatio, accuracy: 0.0001)
        XCTAssertGreaterThan(scaled.fontSize(10.5), popup.fontSize(10.5))

        // The workbench never pins a size, so its exact fallbacks survive.
        XCTAssertEqual(ResearchReportPresentation.workspace.fontSize(14), 14)
        XCTAssertEqual(ResearchReportPresentation.workspace.fontSize(10.5), 10.5)
        XCTAssertNil(ResearchReportPresentation.workspace.bodyFontSize)
        XCTAssertNil(ResearchReportPresentation.workspace.secondaryFontSize)
    }

    func testPopupReaderStillDrawsDenseReportAtTheLargestAccessibilitySize() throws {
        let output = try researchTestDirectory()
        let report = makeReportWithClaimsAndEvidence()
        let reader = popupReader(report)
        XCTAssertEqual(reader.sections, [.conclusion, .timeline, .verification, .sources])
        let scaled = ResearchReportPresentation.popup
            .scalingBodyFont(by: DynamicTypeSize.accessibility5.readerTextScale)
        XCTAssertEqual(scaled.fontSize(14), 40, accuracy: 0.0001)
        XCTAssertEqual(scaled.fontSize(10.5), 31.25, accuracy: 0.0001)

        for theme in AppTheme.allCases {
            for size in sizes {
                // A snapshot does not prove the real panel keeps focus; it does
                // prove the wrapped body and both font tiers still lay out at
                // the largest Dynamic Type size without dropping a chapter.
                try render(
                    state: "popup-accessibility5",
                    theme: theme,
                    size: size,
                    output: output,
                    content: reader.environment(\.dynamicTypeSize, .accessibility5)
                )
            }
        }
    }

    func testPopupModernSourcesOnlyReportKeepsTheSourceChapterReachable() {
        let report = BurstResearch(
            summary: "只有来源清单，没有结构化证据。",
            sources: [
                "https://example.org/first",
                "https://EXAMPLE.org/first?utm_source=duplicate",
                "https://example.org/second",
            ]
        )
        let reader = popupReader(report)
        XCTAssertEqual(reader.sections, [.conclusion, .sources])
        XCTAssertEqual(reader.supplementaryLinks.map(\.rawURL), [
            "https://example.org/first",
            "https://example.org/second",
        ])
        XCTAssertEqual(reader.supplementaryLinks.map(\.kind), [.other, .other])
        XCTAssertEqual(reader.supplementaryLinks.first?.label(language: .zh), "其他来源链接 · 无引文")
        XCTAssertEqual(reader.supplementaryLinks.first?.label(language: .en), "Additional source link · No citation")
        // A workspace still hides unstructured links: the rail owns sources.
        XCTAssertEqual(
            ResearchReportReader(report: report, contextID: nil, onOpenURL: { _, _ in }).sections,
            [.conclusion, .timeline]
        )
    }

    func testWorkspacePresentationKeepsExistingChapterChromeAndSourceGate() {
        let workspace = ResearchReportPresentation.workspace
        XCTAssertTrue(workspace.showsChapterNumbers)
        XCTAssertTrue(workspace.showsChapterCounts)
        XCTAssertFalse(workspace.usesReadableChapters)
        XCTAssertFalse(workspace.linksToVerification)
        XCTAssertFalse(workspace.showsSupplementarySources)
        XCTAssertNil(workspace.bodyFontSize)
        XCTAssertEqual(workspace.title(.conclusion), "01 \(ResearchReportSection.conclusion.title)")
        XCTAssertEqual(workspace.title(.sources), "04 \(ResearchReportSection.sources.title)")

        // The workbench gates must stay exactly as shipped: chapter 02 is
        // always offered, limitations alone do not open chapter 03, and the
        // source rail handover still removes chapter 04.
        let report = makeReportWithClaimsAndEvidence()
        XCTAssertEqual(
            ResearchReportReader(report: report, contextID: nil, onOpenURL: { _, _ in }).sections,
            [.conclusion, .timeline, .verification, .sources]
        )
        XCTAssertEqual(
            ResearchReportReader(
                report: report, contextID: nil, showsSourceSection: false, onOpenURL: { _, _ in }
            ).sections,
            [.conclusion, .timeline, .verification]
        )
        let limitationsOnly = BurstResearch(summary: "summary", limitations: "public records only")
        XCTAssertEqual(
            ResearchReportReader(report: limitationsOnly, contextID: nil, onOpenURL: { _, _ in }).sections,
            [.conclusion, .timeline]
        )
    }

    func testPopupReaderShowsLegacyURLSourcesWithoutInventingEvidence() throws {
        let report = legacyURLOnlyReport()
        let reader = popupReader(report, isLegacy: true)
        XCTAssertEqual(reader.sections, [.conclusion, .sources])
        XCTAssertEqual(reader.supplementaryLinks.map(\.rawURL), ["https://example.org/legacy?utm_source=archive"])
        XCTAssertEqual(reader.supplementaryLinks.map(\.kind), [.legacy])
        XCTAssertEqual(reader.supplementaryLinks.first?.label(language: .zh), "旧版链接 · 无引文")
        XCTAssertFalse(ResearchReportConclusionSection.noteKeys(
            report: report, isLegacy: true, supplementaryLinks: reader.supplementaryLinks
        ).contains("research.report.legacy.note"))
        XCTAssertEqual(popupReader(report, isLegacy: true, showsSourceSection: false).sections, [.conclusion])

        let output = try researchTestDirectory()
        try render(state: "popup-legacy-url-only", theme: .retroEditorial, size: sizes[0], output: output, content: reader)
    }

    func testPopupReaderShowsLimitationsWithoutVerificationOrEvidence() throws {
        let report = legacyLimitationsOnlyReport()
        let reader = popupReader(report, isLegacy: true)
        XCTAssertEqual(reader.sections, [.conclusion, .verification])
        XCTAssertEqual(reader.presentation.visibleLimitations(in: report), "只覆盖公开披露，不评估未公开渠道。")
        // The popup dropped the inline "view verification" jump: the fold strip
        // is the single entrance to the detail chapters now, so an anchor here
        // would be a second one. Limitations stay reachable through `sections`.
        XCTAssertNil(reader.presentation.verificationAnchor(in: report))
        XCTAssertEqual(
            popupReader(report, isLegacy: true, showsSourceSection: true).sections,
            [.conclusion, .verification]
        )
        XCTAssertNil(ResearchReportPresentation.workspace.visibleLimitations(in: report))
        var evidenceOnly = report
        evidenceOnly.evidence = makeEvidence()
        XCTAssertEqual(popupReader(evidenceOnly).sections, [.conclusion, .verification, .sources])
        XCTAssertEqual(reader.presentation.visibleLimitations(in: evidenceOnly), "只覆盖公开披露，不评估未公开渠道。")

        let output = try researchTestDirectory()
        try render(state: "popup-legacy-limitations", theme: .modern, size: sizes[1], output: output, content: reader)
    }

    func testPopupSupplementarySourcesKeepFirstSafeTargetsAndExistingCitationIDs() {
        let report = BurstResearch(
            sources: [
                "https://example.org/stored?utm_medium=source",
                "https://example.org/first?utm_source=original#article",
                "javascript:alert(1)",
                "https://example.org/second",
                "https://EXAMPLE.org/first?fbclid=duplicate",
                "http://example.org/insecure",
                "https://127.0.0.1/private",
                "https://example.org:8080/other",
            ],
            evidence: [EvidenceItem(
                id: "E7", url: "https://example.org/stored?utm_source=evidence",
                canonicalURL: "https://example.org/stale-canonical-field",
                domain: "example.org", title: "Existing evidence", publishedAt: nil,
                quote: "Existing quotation", quoteVerified: true, stance: .supports,
                tier: .major, syndicationGroup: nil, fetchedAt: .distantPast
            )]
        )
        let reader = popupReader(report)
        let links = reader.supplementaryLinks
        XCTAssertEqual(links.map(\.rawURL), ["https://example.org/first?utm_source=original#article", "https://example.org/second"])
        XCTAssertEqual(links.map(\.kind), [.other, .other])
        XCTAssertEqual(links.first?.label(language: .zh), "其他来源链接 · 无引文")
        XCTAssertEqual(reader.report.evidence.map(\.id), ["E7"])
    }

    func testPopupHidesBlankTimelineButKeepsNarrativeNodesInOrder() {
        let blank = TimelineNode(date: "", title: " ", detail: "")
        let first = TimelineNode(date: "", title: "First input", detail: "")
        let second = TimelineNode(date: "Earlier date", title: "Second input", detail: "")
        XCTAssertEqual(popupReader(BurstResearch(timeline: [blank])).sections, [.conclusion])
        let reader = popupReader(BurstResearch(timeline: [first, blank, second]))
        XCTAssertEqual(reader.sections, [.conclusion, .timeline])
        XCTAssertEqual(reader.presentation.timelineReport(reader.report).timeline.map(\.title), ["First input", "Second input"])
    }

    private func legacyURLOnlyReport() -> BurstResearch {
        BurstResearch(summary: "报道呈现了争议双方的说法。", sources: ["https://example.org/legacy?utm_source=archive"])
    }

    private func legacyLimitationsOnlyReport() -> BurstResearch {
        BurstResearch(summary: "简短结论。", limitations: "只覆盖公开披露，不评估未公开渠道。")
    }

    private func popupReader(
        _ report: BurstResearch, isLegacy: Bool = false, showsSourceSection: Bool = true
    ) -> ResearchReportReader {
        ResearchReportReader(
            report: report, contextID: nil, isLegacy: isLegacy, showsSourceSection: showsSourceSection,
            onOpenURL: { _, _ in }, presentation: .popup
        )
    }

    func testReaderRendersAcrossSizesAndThemes() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = BurstResearch(
            summary: "两家独立媒体确认新品将于十月发布，渠道备货同步到位。",
            overview: "公司先发布预告，随后两家媒体分别确认发布时间，渠道随即开始备货。",
            timeline: [
                TimelineNode(
                    date: "2026-10-01",
                    title: "发布预告",
                    detail: "公司发布新品预告。",
                    confidence: .high
                ),
                TimelineNode(
                    date: "2026-10-03",
                    title: "媒体确认",
                    detail: "两家独立媒体确认发布时间。",
                    confidence: .medium
                ),
                TimelineNode(
                    date: "2026-10-05",
                    title: "渠道备货",
                    detail: "渠道端开始备货。",
                    confidence: .low
                ),
            ],
            searchStatus: .succeeded
        )
        // Same summary, no timeline and no background: the PNG must be smaller
        // than the full report's, so the size assertion still means something.
        let summaryOnly = BurstResearch(
            summary: report.summary,
            searchStatus: .succeeded
        )

        for theme in AppTheme.allCases {
            for size in sizes {
                let fullData = try render(
                    state: "full",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output
                )
                let emptyData = try render(
                    state: "summary-only",
                    report: summaryOnly,
                    theme: theme,
                    size: size,
                    output: output
                )
                XCTAssertGreaterThan(
                    fullData.count,
                    emptyData.count + 1_000,
                    "full-\(theme.rawValue)-\(Int(size.width))x\(Int(size.height))"
                )
            }
        }
    }

    func testReaderRendersEmptyTimeline() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = BurstResearch(
            summary: "现有来源只支撑结论，没有可回溯的事件顺序。",
            overview: "",
            timeline: [],
            searchStatus: .succeeded
        )

        for theme in AppTheme.allCases {
            for size in sizes {
                try render(
                    state: "empty-timeline",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output,
                    onOpenEventTimeline: {}
                )
            }
        }
    }

    func testReaderRendersLegacyFailedReport() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        var verification = VerificationReport()
        verification.verdict = .unverified
        verification.missing = [
            "发布时间尚未得到厂商确认",
            "备货规模没有公开数据",
            "渠道价格仍未知",
        ]
        let report = BurstResearch(
            summary: "旧版报告只保留了有限结论，联网检索也失败了。",
            overview: "来源不足，只能整理已知线索。",
            timeline: [
                TimelineNode(
                    date: "2026-10-01",
                    title: "线索出现在社交平台",
                    detail: "尚未得到第二方确认。",
                    confidence: .low
                ),
            ],
            searchStatus: .failed,
            verification: verification
        )

        for theme in AppTheme.allCases {
            for size in sizes {
                try render(
                    state: "legacy-failed",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output,
                    isLegacy: true
                )
            }
        }
    }

    // MARK: - Chapters

    func testPopupReadingSheetRendersFoldStripAndTimelineStrip() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("popup-reading-sheet", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        // Long captions: six of them do not fit 584pt, so the strip must
        // overflow and the badge path is actually exercised. Short titles
        // ("节点 1") all fit, which is why the first version of this test never
        // rendered a badge at all.
        let report = makePopupStripReport(nodeCount: 6, titlePad: "每日额度与订阅方案")

        XCTAssertEqual(
            ResearchReportPresentation.popup.showsChapterNavigator, false,
            "the popup spends its first screen on the report, not on a tab bar"
        )
        XCTAssertEqual(ResearchReportPresentation.popup.foldsDetailChapters, true)
        XCTAssertEqual(ResearchReportPresentation.popup.titlePointSize, 22)

        for theme in AppTheme.allCases {
            for size in sizes {
                try render(
                    state: "popup-reading-sheet-collapsed",
                    theme: theme,
                    size: size,
                    output: output,
                    content: popupReader(report)
                )
            }
        }
    }

    /// The badge path needs a strip that actually overflows, and the detail
    /// chapters only exist while expanded. Neither had a rendering, so R03's
    /// expanded state and R05's `+N` were unverified by the suite.
    func testPopupReadingSheetRendersOverflowBadgeAndExpandedDetail() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("popup-reading-sheet-expanded", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = makePopupStripReport(nodeCount: 12, titlePad: "每日额度与订阅方案")

        let defaults = TestIsolation.defaults
        let previous = defaults.object(forKey: ResearchDetailDisclosureState.defaultsKey)
        defaults.set(true, forKey: ResearchDetailDisclosureState.defaultsKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: ResearchDetailDisclosureState.defaultsKey)
            } else {
                defaults.removeObject(forKey: ResearchDetailDisclosureState.defaultsKey)
            }
        }

        // Twelve captions do not fit, so this is the overflow state.
        XCTAssertTrue(
            ResearchTimelinePreview(
                nodes: ReportPresentation(report: report, isLegacy: false).nodes
            ).showsOverflow,
            "the fixture must overflow or the badge is never drawn"
        )

        for theme in AppTheme.allCases {
            for size in sizes {
                // Expanded: the reader reads the defaults, so the three detail
                // chapters are in the tree and get their own snapshot.
                try render(
                    state: "popup-reading-sheet-expanded",
                    theme: theme,
                    size: size,
                    output: output,
                    content: popupReader(report)
                )
            }
        }
    }

    /// Commentary is an inserted block, not a chapter, so no existing assertion
    /// covers it. This renders it inside the popup's expanded detail area and
    /// checks it survives into the picture rather than being an unused view.
    func testPopupRendersCommentaryBetweenTimelineAndVerification() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("popup-commentary", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        var report = makePopupStripReport(nodeCount: 3, titlePad: "销量数据发布")
        report.commentary = [
            CommentaryItem(
                id: "C1",
                era: .past,
                origin: .domestic,
                speaker: "王明",
                role: "历史学者",
                quote: "这类补贴退坡在 2016 年也发生过。",
                quoteVerified: true,
                url: "https://example.org/past-domestic",
                domain: "example.org",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                evidenceID: "E1",
                isParaphrase: false
            ),
            CommentaryItem(
                id: "C2",
                era: .present,
                origin: .foreign,
                speaker: "Alice Brown",
                role: nil,
                quote: "中国市场仍是关键增长引擎。",
                quoteVerified: false,
                url: "https://example.org/present-foreign",
                domain: "example.org",
                publishedAt: nil,
                evidenceID: nil,
                isParaphrase: true
            ),
        ]

        let defaults = TestIsolation.defaults
        let previous = defaults.object(forKey: ResearchDetailDisclosureState.defaultsKey)
        defaults.set(true, forKey: ResearchDetailDisclosureState.defaultsKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: ResearchDetailDisclosureState.defaultsKey)
            } else {
                defaults.removeObject(forKey: ResearchDetailDisclosureState.defaultsKey)
            }
        }

        for size in sizes {
            try render(
                state: "popup-commentary",
                theme: .modern,
                size: size,
                output: output,
                content: popupReader(report)
            )
        }
    }

    /// The unverified reason has to reach pixels, not just a presentation flag.
    ///
    /// Verified by mutation: deleting the block that draws it from the
    /// conclusion chapter left the whole suite green, because every other test
    /// asserts the flag or the helper's return value. The claim this release
    /// makes to the reader — "the first screen says why nothing is confirmed" —
    /// therefore had no test standing behind it.
    ///
    /// The method is a differential between two renders of the *same* report
    /// that differ only in `limitations`. In the popup the verification chapter
    /// is folded away, so nothing else on screen can consume that string; if the
    /// images match, the block did not draw. A control render of the identical
    /// report twice runs first, and it has to come out byte-equal — otherwise
    /// "the images differ" would prove nothing.
    func testUnverifiedReasonReachesTheFirstScreen() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("popup-unverified-reason", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        func report(limitations: String) -> BurstResearch {
            var report = BurstResearch(
                summary: "概要一句。",
                overview: "第一段背景说明事件经过。\n\n第二段说明影响范围。"
            )
            var verification = VerificationReport()
            verification.verdict = .unverified
            verification.strength = 0
            verification.independentSources = 3
            verification.claims = [
                ClaimCheck(claim: "销量下降", status: .unclear, evidenceIDs: [], note: ""),
            ]
            report.verification = verification
            report.limitations = limitations
            report.evidence = [
                EvidenceItem(
                    id: "E1",
                    url: "https://example.org/a",
                    canonicalURL: "https://example.org/a",
                    domain: "example.org",
                    title: "Source",
                    publishedAt: nil,
                    quote: "Quote",
                    quoteVerified: true,
                    stance: .supports,
                    tier: .major,
                    syndicationGroup: nil,
                    fetchedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            ]
            return report
        }

        let withReason = report(limitations: "缺乏官方确认，相关数字仅来自媒体报道。")
        let withoutReason = report(limitations: "")
        let size = NSSize(width: 620, height: 560)

        // Control: rasterizing the same view twice has to be deterministic, or
        // the differential below would pass for the wrong reason.
        let controlA = try render(
            state: "unverified-reason-control-a", theme: .modern, size: size,
            output: output, content: popupReader(withoutReason)
        )
        let controlB = try render(
            state: "unverified-reason-control-b", theme: .modern, size: size,
            output: output, content: popupReader(withoutReason)
        )
        XCTAssertEqual(
            controlA, controlB,
            "two renders of one report differ, so a difference cannot prove the block drew"
        )

        let withBlock = try render(
            state: "unverified-reason-present", theme: .modern, size: size,
            output: output, content: popupReader(withReason)
        )

        XCTAssertNotEqual(
            withBlock, controlA,
            "the reason never reached the first screen: the only difference between "
                + "these reports is `limitations`, which the folded chapters do not draw"
        )
    }

    /// The workbench must not change at all when key points appear.
    ///
    /// A presentation flag can be asserted; what it means is that the workbench
    /// draws the same pixels. This renders the same report twice through the
    /// workbench's own reader — once with cards, once without — and requires the
    /// images to be byte-identical. The control pair runs first, because "these
    /// two differ" and "these two match" both mean nothing if one input does not
    /// render deterministically.
    func testWorkbenchIgnoresKeyPoints() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("workbench-ignores-brief", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        func report(withCards: Bool) -> BurstResearch {
            var report = BurstResearch(
                summary: "两家媒体确认新品将于十月发布。",
                overview: "公司先发布预告，随后两家媒体分别确认发布时间。\n\n渠道随即开始备货。"
            )
            report.timeline = [
                TimelineNode(date: "2026-10-01", title: "发布预告", detail: "公司发布新品预告。")
            ]
            report.limitations = "谈判细节尚未得到官方确认。"
            if withCards {
                report.brief = [
                    BriefItem(label: "发布时间", text: "十月发布，渠道已开始备货。", angle: .next),
                    BriefItem(label: "媒体确认", text: "两家媒体分别确认。", angle: .cause),
                ]
            }
            return report
        }

        let size = NSSize(width: 760, height: 640)

        let controlA = try render(
            state: "workbench-brief-control-a", report: report(withCards: false),
            theme: .modern, size: size, output: output
        )
        let controlB = try render(
            state: "workbench-brief-control-b", report: report(withCards: false),
            theme: .modern, size: size, output: output
        )
        XCTAssertEqual(controlA, controlB, "the workbench render is not deterministic")

        let withCards = try render(
            state: "workbench-brief-present", report: report(withCards: true),
            theme: .modern, size: size, output: output
        )

        XCTAssertEqual(
            withCards, controlA,
            "the workbench drew the key points: its presentation must ignore them"
        )
    }

    /// The popup is the opposite: the cards are the point, so they must reach
    /// pixels. Same differential, inverted expectation.
    func testPopupDrawsKeyPoints() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("popup-draws-brief", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        func report(withCards: Bool) -> BurstResearch {
            var report = BurstResearch(
                summary: "两家媒体确认新品将于十月发布。",
                overview: "公司先发布预告，随后两家媒体分别确认发布时间。\n\n渠道随即开始备货。"
            )
            report.timeline = [
                TimelineNode(date: "2026-10-01", title: "发布预告", detail: "公司发布新品预告。")
            ]
            if withCards {
                report.brief = [
                    BriefItem(label: "发布时间", text: "十月发布，渠道已开始备货。", angle: .next),
                    BriefItem(label: "媒体确认", text: "两家媒体分别确认。", angle: .cause),
                ]
            }
            return report
        }

        let size = NSSize(width: 620, height: 560)

        let controlA = try render(
            state: "popup-brief-control-a", theme: .modern, size: size,
            output: output, content: popupReader(report(withCards: false))
        )
        let controlB = try render(
            state: "popup-brief-control-b", theme: .modern, size: size,
            output: output, content: popupReader(report(withCards: false))
        )
        XCTAssertEqual(controlA, controlB, "the popup render is not deterministic")

        let withCards = try render(
            state: "popup-brief-present", theme: .modern, size: size,
            output: output, content: popupReader(report(withCards: true))
        )

        XCTAssertNotEqual(
            withCards, controlA,
            "the key points never reached the popup: the only difference between "
                + "these reports is `brief`"
        )
    }

    /// Six or twelve nodes with captions long enough to overflow a 584pt strip,
    /// plus a mix of node states so the dots differ in shape and not only hue.
    private func makePopupStripReport(nodeCount: Int, titlePad: String) -> BurstResearch {
        let evidence = (1...4).map { index in
            EvidenceItem(
                id: "E\(index)",
                url: "https://example.org/\(index)",
                canonicalURL: "https://example.org/\(index)",
                domain: "example.org",
                title: "Source \(index)",
                publishedAt: nil,
                quote: "Quote \(index)",
                quoteVerified: index <= 3,
                stance: .supports,
                tier: .major,
                syndicationGroup: nil,
                fetchedAt: .distantPast
            )
        }
        var verification = VerificationReport()
        verification.verdict = .mixed
        verification.independentSources = 2
        verification.claims = [
            ClaimCheck(claim: "额度按功能类别划分", status: .supports, evidenceIDs: ["E1"], note: "")
        ]
        return BurstResearch(
            summary: "苹果在测试版系统中为云端智能引入每日额度，超额后暂停高级请求，直到额度重置或升级 iCloud+。",
            overview: "测试版先上线额度机制，随后公开按类别划分的细节。",
            timeline: (1...nodeCount).map { index in
                TimelineNode(
                    date: "2026-11-\(String(format: "%02d", min(index, 28)))",
                    title: "\(titlePad) \(index)",
                    detail: "第 \(index) 个节点的细节。",
                    sortDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400),
                    precision: .day,
                    evidenceIDs: ["E\(min(index, 4))"],
                    confidence: index <= 3 ? .high : .medium
                )
            },
            searchStatus: .succeeded,
            evidence: evidence,
            verification: verification,
            limitations: "部分关键数字缺少一手确认。"
        )
    }

    func testSectionsIncludeVerificationAndSourcesWithEvidence() {
        let reader = ResearchReportReader(
            report: makeReportWithClaimsAndEvidence(),
            contextID: "record-1",
            onOpenURL: { _, _ in }
        )
        XCTAssertEqual(reader.sections, [.conclusion, .timeline, .verification, .sources])
    }

    func testSectionsHideVerificationAndSourcesWhenEmpty() {
        let reader = ResearchReportReader(
            report: BurstResearch(summary: "only summary"),
            contextID: nil,
            onOpenURL: { _, _ in }
        )
        XCTAssertEqual(reader.sections, [.conclusion, .timeline])
    }

    func testSectionsHideSourcesWhenTheRailOwnsThem() {
        let reader = ResearchReportReader(
            report: makeReportWithClaimsAndEvidence(),
            contextID: "record-1",
            showsSourceSection: false,
            onOpenURL: { _, _ in }
        )
        XCTAssertEqual(reader.sections, [.conclusion, .timeline, .verification])
    }

    /// The wide layout's source index. It is a 220pt column with its own
    /// scroll view, so the rail must draw its groups and compact rows without
    /// the reader beside it.
    func testSourceRailRendersAtWideLayoutWidth() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = makeReportWithClaimsAndEvidence()
        let groups = ResearchSourceGrouping.groups(for: report.evidence)
        XCTAssertEqual(groups.count, 2, "fixture keeps two domains")
        let metrics = ResearchReportMetrics(report: report)

        for theme in AppTheme.allCases {
            let rail = try render(
                state: "source-rail",
                theme: theme,
                size: NSSize(width: 220, height: 600),
                output: output,
                content: ResearchSourceRail(
                    groups: groups,
                    metrics: metrics,
                    onOpenURL: { _, _ in }
                )
            )
            XCTAssertGreaterThan(
                rail.count,
                2_000,
                "source-rail-\(theme.rawValue)"
            )

            // Header-only rail: the same chrome without any group. The data
            // must differ, otherwise the rows are not being drawn at all.
            let headerOnly = try render(
                state: "source-rail-no-groups",
                theme: theme,
                size: NSSize(width: 220, height: 600),
                output: output,
                content: ResearchSourceRail(
                    groups: [],
                    metrics: metrics,
                    onOpenURL: { _, _ in }
                )
            )
            XCTAssertNotEqual(
                rail,
                headerOnly,
                "source-rail-\(theme.rawValue): groups and rows must draw below the header"
            )
        }
    }

    func testReaderRendersClaimsAndCollapsedSources() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = makeReportWithClaimsAndEvidence()
        for theme in AppTheme.allCases {
            for size in sizes {
                try render(
                    state: "claims-sources",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output
                )
            }
        }
    }

    /// The chapter's gap state must be observable, not inferred from a render:
    /// a blank body still produces a PNG well over the byte floor.
    func testVerificationGapNoteKeyTracksLegacyAndVerifiedReports() {
        let gapReport = BurstResearch(
            summary: "来源已保留，但这次运行没有生成逐条核验。",
            searchStatus: .succeeded,
            evidence: makeEvidence(),
            verification: nil
        )

        XCTAssertEqual(
            ResearchReportVerificationSection(report: gapReport, isLegacy: false).gapNoteKey,
            "research.report.verification.none"
        )
        XCTAssertEqual(
            ResearchReportVerificationSection(report: gapReport, isLegacy: true).gapNoteKey,
            "research.legacy.noVerification"
        )
        XCTAssertNil(
            ResearchReportVerificationSection(report: makeReportWithClaimsAndEvidence()).gapNoteKey
        )
        XCTAssertNil(
            ResearchReportVerificationSection(report: makeReportWithClaimsAndEvidence(), isLegacy: true)
                .gapNoteKey
        )
    }

    /// A legacy record is `reportVersion == 0`, not "no evidence": imported
    /// reports keep their sources and verification. Chapter 01 must not claim
    /// the report lacks evidence when chapter 04 lists it.
    func testLegacyNotesOnlyMentionEvidenceWhenThereIsNone() {
        let withEvidence = makeReportWithClaimsAndEvidence()
        XCTAssertEqual(
            ResearchReportConclusionSection.noteKeys(report: withEvidence, isLegacy: true),
            ["research.oldReport"]
        )

        let withoutEvidence = BurstResearch(summary: "旧版结论。", searchStatus: .succeeded)
        XCTAssertEqual(
            ResearchReportConclusionSection.noteKeys(report: withoutEvidence, isLegacy: true),
            ["research.oldReport", "research.report.legacy.note"]
        )
        XCTAssertEqual(
            ResearchReportConclusionSection.noteKeys(report: withoutEvidence, isLegacy: false),
            []
        )

        var failed = withoutEvidence
        failed.searchStatus = .failed
        XCTAssertEqual(
            ResearchReportConclusionSection.noteKeys(report: failed, isLegacy: false),
            ["research.report.searchFailed"]
        )
    }

    func testLegacyEmptyEvidenceHidesTheSourceCountLine() {
        let report = BurstResearch(summary: "旧版结论。", searchStatus: .succeeded)
        // Modern zero is a finding; legacy zero is an artifact with no list.
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(report: report, language: .zh),
            "0 个来源 · 0 个域名"
        )
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(
                report: report,
                language: .zh,
                isLegacy: true
            ),
            ""
        )
    }

    /// Expanded claim content (note + evidence chips) only exists inside the
    /// disclosure, which no reader render can reach.
    func testVerificationSectionRendersExpandedClaim() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = makeReportWithClaimsAndEvidence()
        let expandedClaim = "渠道已开始备货"

        for theme in AppTheme.allCases {
            for size in sizes {
                let collapsed = try render(
                    state: "verification-claim-collapsed",
                    theme: theme,
                    size: size,
                    output: output,
                    content: ResearchReportVerificationSection(
                        report: report,
                        isLegacy: false,
                        contextID: "record-1"
                    )
                )
                let expanded = try render(
                    state: "verification-claim-expanded",
                    theme: theme,
                    size: size,
                    output: output,
                    content: ResearchReportVerificationSection(
                        report: report,
                        isLegacy: false,
                        contextID: "record-1",
                        initiallyExpandedClaimIDs: [expandedClaim]
                    )
                )
                // The note and its two evidence chips add real content; a body
                // that ignored the seeded expansion would render both states
                // identically.
                XCTAssertGreaterThan(
                    expanded.count,
                    collapsed.count + 500,
                    "verification-claim-\(theme.rawValue)-\(Int(size.width))x\(Int(size.height))"
                )
            }
        }
    }

    func testSourceRowMetaOmitsBlankDomain() {
        let blankDomain = evidenceItem(
            id: "E9",
            domain: "",
            quoteVerified: false,
            stance: .supports
        )
        XCTAssertEqual(
            ResearchSourceRow.metaText(for: blankDomain, language: .zh),
            "支持 · T2"
        )
        XCTAssertEqual(
            ResearchSourceRow.metaText(
                for: evidenceItem(
                    id: "E2",
                    domain: "a.example",
                    quoteVerified: false,
                    stance: .unclear
                ),
                language: .zh
            ),
            "a.example · 存疑 · T2"
        )
    }

    /// The rail and the source index must describe one source the same way. The
    /// chip key is part of the label: without it, two rows on the same domain
    /// are indistinguishable to VoiceOver.
    func testSourceAccessibilityDescriptionCarriesKeyTitleDomainAndState() {
        let item = evidenceItem(
            id: "E7",
            domain: "a.example",
            quoteVerified: true,
            stance: .supports
        )
        XCTAssertEqual(
            ResearchSourceRow.accessibilityDescription(for: item, language: .zh),
            "E7 · Story E7 · a.example · 支持 · T2 · 引文已核"
        )
        XCTAssertEqual(
            ResearchSourceRow.accessibilityDescription(for: item, language: .en),
            "E7 · Story E7 · a.example · Supports · T2 · Quote verified"
        )
        XCTAssertEqual(
            ResearchSourceRow.accessibilityDescription(
                for: evidenceItem(id: "E2", domain: "", quoteVerified: false, stance: .unclear),
                language: .zh
            ),
            "E2 · Story E2 · 存疑 · T2 · 引文未核"
        )
    }

    /// A timeline node is one VoiceOver stop: date, title, state and citation
    /// count. The chips stay separate buttons inside the node.
    func testTimelineNodeAccessibilityLabelCombinesDateTitleStateAndCitations() {
        let verified = BurstResearch(
            summary: "summary",
            timeline: [
                TimelineNode(
                    date: "2026-10-01",
                    title: "发布预告",
                    detail: "公司释放预告。",
                    evidenceIDs: ["E1", "E2"],
                    confidence: .high
                )
            ],
            evidence: makeEvidence()
        )
        let verifiedNode = ReportPresentation(report: verified).nodes[0]
        XCTAssertEqual(
            ResearchReportTimelineSection.nodeAccessibilityLabel(for: verifiedNode, language: .zh),
            "2026-10-01 · 发布预告 · 已核验 · 2 条引文"
        )

        let unsourced = BurstResearch(
            summary: "summary",
            timeline: [
                TimelineNode(date: "", title: "尚未落地的传闻", detail: "", confidence: .low)
            ]
        )
        let unsourcedNode = ReportPresentation(report: unsourced).nodes[0]
        XCTAssertEqual(
            ResearchReportTimelineSection.nodeAccessibilityLabel(for: unsourcedNode, language: .zh),
            "尚未落地的传闻 · 无来源 · 无引文"
        )
    }

    /// No evidence is a real state: chapter 04 disappears, but the conclusion
    /// still says "0 sources" instead of silently dropping the count line.
    func testConclusionMetaShowsZeroSourcesWhenEvidenceIsEmpty() {
        let report = BurstResearch(summary: "只有结论。", searchStatus: .succeeded)
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(report: report, language: .zh),
            "0 个来源 · 0 个域名"
        )
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(report: report, language: .en),
            "Sources: 0 · Domains: 0"
        )

        let reader = ResearchReportReader(
            report: report,
            contextID: nil,
            onOpenURL: { _, _ in }
        )
        XCTAssertFalse(reader.sections.contains(.sources))
        XCTAssertFalse(reader.sections.contains(.verification))
    }

    func testConclusionMetaCountsTimelineSourcesAndQuotes() {
        // The date label alone is prose; a span needs `sortDate`.
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(
                report: makeReportWithClaimsAndEvidence(),
                language: .zh
            ),
            "2 个节点 · 3 个来源 · 2 个域名 · 已核验 2/3 条引文 · 2 个独立来源"
        )

        var dated = makeReportWithClaimsAndEvidence()
        dated.timeline = [
            TimelineNode(
                date: "10月1日",
                title: "发布预告",
                detail: "",
                sortDate: Date(timeIntervalSince1970: 1_790_000_000)
            ),
            TimelineNode(
                date: "10月8日",
                title: "渠道备货",
                detail: "",
                sortDate: Date(timeIntervalSince1970: 1_790_604_800)
            ),
        ]
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(report: dated, language: .zh),
            "2 个节点 · 跨 7 天 · 3 个来源 · 2 个域名 · 已核验 2/3 条引文 · 2 个独立来源"
        )
    }

    /// Two nodes on one day have a span of zero days; "跨 0 天" reads like a
    /// bug, so the display falls back to the node count and keeps it.
    func testSameDayTimelineShowsNodeCountInsteadOfZeroDaySpan() {
        var sameDay = makeReportWithClaimsAndEvidence()
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        sameDay.timeline = [
            TimelineNode(date: "10月1日", title: "上午", detail: "", sortDate: day),
            TimelineNode(date: "10月1日", title: "下午", detail: "", sortDate: day),
        ]
        let metrics = ResearchReportMetrics(report: sameDay)
        XCTAssertEqual(metrics.timelineSpanDays, 0)
        XCTAssertNil(metrics.displaySpanDays)
        XCTAssertEqual(
            ResearchReportConclusionSection.metaText(report: sameDay, language: .zh),
            "2 个节点 · 3 个来源 · 2 个域名 · 已核验 2/3 条引文 · 2 个独立来源"
        )
    }

    /// The historical tag sits at the trailing edge of the full-width tab bar;
    /// it must keep drawing without squeezing the four chapters away.
    func testReaderRendersHistoricalTagBesideTheFullWidthNavigator() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = makeReportWithClaimsAndEvidence()
        for theme in AppTheme.allCases {
            for size in sizes {
                let tagged = try render(
                    state: "historical-nav",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output,
                    isHistorical: true
                )
                let plain = try render(
                    state: "historical-nav-off",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output
                )
                XCTAssertNotEqual(
                    tagged,
                    plain,
                    "historical tag must draw: \(theme.rawValue) \(Int(size.width))"
                )
            }
        }
    }

    /// The wide rail is gated on the detail pane's own width, not the window's.
    func testSourceRailGateIs820() {
        XCTAssertFalse(ResearchSourceRail.isVisible(detailWidth: 819))
        XCTAssertTrue(ResearchSourceRail.isVisible(detailWidth: 820))
    }

    /// The reader keeps the source index collapsed, so the expanded row and the
    /// two chapters are rendered on their own to prove they draw in both themes.
    func testReaderRendersVerificationAndSourceSections() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = makeReportWithClaimsAndEvidence()
        let item = try XCTUnwrap(report.evidence.first)

        for theme in AppTheme.allCases {
            for size in sizes {
                try render(
                    state: "verification-section",
                    theme: theme,
                    size: size,
                    output: output,
                    content: ResearchReportVerificationSection(
                        report: report,
                        isLegacy: false,
                        contextID: "record-1"
                    )
                )
                try render(
                    state: "source-index-section",
                    theme: theme,
                    size: size,
                    output: output,
                    content: ResearchReportSourceSection(
                        report: report,
                        onOpenURL: { _, _ in }
                    )
                )
                try render(
                    state: "source-row-expanded",
                    theme: theme,
                    size: size,
                    output: output,
                    content: ResearchSourceRow(
                        item: item,
                        isExpanded: .constant(true),
                        onOpenURL: { _, _ in }
                    )
                    .padding(18)
                )
            }
        }
    }

    /// Evidence without a verification block is a real state: chapter 03 must
    /// explain the gap instead of listing a chapter that draws nothing.
    func testReaderRendersVerificationGapNote() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let report = BurstResearch(
            summary: "来源已保留，但这次运行没有生成逐条核验。",
            overview: "",
            timeline: [],
            searchStatus: .succeeded,
            evidence: makeEvidence(),
            verification: nil
        )

        let reader = ResearchReportReader(
            report: report,
            contextID: nil,
            onOpenURL: { _, _ in }
        )
        XCTAssertEqual(reader.sections, [.conclusion, .timeline, .verification, .sources])

        for theme in AppTheme.allCases {
            for size in sizes {
                let data = try render(
                    state: "verification-gap",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output
                )
                XCTAssertGreaterThan(
                    data.count,
                    2_000,
                    "verification-gap-\(theme.rawValue)-\(Int(size.width))x\(Int(size.height))"
                )

                let sectionData = try render(
                    state: "verification-gap-section",
                    theme: theme,
                    size: size,
                    output: output,
                    content: ResearchReportVerificationSection(
                        report: report,
                        isLegacy: false,
                        contextID: nil
                    )
                )
                XCTAssertGreaterThan(
                    sectionData.count,
                    2_000,
                    "verification-gap-section-\(theme.rawValue)-\(Int(size.width))x\(Int(size.height))"
                )

                // Pixels, not bytes: the binary must differ from a header-only
                // chapter, otherwise the gap note is not being drawn at all.
                let headerOnly = try render(
                    state: "verification-gap-header-only",
                    theme: theme,
                    size: size,
                    output: output,
                    content: VStack(alignment: .leading, spacing: 9) {
                        WorkspaceSectionHeader(
                            symbol: "checklist",
                            title: "\(ResearchReportSection.verification.index) "
                                + ResearchReportSection.verification.title
                        )
                    }
                )
                XCTAssertNotEqual(
                    sectionData,
                    headerOnly,
                    "verification-gap-\(theme.rawValue)-\(Int(size.width))x\(Int(size.height)): "
                        + "the gap note must draw below the header"
                )
            }
        }
    }

    func testReaderRendersLegacyReport() throws {
        let output = try researchTestDirectory()
            .appendingPathComponent("report-reader-render-matrix", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        // A partially migrated artifact: evidence survives, but the verification
        // block does not. Section 03 must explain the gap instead of looking
        // empty, and the source index must still list what was kept.
        let report = BurstResearch(
            summary: "旧版流水线留下的报告只有结论和来源，没有主张账本。",
            overview: "",
            timeline: [
                TimelineNode(
                    date: "2026-09-20",
                    title: "旧版报告生成",
                    detail: "只保留了来源清单。",
                    confidence: .medium
                ),
            ],
            searchStatus: .succeeded,
            evidence: makeEvidence(),
            verification: nil,
            limitations: "旧版报告没有逐条核验主张。"
        )

        for theme in AppTheme.allCases {
            for size in sizes {
                try render(
                    state: "legacy-no-verification",
                    report: report,
                    theme: theme,
                    size: size,
                    output: output,
                    isLegacy: true
                )
            }
        }
    }

    // MARK: - Fixtures

    private func makeReportWithClaimsAndEvidence() -> BurstResearch {
        var verification = VerificationReport()
        verification.verdict = .unverified
        verification.strength = 2
        verification.independentSources = 2
        verification.claims = [
            ClaimCheck(
                claim: "新品将在十月发布",
                status: .supports,
                evidenceIDs: ["E1"],
                note: "两家媒体给出相同的月份。"
            ),
            ClaimCheck(
                claim: "渠道已开始备货",
                status: .unclear,
                evidenceIDs: ["E2", "E99"],
                note: "只有一家渠道口径。"
            ),
            ClaimCheck(
                claim: "售价维持上一代水平",
                status: nil,
                evidenceIDs: [],
                note: ""
            ),
        ]
        verification.conflicts = ["官方口径与渠道说法在时间上相差一周。"]
        verification.missing = ["发布时间未得到厂商确认", "备货规模没有公开数据"]

        return BurstResearch(
            summary: "两家媒体确认新品将于十月发布，渠道同步开始备货，售价仍未确认。",
            overview: "公司先释放预告，媒体随后确认，渠道跟进备货。",
            timeline: [
                TimelineNode(
                    date: "2026-10-01",
                    title: "发布预告",
                    detail: "公司释放新品预告。",
                    evidenceIDs: ["E1"],
                    confidence: .high
                ),
                TimelineNode(
                    date: "2026-10-08",
                    title: "渠道备货",
                    detail: "渠道端开始备货。",
                    evidenceIDs: ["E2"],
                    confidence: .low
                ),
            ],
            searchStatus: .succeeded,
            evidence: makeEvidence(),
            verification: verification,
            limitations: "只覆盖公开报道，未包含渠道内部数据。"
        )
    }

    private func makeEvidence() -> [EvidenceItem] {
        [
            evidenceItem(id: "E1", domain: "a.example", quoteVerified: true, stance: .supports),
            evidenceItem(id: "E2", domain: "a.example", quoteVerified: false, stance: .unclear),
            evidenceItem(id: "E3", domain: "b.example", quoteVerified: true, stance: .refutes),
        ]
    }

    private func evidenceItem(
        id: String,
        domain: String,
        quoteVerified: Bool,
        stance: EvidenceStance
    ) -> EvidenceItem {
        let url = "https://\(domain)/story/\(id.lowercased())"
        return EvidenceItem(
            id: id,
            url: url,
            canonicalURL: url,
            domain: domain,
            title: "Story \(id)",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            quote: "Quote \(id) from \(domain)",
            quoteVerified: quoteVerified,
            stance: stance,
            tier: .major,
            syndicationGroup: nil,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
    }

    @discardableResult
    private func render(
        state: String,
        report: BurstResearch,
        theme: AppTheme,
        size: NSSize,
        output: URL,
        isLegacy: Bool = false,
        isHistorical: Bool = false,
        onOpenEventTimeline: (() -> Void)? = nil
    ) throws -> RenderedImage {
        let view = ResearchReportReader(
            report: report,
            contextID: nil,
            isHistorical: isHistorical,
            isLegacy: isLegacy,
            onOpenURL: { _, _ in },
            onOpenEventTimeline: onOpenEventTimeline
        )
        return try render(
            state: state,
            theme: theme,
            size: size,
            output: output,
            content: view
        )
    }

    @discardableResult
    private func render(
        state: String,
        theme: AppTheme,
        size: NSSize,
        output: URL,
        colorScheme: ColorScheme? = nil,
        content: some View
    ) throws -> RenderedImage {
        let settings = AppSettings()
        settings.appTheme = theme

        let view = content
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            // Paint each theme's real surface: the reader itself is transparent,
            // so a window-colored harness would hide retro palette regressions.
            .background(
                theme == .retroEditorial
                    ? RetroEditorialTokens.paper
                    : Color(nsColor: .windowBackgroundColor)
            )
            .environment(settings)
            // Retro paints light paper, so the app pins a light appearance for
            // it (`AppSettings.resolvedColorScheme`). Without the same pin the
            // harness draws light text on cream and hides palette regressions.
            .environment(\.colorScheme, colorScheme ?? (theme == .retroEditorial ? .light : .dark))

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()

        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let bytesPerRow = bitmap.bytesPerRow
        let pixels = Data(
            bytes: try XCTUnwrap(bitmap.bitmapData),
            count: bytesPerRow * bitmap.pixelsHigh
        )

        let name = "\(state)-\(theme.rawValue)-\(Int(size.width))x\(Int(size.height)).png"
        try png.write(to: output.appendingPathComponent(name))

        XCTAssertGreaterThan(png.count, 2_000, name)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, Int(size.width), name)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsHigh, Int(size.height), name)

        window.contentView = nil
        return RenderedImage(png: png, pixels: pixels)
    }
}
