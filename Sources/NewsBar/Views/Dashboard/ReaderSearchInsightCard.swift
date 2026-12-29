import SwiftUI

/// The single independent AI summary card in reader search.
///
/// It renders verified points as verbatim text on one low-chroma solid
/// surface. It never fakes typing, never shows model drafts, and never enables
/// source disclosure before a complete verified answer exists. The old call
/// site keeps working because the new parameters have defaults.
struct ReaderSearchInsightCard: View {
    struct CitationTarget: Hashable, TextAttribute, Sendable {
        let pointID: Int
        let sourceIndex: Int

        var scrollID: String { "reader.citation.\(pointID).\(sourceIndex)" }
        var link: URL? { URL(string: "newsbar-citation://point/\(pointID)/\(sourceIndex)") }
        var label: AttributedString {
            var label = AttributedString("[\(sourceIndex)]")
            label.link = link
            return label
        }

        enum Command: Equatable {
            case select(CitationTarget)
            case activate(CitationTarget)
        }

        func command(for key: KeyEquivalent, in markers: [Self]) -> Command? {
            guard let index = markers.firstIndex(of: self) else { return nil }
            switch key {
            case .return, .space: return .activate(self)
            case .leftArrow: return .select(markers[(index + markers.count - 1) % markers.count])
            case .rightArrow: return .select(markers[(index + 1) % markers.count])
            default: return nil
            }
        }

        static func markers(for pointID: Int, citations: ReaderSearchCitations) -> [Self] {
            guard citations.sourceCount > 1 else { return [] }
            var seen: Set<Int> = []
            return citations.entries(for: pointID).compactMap { entry in
                guard seen.insert(entry.sourceIndex).inserted else { return nil }
                return Self(pointID: pointID, sourceIndex: entry.sourceIndex)
            }
        }
    }

    /// What the card is allowed to show right now. `complete` is the finished
    /// answer; `progress` is a real delivery stage; `verifiedPrefix` contains
    /// only already-verified complete sentences, never model tokens.
    enum Delivery {
        case complete
        case progress(ReaderSearchDelivery.Stage)
        case verifiedPrefix([ReaderAutoSearchSummary.Point])
    }

    let points: [ReaderAutoSearchSummary.Point]
    let sources: [AISearchSource]
    let language: AppLanguage
    let expanded: Bool
    let onToggleQuotes: () -> Void
    let onOpenSource: (URL) -> Void
    let returnToSummaryRequest: Int
    let delivery: Delivery
    let limitationText: String?
    let navigation: ReaderCitationNavigation?
    let onCitation: (CitationTarget) -> Void

    private enum CitationFocus: Hashable {
        case sentence(Int)
        case back
    }
    private struct SentenceLayout: Equatable, Sendable {
        let y: CGFloat
        let returning: ReaderCitationNavigation.Request?
    }
    @FocusState private var citationFocus: CitationFocus?
    @State private var keyboardMarker: CitationTarget?

