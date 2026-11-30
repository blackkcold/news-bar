import AppKit
import SwiftUI
import XCTest
@testable import NewsBar

/// The popup's height rules and its reading body, kept separate from the
/// rendering suite so a failure names the rule instead of a snapshot diff.
final class ResearchPanelSizingTests: XCTestCase {

    // MARK: - Frame height

    func testShortReportGetsTheFloorInsteadOfADialogSizedWindow() {
        // A report whose content cannot fill a page still gets a page.
        let height = ResearchPanelSizing.frameHeight(contentHeight: 200, screenVisibleHeight: 1_000)
        XCTAssertEqual(height, ResearchPanelSizing.minimumFrameHeight)
    }

    func testTypicalReportShrinksBelowTheOldFixedWindow() {
        // The real median overview is ~296 characters, which lands near 530pt
        // of content. The panel used to be a fixed 760.
        let content: CGFloat = 530
        let height = ResearchPanelSizing.frameHeight(contentHeight: content, screenVisibleHeight: 1_000)
        XCTAssertEqual(height, content + ResearchPanelSizing.titlebarHeight + ResearchPanelSizing.breathingRoom)
        XCTAssertLessThan(height, 760, "the fixed window left about 200pt empty")
        XCTAssertGreaterThan(height, ResearchPanelSizing.minimumFrameHeight)
    }

    func testLongReportStopsAtTheScreenFractionAndThenScrolls() {
        let screen: CGFloat = 1_000
        let ceiling = screen * ResearchPanelSizing.maximumFrameFraction
        let height = ResearchPanelSizing.frameHeight(contentHeight: 5_000, screenVisibleHeight: screen)
        XCTAssertEqual(height, ceiling, accuracy: 0.001)
        XCTAssertLessThan(height, screen, "the panel must leave the menu bar and dock visible")
    }

    func testCeilingNeverFallsBelowTheFloor() {
        // A tiny screen must not produce a frame shorter than the readable
        // minimum, or the panel would be unusable rather than merely tight.
        let height = ResearchPanelSizing.frameHeight(contentHeight: 5_000, screenVisibleHeight: 400)
        XCTAssertEqual(height, ResearchPanelSizing.minimumFrameHeight)
    }

    func testTitlebarIsCountedOnceNotTwice() {
        // The old code copied the SwiftUI content floor straight into
        // `contentMinSize`, which clipped 28pt of content. The arithmetic adds
        // the bar exactly once, so a frame built from the content floor must be
        // one title bar above it, never two.
        let content = ResearchPanelSizing.minimumFrameHeight
            - ResearchPanelSizing.titlebarHeight
        let height = ResearchPanelSizing.frameHeight(contentHeight: content, screenVisibleHeight: 2_000)
        XCTAssertEqual(
            height,
            content + ResearchPanelSizing.titlebarHeight + ResearchPanelSizing.breathingRoom,
            accuracy: 0.001
        )
        XCTAssertLessThan(
            height,
            content + ResearchPanelSizing.titlebarHeight * 2,
            "a doubled title bar would mean the bar is being added twice"
        )
    }

    func testWindowContentFloorMatchesTheSizingRules() {
        // `contentMinSize` is expressed in content coordinates, so it must be
        // the frame floor minus the title bar. Feeding it the frame floor would
        // make the window's real minimum 28pt taller than the rules allow.
        XCTAssertEqual(
            TransientResearchReportView.minimumContentHeight,
            ResearchPanelSizing.minimumFrameHeight - ResearchPanelSizing.titlebarHeight,
            accuracy: 0.001
        )
    }

    // MARK: - Growth direction

    func testHeightChangeKeepsTheTopEdgeFixed() {
        let frame = CGRect(x: 100, y: 200, width: 620, height: 560)
        let grown = ResearchPanelSizing.originKeepingTop(currentFrame: frame, newHeight: 700)
        XCTAssertEqual(grown.y, frame.maxY - 700, accuracy: 0.001)
        XCTAssertEqual(grown.x, frame.origin.x)
        // The bottom edge moves down; the top stays where the reader's eye is.
        XCTAssertEqual(grown.y + 700, frame.maxY, accuracy: 0.001)

        let shrunk = ResearchPanelSizing.originKeepingTop(currentFrame: frame, newHeight: 480)
        XCTAssertEqual(shrunk.y + 480, frame.maxY, accuracy: 0.001)
    }

    // MARK: - Reading body

