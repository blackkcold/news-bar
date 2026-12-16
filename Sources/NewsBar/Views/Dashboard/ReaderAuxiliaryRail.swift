import SwiftUI

/// One floating rail on the reader's trailing edge. Search and overview share
/// the same column; when the window is wide enough the reader reserves that
/// column so the article keeps a full reading width, and a narrow window shows
/// the same rail as a temporary panel. The rail owns the close control; the
/// search tab owns its layered Escape.
struct ReaderAuxiliaryRail: View {
    @Bindable var auxiliary: ReaderAuxiliaryModel
    @Bindable var searchModel: AISearchPanelModel
    let quickSearchModel: QuickSearchModel
    let autoSearchModel: ReaderAutoSearchSessionModel
    let archiveController: AISearchArchiveController
    let activeNewsItems: [NewsItem]
    let readingHistory: [ReaderHistoryEntry]
    let pageContext: PageSummaryPanelContext
    let language: AppLanguage
    let isActiveTab: Bool
    let onOpenResult: (URL) -> Void
    let onOpenSource: (URL) -> Void
    let onConfigureAI: () -> Void
    var onOpenAISettingsPage: ((AITab.Page) -> Void)? = nil
    var onOpenWorkspaceResult: (WorkspaceSearchResult) -> Void = { _ in }
    let onClose: () -> Void
    let onOpenCitation: (PageSummaryCitation) -> Void
    let onSwitchToReaderMode: () -> Void
    /// The reader chooses a docked rail when the window is wide enough for the
    /// article to keep a comfortable column. Narrow windows keep the same rail
    /// as a clearly temporary trailing panel instead of permanently covering
    /// the text.
    var width: CGFloat = 360
    var isDocked = false

    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.newsBarTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @FocusState private var overviewFocused: Bool
    /// Raised by the header's More menu. The search surface owns the archive
    /// state, so the rail only asks it to open rather than duplicating it.
    @State private var archiveRequest = 0
    /// Transient return-to-summary affordance. It is not owned by the session:
    /// switching tab, closing, changing the query or stopping hides it.
    @State private var summaryReady = false
    @State private var returnToSummaryRequest = 0
    /// The child reports whether it is on its normal search page. Archive
    /// replay/browser, the AI layer and legacy surfaces keep the old chrome.
    @State private var isPlainSearchPage = !QuickSearchRouting.usesLegacySurfaces

    private static let legacyHeaderHeight: CGFloat = 44

    private var isRetro: Bool { theme == .retroEditorial }
    private var increasedContrast: Bool { colorSchemeContrast == .increased }

    /// Modern/paper normal search uses the 96pt single-material chrome. The
    /// overview, archive replay/browser, AI layer and legacy surfaces keep the
    /// historical header and panel surface.
    private var usesSearchChrome: Bool {
        auxiliary.tab == .search
            && isPlainSearchPage
            && !QuickSearchRouting.usesLegacySurfaces
    }