    @Environment(\.newsBarTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @FocusState private var sourceDisclosureFocused: Bool

    @ScaledMetric(relativeTo: .subheadline) private var labelFontSize: CGFloat = ReaderSearchMetrics.labelFontSize
    @ScaledMetric(relativeTo: .footnote) private var metaFontSize: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var answerFontSize: CGFloat = ReaderSearchMetrics.answerFontSize
    @ScaledMetric(relativeTo: .callout) private var progressFontSize: CGFloat = 13
    @ScaledMetric(relativeTo: .footnote) private var quoteFontSize: CGFloat = ReaderSearchMetrics.quoteFontSize
    @ScaledMetric(relativeTo: .body) private var answerLineSpacing: CGFloat = 5
    @ScaledMetric(relativeTo: .footnote) private var quoteLineSpacing: CGFloat = 4
    @ScaledMetric(relativeTo: .callout) private var progressLineSpacing: CGFloat = 3

    init(
        points: [ReaderAutoSearchSummary.Point],
        sources: [AISearchSource],
        language: AppLanguage,
        expanded: Bool,
        onToggleQuotes: @escaping () -> Void,
        onOpenSource: @escaping (URL) -> Void,
        returnToSummaryRequest: Int = 0,
        delivery: Delivery = .complete,
        limitationText: String? = nil,
        navigation: ReaderCitationNavigation? = nil,
        onCitation: @escaping (CitationTarget) -> Void = { _ in }
    ) {
        self.points = points
        self.sources = sources
        self.language = language
        self.expanded = expanded
        self.onToggleQuotes = onToggleQuotes
        self.onOpenSource = onOpenSource
        self.returnToSummaryRequest = returnToSummaryRequest
        self.delivery = delivery
        self.limitationText = limitationText
        self.navigation = navigation
        self.onCitation = onCitation
    }

    private var isRetro: Bool { theme == .retroEditorial }
    private var isIncreasedContrast: Bool { colorSchemeContrast == .increased }
    private var fontDesign: Font.Design { isRetro ? .serif : .default }

    private var shape: EditorialSurfaceShape {
        EditorialSurfaceShape(
            cornerRadius: ReaderSearchMetrics.cardCornerRadius,
            isRetro: isRetro
        )
    }

    private var cardFill: Color {
        ReaderSearchCardPalette.fill(isRetro: isRetro, colorScheme: colorScheme)
    }

    private var inkColor: Color {
        ReaderSearchCardPalette.ink(isRetro: isRetro)
    }

    private var accentColor: Color {
        ReaderSearchCardPalette.accent(
            isRetro: isRetro,
            colorScheme: colorScheme,
            increasedContrast: isIncreasedContrast
        )
    }

    private var mutedColor: Color {
        ReaderSearchCardPalette.muted(isRetro: isRetro)
    }

    private var ruleColor: Color {
        ReaderSearchCardPalette.rule(isRetro: isRetro, colorScheme: colorScheme)
    }

    var body: some View {
        let citations = ReaderSearchCitations.make(points: points, sources: sources)
        cardContent(citations: citations)
            .coordinateSpace(name: "reader.citation.card")
            .padding(.horizontal, ReaderSearchMetrics.cardHorizontalPadding)
            .padding(.top, ReaderSearchMetrics.cardTopPadding)
            .padding(.bottom, ReaderSearchMetrics.cardBottomPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardFill, in: shape)
            .overlay {
                if isIncreasedContrast {
                    shape.strokeBorder(
                        isRetro
                            ? RetroEditorialTokens.ink
                            : Color(nsColor: .labelColor).opacity(0.55),
                        lineWidth: 1
                    )
                } else if isRetro {
                    shape.strokeBorder(RetroEditorialTokens.rule.opacity(0.22), lineWidth: 1)
                }
            }
            .padding(.top, ReaderSearchMetrics.cardTopMargin)
            .padding(.bottom, ReaderSearchMetrics.cardBottomMargin)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.string("reader.quickSearch.auto.summary.title", language: language))
            .onChange(of: navigation?.focus) { _, request in
                guard let request, request == navigation?.focus else { return }
                switch request.destination {
                case .quote:
                    citationFocus = .back
                case .marker(let target):
                    keyboardMarker = target
                    citationFocus = .sentence(target.pointID)
                }
            }
            .onChange(of: returnToSummaryRequest) { _, _ in
                guard canFocusSourceDisclosure(citations) else { return }
                sourceDisclosureFocused = true
            }
    }

    /// Only a contiguous leading run of points with valid citation pairs may
    /// be shown. An unpaired first point cannot be skipped to publish a later
    /// paired sentence as if it were a verified prefix.
    static func citationPairedPrefix(
        _ points: [ReaderAutoSearchSummary.Point],
        sources: [AISearchSource]
    ) -> [ReaderAutoSearchSummary.Point] {
        let citations = ReaderSearchCitations.make(points: points, sources: sources)
        var result: [ReaderAutoSearchSummary.Point] = []
        for point in points {
            guard !citations.entries(for: point.id).isEmpty else { break }
            result.append(point)
        }
        return result
    }