    func testPopupBodyIsTheOverviewAndTheSummaryStaysOutOfIt() {
        let presentation = ResearchReportPresentation.popup
        XCTAssertTrue(presentation.usesOverviewAsBody)
        XCTAssertFalse(
            presentation.showsOverviewInConclusion,
            "the overview is the body now; a disclosure for it would repeat the same copy"
        )
        // The workbench keeps the summary as its body: it is a management
        // surface where the one-line answer is what people scan for.
        XCTAssertFalse(ResearchReportPresentation.workspace.usesOverviewAsBody)
    }

    /// The paragraph layout belongs to the popup. Both hosts render this view,
    /// so a change here reaches the workbench as well — and the workbench's
    /// summary briefly lost its own line spacing to exactly that. The switch
    /// makes the choice explicit instead of implied by the body text.
    func testOnlyThePopupSplitsTheBodyIntoParagraphs() {
        XCTAssertTrue(ResearchReportPresentation.popup.splitsBodyIntoParagraphs)
        XCTAssertFalse(
            ResearchReportPresentation.workspace.splitsBodyIntoParagraphs,
            "the workbench shares this view and must keep its single-Text body"
        )
    }

    func testPopupReaderSectionsDoNotDependOnTheBodyChoice() {
        // Swapping the body must not add or remove a chapter.
        var report = BurstResearch(summary: "一句话。", overview: "一段背景。")
        report.timeline = [TimelineNode(date: "2026-11-01", title: "节点", detail: "细节")]
        let popup = ResearchReportReader(
            report: report, contextID: nil, onOpenURL: { _, _ in }, presentation: .popup
        )
        let workspace = ResearchReportReader(report: report, contextID: nil, onOpenURL: { _, _ in })
        XCTAssertEqual(popup.sections, workspace.sections)
    }

    // MARK: - Unverified verdict

    /// The popup drops the unverified pill and explains the case in the body.
    ///
    /// The two halves have to move together. Hiding the pill alone was the
    /// original plan, on the theory that "the body already says it" — but the
    /// conclusion chapter never drew `limitations`, and the only chapter that
    /// did is folded away by default, so on 97% of reports the first screen
    /// would have carried no trust signal at all.
    func testPopupReplacesTheUnverifiedPillWithAReason() {
        let popup = ResearchReportPresentation.popup
        XCTAssertFalse(popup.showsUnverifiedVerdictTag)
        XCTAssertTrue(
            popup.showsUnverifiedReason,
            "hiding the pill without drawing the reason leaves the first screen silent"
        )
        // The workbench keeps both: it is a management surface, and its chapter
        // list has no fold, so the pill there is not the only signal.
        XCTAssertTrue(ResearchReportPresentation.workspace.showsUnverifiedVerdictTag)
        XCTAssertFalse(ResearchReportPresentation.workspace.showsUnverifiedReason)
    }

    func testUnverifiedReasonIsTheFirstParagraphAndOnlyForUnverified() {
        func report(verdict: VerificationReport.Verdict, limitations: String) -> BurstResearch {
            var report = BurstResearch(summary: "一句话。", overview: "一段背景。")
            var verification = VerificationReport()
            verification.verdict = verdict
            report.verification = verification
            report.limitations = limitations
            return report
        }

        let twoParagraphs = report(
            verdict: .unverified,
            limitations: "缺乏官方确认。\n\n其余细节仍未公布。"
        )
        XCTAssertEqual(
            ResearchReportConclusionSection.unverifiedReason(in: twoParagraphs),
            "缺乏官方确认。",
            "only the paragraph that names the blocker belongs on the first screen"
        )

        // Every other verdict has nothing to explain; an empty block would be
        // worse than none, so the helper returns nil rather than "".
        let confirmed = report(verdict: .confirmed, limitations: "缺乏官方确认。")
        XCTAssertNil(ResearchReportConclusionSection.unverifiedReason(in: confirmed))

        let noNote = report(verdict: .unverified, limitations: "   ")
        XCTAssertNil(ResearchReportConclusionSection.unverifiedReason(in: noNote))
    }

