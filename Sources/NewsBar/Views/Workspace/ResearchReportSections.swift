import SwiftUI

private struct ResearchReaderHeading: View {
    @Environment(\.researchReportPresentation) private var presentation
    let section: ResearchReportSection
    let symbol: String
    var count: String? = nil
    var focus: AccessibilityFocusState<ResearchReportSection?>.Binding? = nil

    var body: some View {
        let header = WorkspaceSectionHeader(
            symbol: symbol,
            title: presentation.usesReadableChapters && section == .verification
                ? "research.report.verification.chapter".localized : presentation.title(section),
            trailing: presentation.showsChapterCounts ? count : nil
        )
        if let focus {
            header.accessibilityAddTraits(.isHeader).accessibilityFocused(focus, equals: section)
        } else {
            header
        }
    }
}

// MARK: - Conclusion

/// The report's conclusion: the full summary, data-backed counts, the two most
/// pressing gaps, and the background folded away. No "key facts" are invented
/// from prose — every number here comes from `ResearchReportMetrics`.
struct ResearchReportConclusionSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.researchReportPresentation) private var presentation

    let report: BurstResearch
    var isLegacy: Bool = false
    let supplementaryLinks: [SupplementaryReportLink]
    let headingFocus: AccessibilityFocusState<ResearchReportSection?>.Binding?
    let onJump: ((ResearchReportSection) -> Void)?

    @State private var showsOverview: Bool

    init(
        report: BurstResearch, isLegacy: Bool = false, supplementaryLinks: [SupplementaryReportLink] = [],
        headingFocus: AccessibilityFocusState<ResearchReportSection?>.Binding? = nil,
        onJump: ((ResearchReportSection) -> Void)? = nil
    ) {
        self.report = report
        self.isLegacy = isLegacy
        self.supplementaryLinks = supplementaryLinks
        self.headingFocus = headingFocus
        self.onJump = onJump
        // Background is only open by default when there is no summary to read.
        let summaryIsEmpty = report.summary
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        _showsOverview = State(initialValue: summaryIsEmpty)
    }

    private var isRetro: Bool { settings.appTheme == .retroEditorial }
    private var metrics: ResearchReportMetrics { ResearchReportMetrics(report: report) }
    private var hasSummary: Bool {
        !report.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var trimmedOverview: String {
        report.overview.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if presentation.showsHeading(.conclusion) {
                ResearchReaderHeading(section: .conclusion, symbol: "text.alignleft", focus: headingFocus)
            }

            // Key points first. A reader scanning the popup needs the substance
            // as separate points; the prose below then carries the narrative.
            // Nothing renders when the report predates `brief` or when every
            // card failed validation, so an old record looks exactly as it did.
            if presentation.showsBriefCards, !report.brief.isEmpty {
                briefCards
            }

            bodyCopy

            // The meta strip is hidden only for a legacy report with no sources:
            // an explicit "0 sources" on an imported artifact that never had a
            // source list is noise, while a modern 0 is a real finding.
            if !metaText.isEmpty {
                metaStrip
            }

            // The verdict used to be a pill above this copy. It read
            // "unverified" on 71 of 73 reports on this machine, so it became
            // chrome; the pill is gone from the popup and the reason takes its
            // place here, where it can say *why* rather than repeat *what*.
            // The full limitation text stays in the verification chapter.
            if presentation.showsUnverifiedReason, let reason = Self.unverifiedReason(in: report) {
                unverifiedReasonBlock(reason)
            }

            // The popup turns the verification jump link off because the fold
            // strip is the single entrance, and it then must not fall through
            // to the missing-summary strip: the two used to be an either/or
            // pair, and the popup now renders neither. The missing items live
            // in the verification chapter only.
            if let section = presentation.verificationAnchor(in: report), let onJump {
                Button {
                    onJump(section)
                } label: {
                    Label("research.report.verification.jump".localized, systemImage: "arrow.down")
                }
                .buttonStyle(.link)
            } else if !presentation.linksToVerification,
                      presentation.showsMissingSummaryInConclusion,
                      metrics.missingCount > 0, let missing = report.verification?.missing, !missing.isEmpty {
                missingStrip(missing)
            }

            if !trimmedOverview.isEmpty, presentation.showsOverviewInConclusion {
                overviewDisclosure
            }

            ForEach(Self.noteKeys(report: report, isLegacy: isLegacy, supplementaryLinks: supplementaryLinks), id: \.self) { key in
                note(Self.noteSymbol(key), key)
            }
        }
        .onChange(of: WorkspaceReportDigest.make(report)) {
            // A swapped report must not inherit the previous overview state.
            showsOverview = report.summary
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        }
        .accessibilityElement(children: .contain)
    }

    /// The chapter's reading copy.
    ///
    /// The popup shows the overview here, not the summary: a deep research
    /// report exists to hand the reader material the original article did not
    /// carry, and the summary is by definition a restatement of that article.
    /// A report whose overview is missing falls back to the summary rather
    /// than showing a blank body — old records always carry both, but the
    /// contract must not depend on that.
    ///
    /// The popup stacks the copy paragraph by paragraph, because the model
    /// writes 2–4 paragraphs separated by a blank line and handing the whole
    /// string to a single `Text` makes the paragraph gap identical to the line
    /// gap. The workbench keeps its one `Text` with its own line spacing; this
    /// view is shared, so the decision belongs to `presentation`.
    @ViewBuilder
    private var bodyCopy: some View {
        let text = presentation.usesOverviewAsBody && !trimmedOverview.isEmpty
            ? trimmedOverview
            : (hasSummary ? report.summary : "")
        if text.isEmpty {
            EmptyView()
        } else if presentation.splitsBodyIntoParagraphs {
            paragraphStack(text)
        } else {
            // The workbench's rendering, unchanged: one run of text, line
            // spacing 2. It was briefly routed through the paragraph stack,
            // which restyled a host outside this work's scope.
            Text(text)
                .font(presentation.bodyFont(14, isRetro: isRetro))
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func paragraphStack(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(ResearchProseParagraphs.split(text).enumerated()), id: \.offset) { _, paragraph in
                Text(paragraph)
                    .font(presentation.bodyFont(14, isRetro: isRetro))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The report's key points, as a labeled list above the prose.
    ///
    /// Deliberately **not** a card grid. Three reasons:
    ///
    /// 1. A grid needs a fixed column width, and a fixed width is what forced
    ///    the caption truncation this codebase already paid for once;
    /// 2. the points differ in length — "2027 年 3 月 21 日起施行" is a line,
    ///    "取消贷款罚息利率上下限，罚息利率、计息方式及宽限期由金融机构与借款人
    ///    协商确定" is three — so equal cells would waste vertical space on some
    ///    and clip others;
    /// 3. a label plus text reads as a definition list, which is what these are:
    ///    answers to specific questions, not six independent facts.
    ///
    /// Height is whatever the content needs. No `frame(height:)` anywhere: the
    /// panel already sizes itself to measured content height, and a fixed
    /// container here would clip at 620pt with large text — the exact failure
    /// the reading sheet was rewritten to remove.
    ///
    /// A point with no evidence IDs is background: the report read it in the
    /// seed article or the dossier but could not verify it against a quote. The
    /// label stays secondary and a quiet dot marks it, because "we read this"
    /// and "we verified this" are different claims and the reader is entitled
    /// to see which one they are getting.
    private var briefCards: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(report.brief.enumerated()), id: \.offset) { _, item in
                briefRow(item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Extra room below, not a rule or a box. The conclusion's VStack spacing
        // is 12pt and the row spacing above is 9pt, so without this the cards
        // sat 3pt apart from the prose and read as the first paragraph rather
        // than as a separate block. Typesetting the separation with whitespace
        // is this codebase's rule: hierarchy comes from size, family, tracking
        // and space, never from containers or borders.
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }

    private func briefRow(_ item: BriefItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            // `minWidth`, not `width`. A fixed 64pt column holds four Chinese
            // characters at the base size, but the popup scales its fonts with
            // the system text size (up to 3×), where the same four characters
            // need ~130pt and would wrap to three lines, dragging the whole row's
            // baseline with them. A minimum lets the column grow and the text
            // column absorb the difference; nothing is ever clipped.
            Text(item.label.isEmpty ? " " : item.label)
                .font(presentation.bodyFont(11, isRetro: isRetro).weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(item.text)
                    // 14, not 13: `fontSize` resolves anything below
                    // `primaryFallbackThreshold` (13.5) to `secondaryFontSize`,
                    // so 11 and 13 both came out at 12.5 — the label and its
                    // own text rendered at the same size, and both came out
                    // *smaller* than the 16pt prose below them. The first thing
                    // on screen must not be the smallest type on it.
                    .font(presentation.bodyFont(14, isRetro: isRetro))
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if item.evidenceIDs.isEmpty {
                    // Background, not verified. A 5pt dot rather than a label:
                    // the distinction has to be visible without spending a line
                    // on every row, and a lowercase "背景" chip on five rows
                    // would out-shout the text it annotates.
                    Circle()
                        .fill(Color.secondary.opacity(0.45))
                        .frame(width: 4, height: 4)
                        .accessibilityLabel("research.report.brief.background".localized)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// What chapter 01 must say out loud. A legacy report always gets the
    /// "re-run" note; the missing-evidence sentence is added only when there
    /// really is no evidence, because legacy imports usually keep theirs and a
    /// blanket note would contradict chapters 03 and 04.
    static func noteKeys(
        report: BurstResearch, isLegacy: Bool, supplementaryLinks: [SupplementaryReportLink] = []
    ) -> [String] {
        var keys: [String] = []
        if isLegacy {
            keys.append("research.oldReport")
            if report.evidence.isEmpty && supplementaryLinks.isEmpty {
                keys.append("research.report.legacy.note")
            }
        }
        if report.searchStatus == .failed {
            keys.append("research.report.searchFailed")
        }
        return keys
    }

    private static func noteSymbol(_ key: String) -> String {
        key == "research.report.searchFailed" ? "wifi.exclamationmark" : "info.circle"
    }

    /// The first paragraph of the report's own limitation note, when the
    /// verdict is `unverified`.
    ///
    /// One paragraph, not one line. The whole note runs to six lines on this
    /// machine, and its first paragraph is the part that names the blocker
    /// ("no official confirmation", "reports disagree"). Lines inside that
    /// paragraph are joined rather than cut: a model that hard-wraps a long
    /// sentence would otherwise leave half a clause on the first screen, which
    /// is the same failure as the truncated captions this release fixes.
    ///
    /// The join is language-aware because the separator differs: Chinese text
    /// runs together, Latin text needs the space back. Both cases are covered by
    /// `testUnverifiedReasonRejoinsHardWrappedLines`.
    ///
    /// Nil for every other verdict — a confirmed report has nothing to explain,
    /// and drawing an empty block would be worse than drawing none.
    static func unverifiedReason(in report: BurstResearch) -> String? {
        guard report.verification?.verdict == .unverified else { return nil }
        let note = report.limitations.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return nil }
        let paragraph = note
            .components(separatedBy: "\n\n")
            .lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let paragraph else { return nil }
        return rejoinWrappedLines(paragraph)
    }

    /// Collapse the line breaks inside one paragraph without inventing a pause.
    ///
    /// Chinese is written without spaces, so a wrapped line joins directly;
    /// Latin text needs the space the wrap replaced. The check is whether the
    /// paragraph contains Han characters at all, which is stable for the two
    /// languages this app ships in.
    private static func rejoinWrappedLines(_ paragraph: String) -> String {
        let lines = paragraph
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count > 1 else { return paragraph }
        let hasHan = paragraph.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
        }
        return lines.joined(separator: hasHan ? "" : " ")
    }

    /// Reads as a caption under the counts, not as a warning banner: the
    /// verdict is context for the copy above it, and a filled strip would
    /// compete with the summary for the first screen.
    private func unverifiedReasonBlock(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: presentation.fontSize(9.5), weight: .semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(presentation.bodyFont(10.5, isRetro: isRetro))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            L10n.string(
                "research.verdict.unverified.reason.a11y",
                language: settings.appLanguage,
                L10n.string("research.verdict.unverified", language: settings.appLanguage),
                text
            )
        )
    }

    /// Which parts of the count line a host wants.
    ///
    /// The workbench is a management surface: it keeps every count. The popup
    /// reads like a report, and two of the five parts of the full line were
    /// measured to be dead weight on this machine's reports — "quotes verified
    /// N/N" was 155/155 in every one of them, so the number never varied. Both
    /// are dropped there and the slot goes to the best source tier, which
    /// explains the verdict instead of restating it.
    ///
    /// The second reason used to be different: `independentSources` equalled
    /// the distinct domain count "with no exception because no evidence item
    /// ever carried a `syndicationGroup`". That was true when it was measured
    /// and is not true any more — publisher identity now collapses same-newsroom
    /// domains, and real reports do carry syndication groups. The decision still
    /// stands, on the count above: the popup shows the source tier because a
    /// management count is not what a reader needs on the first screen. Re-check
    /// this if that judgement changes; do not re-derive it from the old reason.
    enum MetaScope {
        case all
        case evidence
    }

    /// One honest count per line of the report. A modern report always shows its
    /// source count, including zero, so an empty evidence set is stated rather
    /// than silently dropped. A legacy report without evidence hides the line:
    /// it never had a source list, and "0 sources" would read like a finding.
    static func metaText(
        report: BurstResearch,
        language: AppLanguage,
        isLegacy: Bool = false,
        hasSupplementaryLinks: Bool = false,
        scope: ResearchReportPresentation.MetaScope = .all
    ) -> String {
        let metrics = ResearchReportMetrics(report: report)
        var parts: [String] = []
        if metrics.timelineNodeCount > 0, scope == .all {
            if let span = metrics.displaySpanDays {
                parts.append(L10n.string(
                    "research.report.meta.timeline",
                    language: language,
                    metrics.timelineNodeCount,
                    span
                ))
            } else {
                parts.append(L10n.string(
                    "research.report.meta.timelineNoSpan",
                    language: language,
                    metrics.timelineNodeCount
                ))
            }
        }
        if metrics.evidenceCount > 0 || (!isLegacy && !hasSupplementaryLinks) {
            // The popup drops the domain count with the other duplicates: with
            // no syndication group in any of the 36 reports measured here,
            // "N domains" and "N sources" were the same number twice.
            parts.append(scope == .all
                ? L10n.string(
                    "research.report.meta.sources",
                    language: language,
                    metrics.evidenceCount,
                    metrics.domainCount
                )
                : L10n.string(
                    "research.report.meta.sourcesPlain",
                    language: language,
                    metrics.evidenceCount
                ))
        }
        if scope == .all {
            if metrics.verifiedQuoteCount > 0 {
                parts.append(L10n.string(
                    "research.report.meta.quotes",
                    language: language,
                    metrics.verifiedQuoteCount,
                    metrics.evidenceCount
                ))
            }
            if metrics.independentSourceCount > 0 {
                parts.append(L10n.string(
                    "research.report.meta.independentSources",
                    language: language,
                    metrics.independentSourceCount
                ))
            }
        } else if let quality = bestSourceQualityKey(for: report) {
            parts.append(L10n.string(quality, language: language))
        }
        return parts.joined(separator: " · ")
    }

    /// The strongest tier present, in words a reader already understands. A
    /// number ("tier 3") would need the reader to know that 1 is better than 3
    /// before it means anything, which is the same tax the verdict pill charges.
    ///
    /// Nil for an empty evidence set: there is no quality to name, and a word
    /// there would describe sources that do not exist.
    static func bestSourceQualityKey(for report: BurstResearch) -> String? {
        guard let best = report.evidence.map(\.tier.rawValue).min().flatMap(SourceTier.init(rawValue:))
        else { return nil }
        switch best {
        case .primary: return "research.report.meta.sourceQuality.primary"
        case .major: return "research.report.meta.sourceQuality.major"
        case .industry: return "research.report.meta.sourceQuality.industry"
        case .social: return "research.report.meta.sourceQuality.social"
        }
    }

    private var metaText: String {
        Self.metaText(
            report: report, language: settings.appLanguage, isLegacy: isLegacy,
            hasSupplementaryLinks: !supplementaryLinks.isEmpty,
            scope: presentation.countLineScope
        )
    }

    /// The popup draws the counts as plain secondary text: they are context for
    /// the summary, not a badge competing with it. The workbench keeps the
    /// filled strip it has always had.
    ///
    /// The plain line asks the presentation for its secondary size instead of
    /// hard-coding 12: it must scale with Dynamic Type like every other text
    /// tier, and it must be the same 12.5pt the rest of the secondary copy uses.
    @ViewBuilder
    private var metaStrip: some View {
        let label = Text(metaText)
        let styled = label
            .font(.system(
                size: presentation.usesPlainCountLine ? presentation.fontSize(10.5) : 10,
                weight: presentation.usesPlainCountLine ? .regular : .medium,
                design: isRetro ? .serif : .default
            ))
            .foregroundStyle(.secondary)
        if presentation.usesPlainCountLine {
            styled
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(metaText)
        } else {
            styled
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.22))
                .editorialClipShape(cornerRadius: 7)
                .accessibilityLabel(metaText)
        }
    }

    private func missingStrip(_ missing: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
                Text(L10n.string(
                    "research.report.missing.summary",
                    language: settings.appLanguage,
                    metrics.missingCount
                ))
                .font(.system(size: 10.5, weight: .semibold))
                Spacer(minLength: 0)
                if missing.count > 2 {
                    Text(L10n.string(
                        "research.report.missing.more",
                        language: settings.appLanguage,
                        missing.count - 2
                    ))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(missing.prefix(2).enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 3.5, height: 3.5)
                        .padding(.top, 5)
                        .accessibilityHidden(true)
                    Text(item)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
        .editorialClipShape(cornerRadius: 8)
    }

    private var overviewDisclosure: some View {
        DisclosureGroup(isExpanded: $showsOverview) {
            Text(trimmedOverview)
                .font(presentation.bodyFont(12, isRetro: isRetro))
                .lineSpacing(2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 5)
        } label: {
            Text("research.report.overview".localized)
                .font(.system(size: 11, weight: .semibold, design: isRetro ? .serif : .default))
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.14))
        .editorialClipShape(cornerRadius: 8)
    }

    private func note(_ symbol: String, _ key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .accessibilityHidden(true)
            Text(key.localized)
                .font(.system(size: 10))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
    }
}