    var body: some View {
        GeometryReader { proxy in
            let searchChrome = usesSearchChrome
            let surface = ReaderSearchSurface.resolve(
                retro: isRetro,
                reduceTransparency: reduceTransparency,
                increasedContrast: increasedContrast,
                glassAvailable: ReaderSearchSurface.systemGlassAvailable
            )
            let corner: CGFloat = searchChrome ? (isRetro ? 0 : 20) : (isRetro ? 0 : 12)
            let shellShape = EditorialSurfaceShape(cornerRadius: corner, isRetro: isRetro)
            let topShape = ReaderSearchTopShape(cornerRadius: isRetro ? 0 : 20, isRetro: isRetro)
            let baseFill: Color = isRetro
                ? (searchChrome ? RetroEditorialTokens.paper : RetroEditorialTokens.raisedPaper)
                : Color(nsColor: .textBackgroundColor)
            let available = searchChrome
                ? max(160, proxy.size.height - ReaderSearchMetrics.headerHeight)
                : max(240, proxy.size.height - Self.legacyHeaderHeight - 25)

            VStack(spacing: 0) {
                if searchChrome {
                    searchTopRow
                } else {
                    VStack(spacing: 0) {
                        legacyHeader
                        Divider()
                    }
                }

                // The search surface stays at this exact structural position
                // across normal search, archive replay/browser, the AI layer
                // and legacy surfaces, so its native field and view state are
                // never rebuilt when the rail chrome switches.
                ZStack {
                    searchPane(availableHeight: available, customChrome: searchChrome)
                        .opacity(auxiliary.tab == .search ? 1 : 0)
                        .allowsHitTesting(auxiliary.tab == .search)
                        .accessibilityHidden(auxiliary.tab != .search)
                    overviewPane
                        .opacity(auxiliary.tab == .overview ? 1 : 0)
                        .allowsHitTesting(auxiliary.tab == .overview)
                        .accessibilityHidden(auxiliary.tab != .overview)
                }
                .padding(.horizontal, searchChrome ? ReaderSearchMetrics.horizontalInset : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(
                    reduceMotion ? DashboardMotion.reduced : .easeInOut(duration: 0.12),
                    value: auxiliary.tab
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                ZStack(alignment: .top) {
                    railBaseBackground(
                        searchChrome: searchChrome,
                        shape: shellShape,
                        baseFill: baseFill
                    )
                    if searchChrome {
                        ReaderSearchTopBackground(
                            surface: surface,
                            shape: topShape,
                            increasedContrast: increasedContrast
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: ReaderSearchMetrics.headerHeight)
                        .frame(maxHeight: .infinity, alignment: .top)
                    }
                }
            }
            .clipShape(shellShape)
            .overlay {
                railBorder(
                    searchChrome: searchChrome,
                    surface: surface,
                    shape: shellShape
                )
                .allowsHitTesting(false)
            }
            .shadow(
                color: isRetro ? .clear : .black.opacity(0.16),
                radius: isRetro ? 0 : (isDocked ? 10 : 18),
                x: isRetro ? 0 : (isDocked ? -3 : -6),
                y: 0
            )
            .background {
                if isRetro {
                    Rectangle()
                        .fill(RetroEditorialTokens.ink.opacity(0.7))
                        .offset(x: 3, y: 3)
                }
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(escapeButton)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("reader.auxiliary.label", language: language))
        .accessibilityValue(L10n.string(
            isDocked ? "reader.auxiliary.docked" : "reader.auxiliary.overlay",
            language: language
        ))
        .onChange(of: auxiliary.tab) { _, tab in
            if tab != .search {
                summaryReady = false
            }
        }
        .onChange(of: isActiveTab) { _, active in
            if !active { summaryReady = false }
        }
    }

    @ViewBuilder
    private func railBaseBackground<S: InsettableShape>(
        searchChrome: Bool,
        shape: S,
        baseFill: Color
    ) -> some View {
        if searchChrome {
            if isRetro {
                Rectangle().fill(baseFill)
            } else {
                shape.fill(baseFill)
            }
        } else if isRetro {
            Rectangle().fill(baseFill)
        } else {
            shape.fill(.regularMaterial)
        }
    }

    @ViewBuilder
    private func railBorder<S: InsettableShape>(
        searchChrome: Bool,
        surface: ReaderSearchSurface,
        shape: S
    ) -> some View {
        if isRetro {
            shape.strokeBorder(RetroEditorialTokens.ink, lineWidth: 1.2)
        } else if searchChrome {
            if surface == .opaque || increasedContrast {
                shape.strokeBorder(
                    increasedContrast
                        ? Color(nsColor: .labelColor).opacity(0.55)
                        : Color(nsColor: .separatorColor).opacity(0.55),
                    lineWidth: 1
                )
            }
        } else {
            shape.strokeBorder(.quaternary, lineWidth: 1)
        }
    }

    // MARK: - Normal search top row (8 + 32 + 8 = 48pt)

    private var searchTopRow: some View {
        HStack(spacing: 8) {
            Picker(
                L10n.string("reader.auxiliary.label", language: language),
                selection: Binding(
                    get: { auxiliary.tab ?? .search },
                    set: { auxiliary.open($0) }
                )
            ) {
                Text(L10n.string("reader.auxiliary.search", language: language))
                    .tag(ReaderAuxiliaryTab.search)
                Text(L10n.string("reader.auxiliary.overview", language: language))
                    .tag(ReaderAuxiliaryTab.overview)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 150)

            Spacer(minLength: 0)

            if summaryReady {
                summaryReadyButton
            }

            moreMenuButton
            closeButton
        }
        .frame(height: ReaderSearchMetrics.segmentRowHeight)
        .padding(.top, ReaderSearchMetrics.topInset)
        .padding(.bottom, ReaderSearchMetrics.rowSpacing)
        .padding(.horizontal, ReaderSearchMetrics.horizontalInset)
    }

    private var summaryReadyButton: some View {
        Button {
            returnToSummary()
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(
                            width: ReaderSearchMetrics.topControlHitSize,
                            height: ReaderSearchMetrics.topControlHitSize
                        )
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(ReaderSearchFeedbackCopy.returnToSummaryShort(language))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 46, minHeight: ReaderSearchMetrics.topControlHitSize)
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(
                                width: ReaderSearchMetrics.topControlHitSize,
                                height: ReaderSearchMetrics.topControlHitSize
                            )
                    }
                }
            }
            .foregroundStyle(summaryReadyTint)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ReaderSearchFeedbackCopy.returnToSummaryLabel(language))
        .help(ReaderSearchFeedbackCopy.returnToSummaryLabel(language))
    }

    private var summaryReadyTint: Color {
        if isRetro { return RetroEditorialTokens.brick }
        if increasedContrast { return Color(nsColor: .labelColor) }
        return Color(nsColor: .controlAccentColor)
    }

    private var moreMenuButton: some View {
        Menu {
            Button(L10n.string("reader.quickSearch.openArchive", language: language)) {
                summaryReady = false
                auxiliary.open(.search)
                archiveRequest &+= 1
            }
            Divider()
            Button(L10n.string("reader.search.openSettings", language: language)) {
                onConfigureAI()
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 12, weight: .medium))
                .frame(
                    width: ReaderSearchMetrics.topControlHitSize,
                    height: ReaderSearchMetrics.topControlHitSize
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(
            width: ReaderSearchMetrics.topControlHitSize,
            height: ReaderSearchMetrics.topControlHitSize
        )
        .accessibilityLabel(L10n.string("reader.quickSearch.moreActions", language: language))
        .help(L10n.string("reader.quickSearch.moreActions", language: language))
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .frame(
                    width: ReaderSearchMetrics.topControlHitSize,
                    height: ReaderSearchMetrics.topControlHitSize
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(L10n.string("reader.auxiliary.close", language: language))
        .help(L10n.string("reader.auxiliary.close", language: language))
    }

    private func returnToSummary() {
        summaryReady = false
        returnToSummaryRequest &+= 1
    }

    // MARK: - Historical header (overview, archive, AI layer, legacy)

    private var legacyHeader: some View {
        HStack(spacing: 8) {
            Picker(
                L10n.string("reader.auxiliary.label", language: language),
                selection: Binding(
                    get: { auxiliary.tab ?? .search },
                    set: { auxiliary.open($0) }
                )
            ) {
                Text(L10n.string("reader.auxiliary.search", language: language))
                    .tag(ReaderAuxiliaryTab.search)
                Text(L10n.string("reader.auxiliary.overview", language: language))
                    .tag(ReaderAuxiliaryTab.overview)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 150)

            Spacer(minLength: 0)

            moreMenuButton

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(
                        width: ReaderSearchMetrics.topControlHitSize,
                        height: ReaderSearchMetrics.topControlHitSize
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.string("reader.auxiliary.close", language: language))
            .help(L10n.string("reader.auxiliary.close", language: language))
        }
        .padding(.horizontal, 14)
        .frame(height: Self.legacyHeaderHeight)
    }

    private func searchPane(availableHeight: CGFloat, customChrome: Bool) -> some View {
        QuickSearchContent(
            model: quickSearchModel,
            aiModel: searchModel,
            archiveController: archiveController,
            activeNewsItems: activeNewsItems,
            readingHistory: readingHistory,
            settings: settings,
            language: language,
            surface: $auxiliary.searchSurface,
            selectedArchiveEntry: $auxiliary.archiveReplay,
            autoSearch: autoSearchModel,
            isPrivateContext: pageContext.isPrivate,
            isActive: isActiveTab && auxiliary.tab == .search,
            fillsAvailableHeight: true,
            availableHeight: availableHeight,
            onOpenResult: onOpenResult,
            onOpenSource: onOpenSource,
            onConfigureAI: onConfigureAI,
            onOpenAISettingsPage: onOpenAISettingsPage,
            onOpenWorkspaceResult: onOpenWorkspaceResult,
            onCloseSurface: onClose,
            archiveRequest: archiveRequest,
            onSummaryReadyChange: { ready in
                if summaryReady != ready { summaryReady = ready }
            },
            returnToSummaryRequest: returnToSummaryRequest,
            onSearchPageChange: { plain in
                if isPlainSearchPage != plain { isPlainSearchPage = plain }
            }
        )
        .padding(.horizontal, customChrome ? 0 : 14)
        .padding(.vertical, customChrome ? 0 : 12)
    }

    private var overviewPane: some View {
        PageSummaryPanel(
            context: resolvedContext,
            phase: auxiliary.phase,
            input: auxiliary.overviewInput,
            summary: auxiliary.summary.summary,
            errorMessage: auxiliary.summary.errorMessage,
            providerName: settings.providerDisplayName(forID: settings.aiProvider),
            onGenerate: { forceRefresh in
                auxiliary.generate(settings: settings, forceRefresh: forceRefresh)
            },
            onGeneratePageOnly: { auxiliary.generatePageOnly(settings: settings) },
            onCancelDisclosure: onClose,
            onRetry: {
                if auxiliary.overviewInput == nil {
                    auxiliary.retryPreparation()
                } else {
                    auxiliary.generate(settings: settings, forceRefresh: true)
                }
            },
            onOpenSettings: onConfigureAI,
            onOpenCitation: onOpenCitation,
            onOpenSource: { source in
                if let url = URL(string: source.url) {
                    onOpenSource(url)
                }
            },
            onSwitchToReaderMode: onSwitchToReaderMode,
            thinking: overviewThinkingCapability.normalized(settings.aiOverviewThinking),
            thinkingOptions: overviewThinkingCapability.options,
            thinkingHint: auxiliary.summary.summary != nil
                ? L10n.string("ai.thinking.pendingRegenerate", language: language)
                : nil,
            onThinkingChange: { settings.aiOverviewThinking = $0 },
            webSupplement: auxiliary.summary.webSupplementEnabled,
            onWebSupplementChange: { auxiliary.summary.webSupplementEnabled = $0 },
            stage: auxiliary.summary.stage,
            assessmentEnabled: settings.aiEvidenceAssessmentEnabled
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .focusable()
        .focused($overviewFocused)
        .focusEffectDisabled()
        .onAppear {
            if auxiliary.tab == .overview { overviewFocused = true }
        }
        .onChange(of: auxiliary.tab) { _, tab in
            overviewFocused = tab == .overview
        }
    }

    private var resolvedContext: PageSummaryPanelContext {
        guard let context = auxiliary.overviewContext else { return pageContext }
        return PageSummaryPanelContext(
            title: context.title,
            url: context.url,
            isPrivate: context.isPrivate,
            language: context.language
        )
    }

    private var overviewThinkingCapability: AIThinkingCapability {
        AIThinkingResolver.capability(
            connection: settings.resolvedAIConnection,
            model: settings.aiModel,
            language: language
        )
    }

    /// One Escape handler for the overview tab. The search tab owns its own
    /// layered Escape (archive replay → AI → query → close) because it also
    /// has to cooperate with the focused native search field.
    private var escapeButton: some View {
        Button("") {
            onClose()
        }
        .keyboardShortcut(.escape, modifiers: [])
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
        .disabled(!isActiveTab || auxiliary.tab == .search)
    }
}

/// Top-rounded shape for the single material layer: the top corners follow
/// the rail's 20pt continuous radius (0 on paper), while the lower edge stays
/// flush with the reading surface below.
private struct ReaderSearchTopShape: Shape {
    let cornerRadius: CGFloat
    let isRetro: Bool

    func path(in rect: CGRect) -> Path {
        if isRetro {
            return Rectangle().path(in: rect)
        }
        let radius = max(0, min(cornerRadius, min(rect.width, rect.height) / 2))
        return UnevenRoundedRectangle(
            topLeadingRadius: radius,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: radius,
            style: .continuous
        ).path(in: rect)
    }
}