    /// Static, localized screen-reader name for a citation that has no
    /// navigable URL. It names the source without claiming it can be opened.
    static func sourceAccessibilityLabel(
        index: Int,
        title: String,
        language: AppLanguage
    ) -> String {
        L10n.string(
            "reader.quickSearch.auto.summary.sourceNoLinkA11y",
            language: language,
            index,
            title
        )
    }

    @ViewBuilder
    private func cardContent(citations: ReaderSearchCitations) -> some View {
        switch delivery {
        case .complete:
            let paired = Self.citationPairedPrefix(points, sources: sources)
            if citations.isEmpty || paired.isEmpty {
                fallbackContent()
            } else {
                completedContent(citations, points: paired)
            }
        case .progress(let stage):
            progressContent(stage)
        case .verifiedPrefix(let prefixPoints):
            let paired = Self.citationPairedPrefix(prefixPoints, sources: sources)
            if paired.isEmpty {
                progressContent(.generating)
            } else {
                prefixContent(paired)
            }
        }
    }

    private func canFocusSourceDisclosure(_ citations: ReaderSearchCitations) -> Bool {
        guard case .complete = delivery else { return false }
        return !citations.isEmpty && citations.sourceCount > 0
    }

    @discardableResult
    func activateCitation(_ url: URL, in pointID: Int) -> Bool {
        guard case .complete = delivery, navigation != nil else { return false }
        let paired = Self.citationPairedPrefix(points, sources: sources)
        guard (expanded ? paired[...] : paired.prefix(2)).contains(where: { $0.id == pointID }) else {
            return false
        }
        let citations = ReaderSearchCitations.make(points: points, sources: sources)
        let markers = CitationTarget.markers(for: pointID, citations: citations)
        guard let target = markers.first(where: { $0.link == url }) else { return false }
        onCitation(target)
        return true
    }

    // MARK: - Header