// MARK: - Timeline

/// The report's own timeline, not the workspace's event timeline. Node states
/// come from `ReportPresentation`, so an unsourced or unverified node can never
/// look verified.
struct ResearchReportTimelineSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.researchReportPresentation) private var readerPresentation

    let report: BurstResearch
    let contextID: String?
    var isLegacy: Bool = false
    var onOpenEventTimeline: (() -> Void)? = nil
    var headingFocus: AccessibilityFocusState<ResearchReportSection?>.Binding? = nil

    private var isRetro: Bool { settings.appTheme == .retroEditorial }
    private var accent: Color { isRetro ? RetroEditorialTokens.brick : .accentColor }

    var body: some View {
        let metrics = ResearchReportMetrics(report: report)
        let presentation = ReportPresentation(report: report, isLegacy: isLegacy)
        return VStack(alignment: .leading, spacing: 10) {
            ResearchReaderHeading(
                section: .timeline, symbol: "clock",
                count: trailingCount(presentation: presentation, metrics: metrics), focus: headingFocus
            )

            if presentation.nodes.isEmpty {
                emptyState
            } else {
                coverageLine(presentation)
                VStack(alignment: .leading, spacing: 13) {
                    ForEach(presentation.nodes) { node in
                        nodeRow(node)
                            // Its own namespace: the timeline strip's capsules
                            // carry the bare node id, and a reader scrolling to
                            // "show me this node in the detail" must land here,
                            // not on the capsule.
                            .id(ResearchReportNodeAnchor.detail(node.id))
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func trailingCount(
        presentation: ReportPresentation,
        metrics: ResearchReportMetrics
    ) -> String {
        let count = presentation.nodes.count
        // A zero-day span means "same day", which is not worth a span phrase.
        if let span = metrics.displaySpanDays {
            return L10n.string(
                "research.report.timeline.count",
                language: settings.appLanguage,
                count,
                span
            )
        }
        return L10n.string(
            "research.report.meta.timelineNoSpan",
            language: settings.appLanguage,
            count
        )
    }

    private func coverageLine(_ presentation: ReportPresentation) -> some View {
        HStack(spacing: 6) {
            Text(L10n.string(
                "research.report.timeline.coverage",
                language: settings.appLanguage,
                presentation.verifiedNodeCount,
                presentation.nodes.count
            ))
            if presentation.unsourcedNodeCount > 0 {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(L10n.string(
                    "research.report.timeline.unsourced",
                    language: settings.appLanguage,
                    presentation.unsourcedNodeCount
                ))
            }
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
    }

    /// One VoiceOver stop per node: date, title, state and citation count. The
    /// detail stays a separate reading element and the chips stay buttons, so
    /// the combined line never swallows the quote popovers.
    static func nodeAccessibilityLabel(
        for item: ReportPresentation.Node,
        language: AppLanguage
    ) -> String {
        var parts: [String] = []
        if !item.node.date.isEmpty {
            parts.append(item.node.date)
        }
        parts.append(item.node.title)
        parts.append(stateText(item.state, language: language))
        parts.append(citationCountText(item.evidence.count, language: language))
        return parts.joined(separator: " · ")
    }

    private static func stateText(
        _ state: ReportPresentation.NodeState,
        language: AppLanguage
    ) -> String {
        switch state {
        case .verified: return L10n.string("research.node.verified", language: language)
        case .citedUnverified: return L10n.string("research.node.unverified", language: language)
        case .unsourced: return L10n.string("research.node.unsourced", language: language)
        }
    }

    private static func citationCountText(_ count: Int, language: AppLanguage) -> String {
        count == 0
            ? L10n.string("research.report.claims.noEvidence", language: language)
            : L10n.string("research.report.timeline.citations", language: language, count)
    }

    private func nodeRow(_ item: ReportPresentation.Node) -> some View {
        HStack(alignment: .top, spacing: 9) {
            stateDot(item.state)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if !item.node.date.isEmpty {
                        Text(item.node.date)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(item.node.title)
                        .font(readerPresentation.bodyFont(12, weight: .semibold, isRetro: isRetro))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.nodeAccessibilityLabel(
                    for: item,
                    language: settings.appLanguage
                ))

                if !item.node.detail.isEmpty {
                    Text(item.node.detail)
                        .font(readerPresentation.bodyFont(11.5, isRetro: isRetro))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if !item.evidence.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(item.evidence) { evidence in
                            ResearchEvidenceChip(
                                id: evidence.id,
                                evidence: evidence,
                                contextID: contextID
                            )
                        }
                    }
                    .padding(.top, 1)
                }
            }
        }
    }

    /// Decorative: the node's combined accessibility label already carries the
    /// state, so the dot must not be announced a second time.
    @ViewBuilder
    private func stateDot(_ state: ReportPresentation.NodeState) -> some View {
        switch state {
        case .verified:
            Circle()
                .fill(accent)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        case .citedUnverified:
            Circle()
                .strokeBorder(
                    Color.orange,
                    style: StrokeStyle(lineWidth: 1.2, dash: [2, 2])
                )
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        case .unsourced:
            Circle()
                .fill(Color.secondary.opacity(0.5))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("research.report.timeline.empty.title".localized)
                .font(.system(size: 12, weight: .semibold, design: isRetro ? .serif : .default))
            Text("research.report.timeline.empty.body".localized)
                .font(.system(size: 11, design: isRetro ? .serif : .default))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            if let onOpenEventTimeline {
                Button("research.report.timeline.empty.action".localized, action: onOpenEventTimeline)
                    .buttonStyle(EditorialActionButtonStyle(tone: .secondary, compact: true))
                    .padding(.top, 1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .newsCardSurface(cornerRadius: 10)
    }
}

// MARK: - Verification

/// Chapter 03 keeps two questions apart on purpose: whether each quote was
/// found in the fetched page (evidence) and whether each claim has at least one
/// verified quote behind it (claim support). A claim that cites nothing is not
/// shown as supported; a quote that failed the check is not shown as verified.
struct ResearchReportVerificationSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.researchReportPresentation) private var presentation

    let report: BurstResearch
    var isLegacy: Bool = false
    var contextID: String? = nil
    let headingFocus: AccessibilityFocusState<ResearchReportSection?>.Binding?

    @State private var expandedClaims: Set<String>
    @State private var showsConflicts = false
    @State private var showsMissing = false

    init(
        report: BurstResearch,
        isLegacy: Bool = false,
        contextID: String? = nil,
        initiallyExpandedClaimIDs: Set<String> = [],
        headingFocus: AccessibilityFocusState<ResearchReportSection?>.Binding? = nil
    ) {
        self.report = report
        self.isLegacy = isLegacy
        self.contextID = contextID
        self.headingFocus = headingFocus
        _expandedClaims = State(initialValue: initiallyExpandedClaimIDs)
    }

    private var isRetro: Bool { settings.appTheme == .retroEditorial }
    private var evidenceByID: [String: EvidenceItem] {
        Dictionary(report.evidence.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    /// Which note explains a missing verification block, or nil when the block
    /// exists. Chapter 03 draws its gap state from this key, so a blank chapter
    /// and a silent regression are the same failure: the key is the contract.
    var gapNoteKey: String? {
        guard report.verification == nil else { return nil }
        return isLegacy
            ? "research.legacy.noVerification"
            : "research.report.verification.none"
    }

    var body: some View {
        Group {
            if let verification = report.verification {
                verificationBody(verification)
            } else if let gapNoteKey {
                VStack(alignment: .leading, spacing: 9) {
                    header
                    note(presentation.usesReadableChapters ? "research.report.verification.noChecks" : gapNoteKey)
                    if let limitations = presentation.visibleLimitations(in: report) {
                        limitationsBlock(limitations)
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
        // Attached outside the branches so a version swap still resets the
        // expansion state when the new report has a verification block.
        .onChange(of: WorkspaceReportDigest.make(report)) {
            expandedClaims = []
            showsConflicts = false
            showsMissing = false
        }
    }

    /// The chapter must never draw a header over nothing: without a
    /// verification block it explains which kind of gap the reader is seeing.
    private func note(_ key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 9, weight: .semibold))
                .accessibilityHidden(true)
            Text(key.localized)
                .font(.system(size: 10.5, design: isRetro ? .serif : .default))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
    }

    private var header: some View {
        ResearchReaderHeading(section: .verification, symbol: "checklist", focus: headingFocus)
    }

    private func verificationBody(_ verification: VerificationReport) -> some View {
        let metrics = ResearchReportMetrics(report: report)
        return VStack(alignment: .leading, spacing: 11) {
            header
            verdictRow(verification, metrics: metrics)

            if !verification.claims.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(verification.claims.enumerated()), id: \.offset) { _, claim in
                        claimDisclosure(claim)
                    }
                }
            }

            if !verification.conflicts.isEmpty {
                conflictsDisclosure(verification.conflicts)
            }

            if !verification.missing.isEmpty {
                missingDisclosure(verification.missing)
            }

            if let limitations = presentation.visibleLimitations(in: report) {
                limitationsBlock(limitations)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func verdictRow(
        _ verification: VerificationReport,
        metrics: ResearchReportMetrics
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            EditorialTag(
                text: L10n.string(
                    "research.verdict.\(verification.verdict.rawValue)",
                    language: settings.appLanguage
                ),
                fallbackTint: verdictTint(verification.verdict)
            )

            if metrics.claimCount > 0 {
                Text(L10n.string(
                    "research.report.claimsSummary",
                    language: settings.appLanguage,
                    metrics.claimCount,
                    metrics.claimsWithVerifiedEvidenceCount,
                    metrics.claimsNeedingEvidenceCount
                ))
                .font(.system(size: 10.5, weight: .medium, design: isRetro ? .serif : .default))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if verification.verdict == .unverified {
                Image(systemName: "info.circle")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .help("research.report.verdict.unverifiedHelp".localized)
                    .accessibilityLabel("research.report.verdict.unverifiedHelp".localized)
            }

            Spacer(minLength: 0)
        }
    }

    private func claimDisclosure(_ claim: ClaimCheck) -> some View {
        DisclosureGroup(isExpanded: expansionBinding(for: claim)) {
            VStack(alignment: .leading, spacing: 6) {
                if !claim.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(claim.note)
                        .font(presentation.bodyFont(10.5, isRetro: isRetro))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !claim.evidenceIDs.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(claim.evidenceIDs.enumerated()), id: \.offset) { _, id in
                            ResearchEvidenceChip(
                                id: id,
                                evidence: evidenceByID[id],
                                contextID: contextID
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: claimSymbol(claim.status))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(claimTint(claim.status))
                    .accessibilityHidden(true)
                Text(claim.claim)
                    .font(presentation.bodyFont(11.5, weight: .medium, isRetro: isRetro))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Text(claimCountText(claim))
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            // One stop per claim: the claim and how much evidence backs it. The
            // disclosure itself still reports expanded/collapsed.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(claim.claim) · \(claimCountText(claim))")
        }
        .padding(9)
        .background(.quaternary.opacity(0.16))
        .editorialClipShape(cornerRadius: 7)
    }

    private func expansionBinding(for claim: ClaimCheck) -> Binding<Bool> {
        Binding(
            get: { expandedClaims.contains(claim.id) },
            set: { isExpanded in
                if isExpanded {
                    expandedClaims.insert(claim.id)
                } else {
                    expandedClaims.remove(claim.id)
                }
            }
        )
    }

    private func claimCountText(_ claim: ClaimCheck) -> String {
        claim.evidenceIDs.isEmpty
            ? "research.report.claims.noEvidence".localized
            : L10n.string(
                "research.report.claims.count",
                language: settings.appLanguage,
                claim.evidenceIDs.count
            )
    }

    private func conflictsDisclosure(_ conflicts: [String]) -> some View {
        DisclosureGroup(isExpanded: $showsConflicts) {
            bulletList(conflicts, tint: .orange)
                .padding(.top, 6)
        } label: {
            disclosureLabel(
                "research.report.conflicts".localized,
                symbol: "arrow.triangle.branch",
                count: conflicts.count,
                tint: .orange
            )
        }
        .padding(9)
        .background(Color.orange.opacity(0.08))
        .editorialClipShape(cornerRadius: 7)
    }

    private func missingDisclosure(_ missing: [String]) -> some View {
        DisclosureGroup(isExpanded: $showsMissing) {
            bulletList(missing, tint: .secondary)
                .padding(.top, 6)
        } label: {
            disclosureLabel(
                "research.report.missing.title".localized,
                symbol: "questionmark.circle",
                count: missing.count,
                tint: .secondary
            )
        }
        .padding(9)
        .background(.quaternary.opacity(0.14))
        .editorialClipShape(cornerRadius: 7)
    }

    private func disclosureLabel(
        _ title: String,
        symbol: String,
        count: Int,
        tint: Color
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: isRetro ? .serif : .default))
            Spacer(minLength: 6)
            Text("\(count)")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
                .fixedSize()
        }
    }

    private func bulletList(_ items: [String], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, text in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle()
                        .fill(tint)
                        .frame(width: 4, height: 4)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                    Text(text)
                        .font(presentation.bodyFont(10.5, isRetro: isRetro))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func limitationsBlock(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("research.report.limitations".localized.uppercased())
                .font(.system(size: 9, weight: .bold, design: isRetro ? .serif : .default))
                .tracking(isRetro ? 0.6 : 0)
                .foregroundStyle(.tertiary)
            Text(text)
                .font(presentation.bodyFont(10.5, isRetro: isRetro))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func claimSymbol(_ status: EvidenceStance?) -> String {
        switch status {
        case .supports: return "checkmark.circle.fill"
        case .refutes: return "xmark.octagon.fill"
        case .unclear, nil: return "questionmark.circle"
        }
    }

    private func claimTint(_ status: EvidenceStance?) -> Color {
        switch status {
        case .supports: return .green
        case .refutes: return .red
        case .unclear: return .orange
        case nil: return .secondary
        }
    }

    private func verdictTint(_ verdict: VerificationReport.Verdict) -> Color {
        switch verdict {
        case .confirmed, .mostlyConfirmed: return .green
        case .mixed: return .orange
        case .unverified: return .secondary
        case .refuted: return .red
        }
    }
}

// MARK: - Sources

/// Chapter 04 is an index, not a wall of cards: collapsed by default, grouped
/// by domain in the metrics' own order, and every row opens its own source.
struct ResearchReportSourceSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.researchReportPresentation) private var presentation

    let report: BurstResearch
    let onOpenURL: (String, String) -> Void
    var supplementaryLinks: [SupplementaryReportLink] = []
    var headingFocus: AccessibilityFocusState<ResearchReportSection?>.Binding? = nil

    @State private var isExpanded = false
    @State private var expandedSources: Set<String> = []

    private var isRetro: Bool { settings.appTheme == .retroEditorial }
    private var groups: [ResearchSourceGroup] {
        ResearchSourceGrouping.groups(for: report.evidence)
    }

    var body: some View {
        let metrics = ResearchReportMetrics(report: report)
        return VStack(alignment: .leading, spacing: 10) {
            ResearchReaderHeading(section: .sources, symbol: "quote.bubble", count: "\(metrics.evidenceCount)", focus: headingFocus)
            if !report.evidence.isEmpty || !presentation.showsSupplementarySources {
                summaryButton(metrics: metrics)
                if isExpanded { sourceIndex }
            }
            ForEach(supplementaryLinks) { link in
                VStack(alignment: .leading, spacing: 3) {
                    Button(link.host) { onOpenURL(link.rawURL, link.host) }
                        .buttonStyle(.link)
                        .font(presentation.bodyFont(12, isRetro: isRetro))
                        .help(link.rawURL)
                        .accessibilityLabel("\(link.rawURL) · \(link.label(language: settings.appLanguage))")
                    Text(link.rawURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityHidden(true)
                    Text(link.label(language: settings.appLanguage))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .onChange(of: WorkspaceReportDigest.make(report)) {
            isExpanded = false
            expandedSources = []
        }
        .accessibilityElement(children: .contain)
    }

    private func summaryButton(metrics: ResearchReportMetrics) -> some View {
        let summary = L10n.string(
            "research.report.sources.summary",
            language: settings.appLanguage,
            metrics.evidenceCount,
            metrics.domainCount,
            metrics.verifiedQuoteCount
        )
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
                Text(summary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(EditorialActionButtonStyle(tone: .secondary, compact: true))
        .accessibilityLabel(summary)
        .accessibilityValue(
            isExpanded
                ? "research.report.sources.expand".localized
                : "research.report.sources.collapse".localized
        )
    }

    /// Evidence without a domain cannot form a group, so it is listed flat
    /// instead of disappearing behind an empty index.
    @ViewBuilder
    private var sourceIndex: some View {
        if groups.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(report.evidence) { item in
                    sourceRow(item)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(group.domain)
                                .font(.system(size: 10, weight: .semibold, design: isRetro ? .serif : .default))
                            Text("\(group.items.count)")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(group.items) { item in
                                sourceRow(item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func sourceRow(_ item: EvidenceItem) -> some View {
        ResearchSourceRow(
            item: item,
            isExpanded: sourceBinding(item.id),
            onOpenURL: onOpenURL
        )
    }

    private func sourceBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { expandedSources.contains(id) },
            set: { isExpanded in
                if isExpanded {
                    expandedSources.insert(id)
                } else {
                    expandedSources.remove(id)
                }
            }
        )
    }
}

/// One source in the index. The label stays a plain row so the whole width
/// toggles; the open action lives in the content, never inside the label.
///
/// The display rules here are shared with `ResearchSourceRail`: a title
/// fallback, the row background and the VoiceOver description live in one
/// place so the two indexes cannot drift apart.
struct ResearchSourceRow: View {
    @Environment(AppSettings.self) private var settings

    let item: EvidenceItem
    @Binding var isExpanded: Bool
    let onOpenURL: (String, String) -> Void

    private var isRetro: Bool { settings.appTheme == .retroEditorial }
    private var displayTitle: String { Self.displayTitle(for: item) }

    /// Row background strength. The rail draws the same source, so it uses the
    /// same tone instead of inventing its own.
    static let backgroundOpacity: Double = 0.16

    /// A blank title would render an empty row; the domain is the honest
    /// fallback in both indexes.
    static func displayTitle(for item: EvidenceItem) -> String {
        item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? item.domain
            : item.title
    }

    /// `domain · stance · T2`, with the domain dropped when it is blank so the
    /// line cannot start with a dangling separator.
    static func metaText(for item: EvidenceItem, language: AppLanguage) -> String {
        var parts: [String] = []
        if !item.domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(item.domain)
        }
        parts.append(L10n.string(
            "research.stance.\(item.stance.rawValue)",
            language: language
        ))
        parts.append("T\(item.tier.rawValue)")
        return parts.joined(separator: " · ")
    }

    static func verificationStateText(for item: EvidenceItem, language: AppLanguage) -> String {
        L10n.string(
            item.quoteVerified
                ? "workspace.evidence.verified"
                : "workspace.evidence.unverified",
            language: language
        )
    }

    /// What VoiceOver reads for one source: the chip key, the title, the domain
    /// line and whether the quote was verified. The key is part of the label
    /// because two rows on one domain would otherwise sound identical.
    static func accessibilityDescription(
        for item: EvidenceItem,
        language: AppLanguage
    ) -> String {
        [
            item.id,
            displayTitle(for: item),
            metaText(for: item, language: language),
            verificationStateText(for: item, language: language),
        ].joined(separator: " · ")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                if !item.quote.isEmpty {
                    Text("“\(item.quote)”")
                        .font(.system(size: 10.5, design: isRetro ? .serif : .default))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                Text(Self.metaText(for: item, language: settings.appLanguage))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer(minLength: 0)
                    Button("research.report.source.open".localized) {
                        onOpenURL(item.url, displayTitle)
                    }
                    .buttonStyle(EditorialActionButtonStyle(tone: .secondary, compact: true))
                    .accessibilityLabel(L10n.string(
                        "workspace.evidence.openLabel",
                        language: settings.appLanguage,
                        item.domain
                    ))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.id)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(displayTitle)
                    .font(.system(size: 11.5, weight: .medium, design: isRetro ? .serif : .default))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                WorkspaceVerificationBadge(
                    verification: item.quoteVerified ? .verifiedQuote : .unverifiedQuote
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityDescription(
                for: item,
                language: settings.appLanguage
            ))
        }
        .padding(9)
        .background(.quaternary.opacity(Self.backgroundOpacity))
        .editorialClipShape(cornerRadius: 7)
    }
}