    /// A paragraph is not a line. Models hard-wrap long sentences, and cutting
    /// at the first newline would put half a clause on the first screen — the
    /// same defect as a truncated caption, in the one block that exists to tell
    /// the reader why nothing is confirmed.
    ///
    /// Chinese rejoins with no separator; Latin text needs the space the wrap
    /// replaced. Both are asserted here because a single-convention join is
    /// wrong for one of the two languages this app ships.
    func testUnverifiedReasonRejoinsHardWrappedLines() {
        func report(_ limitations: String) -> BurstResearch {
            var report = BurstResearch(summary: "一句话。", overview: "一段背景。")
            var verification = VerificationReport()
            verification.verdict = .unverified
            report.verification = verification
            report.limitations = limitations
            return report
        }

        XCTAssertEqual(
            ResearchReportConclusionSection.unverifiedReason(
                in: report("缺乏官方确认，\n相关数字仅来自媒体报道。")
            ),
            "缺乏官方确认，相关数字仅来自媒体报道。",
            "a wrapped Chinese sentence must not be cut at the newline"
        )

        XCTAssertEqual(
            ResearchReportConclusionSection.unverifiedReason(
                in: report("No official confirmation,\nthe figures come from press reports.")
            ),
            "No official confirmation, the figures come from press reports.",
            "a wrapped Latin sentence needs the space back, not a direct join"
        )

        // A real paragraph break still ends the first screen's excerpt.
        XCTAssertEqual(
            ResearchReportConclusionSection.unverifiedReason(
                in: report("缺乏官方确认。\n\n其余细节仍未公布。")
            ),
            "缺乏官方确认。"
        )
    }

    // MARK: - Caption width

    func testCaptionShowsARealTitleInFull() {
        // A caption is two lines at 118pt. That is measured, not assumed: over
        // the 255 real timeline nodes on this machine, titles have a median of
        // 14 Chinese characters and one line at 118pt shows only 28% of them in
        // full. Two lines take that to 91%, and the remaining 9% get a hover
        // tip. One line was the old shape, and it ellipsized 72% of real
        // titles — the reader could not finish the label pointing at a node.
        let width = ResearchTimelineStrip.captionTextWidth
        let lines = CGFloat(ResearchTimelineStrip.captionLineLimit)
        XCTAssertEqual(lines, 2, "one line ellipsizes most real titles")

        // Capacity is width × lines. At 11pt a Chinese glyph is ~11pt wide, so
        // 2 × 118pt holds about 21 of them — comfortably more than the 12 the
        // synthesis prompt permits, which is what removed the contradiction
        // where a title that followed the prompt exactly still got cut.
        let capacity = width * lines / 11
        XCTAssertGreaterThan(capacity, 20, "two lines must hold the prompt's 12-character budget twice over")
        XCTAssertGreaterThan(capacity, 12, "the prompt's own 12-character limit must fit without truncating")

        // The width itself must not grow: three captions, their horizontal
        // padding, the state dot, the spacings and the badge slot have to stay
        // inside a 620pt window's 584pt of content.
        let perCaption = width + 18 + 6 + 5
        let row = perCaption * 3 + 8 * 2 + 6 + 40
        XCTAssertLessThan(row, 584, "three captions plus the badge must fit the narrow window")
    }

    /// The two lines have to exist in the view, not only in a constant.
    ///
    /// The previous test asserted `captionLineLimit == 2` and the arithmetic
    /// around it, so setting the view back to `.lineLimit(1)` while leaving the
    /// constant alone kept the suite green — verified by mutation. Height is the
    /// only thing that says a second line was laid out, and it can only be
    /// measured on the view itself, which is why the title lives in
    /// `ResearchTimelineCaptionTitle` instead of inline in the strip.
    ///
    /// Measured values at 118pt: one line is 14pt, two lines 28pt. The
    /// assertion is a ratio rather than a pixel constant so it survives a font
    /// metrics change; what it pins down is that a long title takes twice the
    /// vertical space of a short one.
    @MainActor
    func testCaptionLaysOutTwoLinesForALongTitle() throws {
        let width = ResearchTimelineStrip.captionTextWidth

        func height(_ title: String) -> CGFloat {
            let view = ResearchTimelineCaptionTitle(title: title, isRetro: false)
                .frame(width: width, alignment: .leading)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
            host.layoutSubtreeIfNeeded()
            let measured = host.fittingSize.height
            host.removeFromSuperview()
            return measured
        }

        let single = height("发布")
        let double = height("苹果智能眼镜细节被媒体曝光第三批供应商已开始备货")

        XCTAssertGreaterThan(single, 0, "the caption rendered nothing at all")
        XCTAssertEqual(
            double, single * 2, accuracy: 0.5,
            "a long title must occupy two lines; equal heights mean the view is back to one line"
        )
    }
}