    private func header(
        citations: ReaderSearchCitations?,
        inProgress: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: labelFontSize, weight: .semibold))
                .foregroundStyle(accentColor)
                .accessibilityHidden(true)
            Text(verbatim: L10n.string(
                "reader.quickSearch.auto.summary.title",
                language: language
            ))
            .font(.system(size: labelFontSize, weight: .semibold))
            .foregroundStyle(accentColor)
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
            Spacer(minLength: 4)
            if inProgress {
                Text(verbatim: L10n.string(
                    "reader.quickSearch.auto.summary.inProgress",
                    language: language
                ))
                .font(.system(size: metaFontSize, weight: .regular))
                .foregroundStyle(mutedColor)
                .lineLimit(1)
            } else if let citations, !citations.isEmpty {
                sourceDisclosure(citations)
            }
        }
        .frame(minHeight: ReaderSearchMetrics.cardHeaderMinHeight)
    }

    private func sourceDisclosure(_ citations: ReaderSearchCitations) -> some View {
        let count = citations.sourceCount
        let text: String = count == 1
            ? L10n.string("reader.quickSearch.auto.summary.sourceCountOne", language: language)
            : L10n.string(
                "reader.quickSearch.auto.summary.sourceCountOther",
                language: language,
                count
            )
        return Button(action: onToggleQuotes) {
            HStack(spacing: 4) {
                Text(verbatim: text)
                    .font(.system(size: metaFontSize, weight: .regular))
                    .lineLimit(1)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(mutedColor)
            .padding(.leading, 4)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($sourceDisclosureFocused)
        .accessibilityLabel(sourceCountAccessibilityLabel(count))
        .accessibilityValue(L10n.string(
            expanded
                ? "reader.quickSearch.auto.summary.sourcesExpanded"
                : "reader.quickSearch.auto.summary.sourcesCollapsed",
            language: language
        ))
        .accessibilityAddTraits(.isButton)
    }

    private func sourceCountAccessibilityLabel(_ count: Int) -> String {
        if count == 1 {
            return L10n.string("reader.quickSearch.auto.summary.sourcesA11yOne", language: language)
        }
        return L10n.string(
            "reader.quickSearch.auto.summary.sourcesA11yOther",
            language: language,
            count
        )
    }

    // MARK: - Complete answer

    private func completedContent(
        _ citations: ReaderSearchCitations,
        points pairedPoints: [ReaderAutoSearchSummary.Point]
    ) -> some View {
        let displayed: [ReaderAutoSearchSummary.Point] = expanded
            ? pairedPoints
            : Array(pairedPoints.prefix(2))
        return VStack(alignment: .leading, spacing: ReaderSearchMetrics.cardHeaderBodySpacing) {
            header(citations: citations, inProgress: false)
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(displayed) { point in
                        VStack(alignment: .leading, spacing: 6) {
                            answerText(point, citations: citations)
                            let paired = citations.entries(for: point.id)
                            if !paired.isEmpty {
                                quoteList(paired, citations: citations)
                            }
                        }
                    }
                }
                .padding(.top, ReaderSearchMetrics.cardHeaderBodySpacing)
                .accessibilityElement(children: .contain)
            } else if !displayed.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(displayed) { point in
                        answerText(point, citations: citations)
                    }
                }
                .padding(.top, ReaderSearchMetrics.cardHeaderBodySpacing)
            }
            if let limitationText, !limitationText.isEmpty {
                Text(verbatim: limitationText)
                    .font(.system(size: progressFontSize, weight: .regular, design: fontDesign))
                    .foregroundStyle(mutedColor)
                    .lineSpacing(progressLineSpacing)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        }
    }

    private func fallbackContent() -> some View {
        VStack(alignment: .leading, spacing: ReaderSearchMetrics.cardHeaderBodySpacing) {
            header(citations: nil, inProgress: false)
            Text(verbatim: L10n.string(
                "reader.quickSearch.auto.feedback.verificationFailed",
                language: language
            ))
            .font(.system(size: progressFontSize, weight: .regular, design: fontDesign))
            .foregroundStyle(mutedColor)
            .lineSpacing(progressLineSpacing)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, ReaderSearchMetrics.cardHeaderBodySpacing)
        }
    }

    @ViewBuilder private func answerText(
        _ point: ReaderAutoSearchSummary.Point,
        citations: ReaderSearchCitations
    ) -> some View {
        let markers = CitationTarget.markers(for: point.id, citations: citations)
        let active = markers.first { $0 == keyboardMarker } ?? markers.first
        let focused = citationFocus == .sentence(point.id)
        let sentence = pointText(point, markers: markers, selected: focused ? active : nil)
            .font(.system(size: answerFontSize, weight: .regular, design: fontDesign))
            .lineSpacing(answerLineSpacing)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        if let active, let navigation {
            let pending = navigation.pending
            sentence
                .environment(\.openURL, OpenURLAction { url in
                    activateCitation(url, in: point.id) ? .handled : .discarded
                })
                .focusable()
                .focused($citationFocus, equals: .sentence(point.id))
                .onKeyPress(keys: [.leftArrow, .rightArrow, .return, .space]) { key in
                    guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                        return .ignored
                    }
                    switch active.command(for: key.key, in: markers) {
                    case .activate(let target): onCitation(target)
                    case .select(let target): keyboardMarker = target
                    case nil: return .ignored
                    }
                    return .handled
                }
                .accessibilityActions {
                    ForEach(markers, id: \.self) { marker in
                        Button(citationLabel(marker)) { onCitation(marker) }
                    }
                }
                .accessibilityValue(focused ? citationLabel(active) : "")
                .help(L10n.string("reader.quickSearch.auto.summary.citationHelp", language: language))
                .onGeometryChange(for: SentenceLayout?.self) { geometry in
                    guard geometry.size.height > 0 else { return nil }
                    let y = geometry.frame(in: .named("reader.citation.card")).minY
                    if case .marker(let target) = pending?.destination, target.pointID == point.id {
                        return SentenceLayout(y: y, returning: pending)
                    }
                    return SentenceLayout(y: y, returning: nil)
                } action: { layout in
                    guard let layout else { return }
                    navigation.recordSentence(point.id, y: layout.y)
                    if let ready = layout.returning { navigation.laidOut(ready) }
                }
        } else {
            sentence
        }
    }

    private func citationLabel(_ target: CitationTarget) -> String {
        L10n.string("reader.quickSearch.auto.summary.showQuote", language: language, target.sourceIndex)
    }

    private func pointText(
        _ point: ReaderAutoSearchSummary.Point,
        markers: [CitationTarget],
        selected: CitationTarget?
    ) -> Text {
        var text = Text(verbatim: point.text + (markers.isEmpty ? "" : " ")).foregroundStyle(inkColor)
        for marker in markers {
            var label = marker.label
            if navigation == nil { label.link = nil }
            let suffix = Text(label)
                .customAttribute(marker)
                .foregroundStyle(accentColor)
                .fontWeight(.semibold)
                .underline(navigation != nil, pattern: selected == marker ? .solid : .dot)
            text = Text("\(text)\(suffix)")
        }
        return text
    }

    // MARK: - Quotes and sources

    private func quoteList(
        _ quotes: [ReaderSearchCitation],
        citations: ReaderSearchCitations
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(quotes) { item in
                let first = quotes.first { $0.sourceIndex == item.sourceIndex }
                let anchor = CitationTarget(pointID: item.pointID, sourceIndex: item.sourceIndex)
                let highlighted = first?.id == item.id && navigation?.selected == anchor
                let pending = highlighted ? navigation?.pending : nil
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: item.quote)
                            .font(.system(size: quoteFontSize, weight: .regular, design: fontDesign))
                            .foregroundStyle(inkColor)
                            .lineSpacing(quoteLineSpacing)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if highlighted {
                            Button {
                                navigation?.returnToMarker()
                            } label: {
                                Label(L10n.string("reader.quickSearch.auto.summary.backToSentence", language: language),
                                      systemImage: "arrow.uturn.backward")
                                    .font(.system(size: metaFontSize, weight: .medium))
                                    .fixedSize()
                                    .frame(minHeight: 24)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(accentColor)
                            .focusable()
                            .focused($citationFocus, equals: .back)
                        }
                    }
                    sourceRow(item, multipleSources: citations.sourceCount > 1)
                }
                .padding(.leading, ReaderSearchMetrics.quoteIndent)
                .padding(.top, highlighted ? 8 : 0) // Clear the results viewport's 7 pt fade.
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(highlighted ? accentColor : ruleColor)
                        .frame(width: highlighted ? 4 : ReaderSearchMetrics.quoteRuleWidth)
                        .allowsHitTesting(false)
                }
                .onGeometryChange(for: ReaderCitationNavigation.Request?.self) { geometry in
                    guard case .quote = pending?.destination, geometry.size.height > 0 else { return nil }
                    return pending
                } action: { ready in
                    if let ready { navigation?.laidOut(ready) }
                }
                .id(citations.sourceCount > 1 && first?.id == item.id ? anchor.scrollID : item.id)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func sourceRow(
        _ item: ReaderSearchCitation,
        multipleSources: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let url = item.sourceURL {
                Button {
                    onOpenSource(url)
                } label: {
                    sourceLabel(item, multipleSources: multipleSources, isLink: true)
                }
                .buttonStyle(.plain)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
                .accessibilityLabel(L10n.string(
                    "reader.quickSearch.auto.summary.source",
                    language: language,
                    item.sourceIndex,
                    displayTitle(item)
                ))
            } else {
                sourceLabel(item, multipleSources: multipleSources, isLink: false)
                    .frame(minHeight: 28, alignment: .leading)
                    .accessibilityLabel(Self.sourceAccessibilityLabel(
                        index: item.sourceIndex,
                        title: displayTitle(item),
                        language: language
                    ))
            }
            if let date = item.sourcePublishedAt {
                Text(verbatim: publishedDateLabel(date))
                    .font(.system(size: metaFontSize, weight: .regular))
                    .foregroundStyle(mutedColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sourceLabel(
        _ item: ReaderSearchCitation,
        multipleSources: Bool,
        isLink: Bool
    ) -> some View {
        let title = displayTitle(item)
        let text: String
        if isLink {
            let open = L10n.string(
                "reader.quickSearch.auto.summary.openSource",
                language: language,
                title
            )
            text = multipleSources ? "[\(item.sourceIndex)] \(open)" : open
        } else {
            text = multipleSources ? "[\(item.sourceIndex)] \(title)" : title
        }
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(verbatim: text)
                .font(.system(size: metaFontSize, weight: .medium))
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .help(title)
            if isLink {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .bold))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(isLink ? accentColor : mutedColor)
        .contentShape(Rectangle())
    }

    private func displayTitle(_ item: ReaderSearchCitation) -> String {
        let trimmed = item.sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return L10n.string(
            "reader.quickSearch.auto.summary.unnamedSource",
            language: language,
            item.sourceIndex
        )
    }

    private func publishedDateLabel(_ date: Date) -> String {
        let formatted = date.formatted(date: .abbreviated, time: .omitted)
        return L10n.string(
            "reader.quickSearch.date.published",
            language: language,
            formatted
        )
    }

    // MARK: - Progress and verified prefix

    private func progressContent(_ stage: ReaderSearchDelivery.Stage) -> some View {
        let text: String
        switch stage {
        case .checking:
            text = L10n.string(
                "reader.quickSearch.auto.progress.checking",
                language: language
            )
        case .supplementing:
            text = L10n.string(
                "reader.quickSearch.auto.progress.supplement",
                language: language
            )
        case .generating:
            text = L10n.string(
                "reader.quickSearch.auto.summarizing",
                language: language
            )
        case .verifying:
            text = L10n.string(
                "reader.quickSearch.auto.progress.verify",
                language: language
            )
        }
        return VStack(alignment: .leading, spacing: ReaderSearchMetrics.cardHeaderBodySpacing) {
            header(citations: nil, inProgress: false)
            Text(verbatim: text)
                .font(.system(size: progressFontSize, weight: .regular, design: fontDesign))
                .foregroundStyle(mutedColor)
                .lineSpacing(progressLineSpacing)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, ReaderSearchMetrics.cardHeaderBodySpacing)
        }
    }

    private func prefixContent(
        _ prefixPoints: [ReaderAutoSearchSummary.Point]
    ) -> some View {
        VStack(alignment: .leading, spacing: ReaderSearchMetrics.cardHeaderBodySpacing) {
            header(citations: nil, inProgress: true)
            Text(verbatim: joinedPrefix(prefixPoints))
                .font(.system(size: answerFontSize, weight: .regular, design: fontDesign))
                .foregroundStyle(inkColor)
                .lineSpacing(answerLineSpacing)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, ReaderSearchMetrics.cardHeaderBodySpacing)
        }
    }

    private func joinedPrefix(_ prefixPoints: [ReaderAutoSearchSummary.Point]) -> String {
        var result = ""
        for point in prefixPoints {
            let text = point.text
            guard !text.isEmpty else { continue }
            if let last = result.last, let first = text.first,
               Self.needsSeparator(after: last, before: first) {
                result.append(" ")
            }
            result.append(text)
        }
        return result
    }

    private static func needsSeparator(after previous: Character, before next: Character) -> Bool {
        if previous.isWhitespace || next.isWhitespace { return false }
        let cjkClosing: Set<Character> = [
            "。", "！", "？", "；", "：", "，", "、",
            "”", "’", "）", "】", "》", "」", "』",
        ]
        if cjkClosing.contains(previous) { return false }
        let value = next.unicodeScalars.first?.value ?? 0
        if (0x4E00...0x9FFF).contains(value) { return false }
        return true
    }
}
