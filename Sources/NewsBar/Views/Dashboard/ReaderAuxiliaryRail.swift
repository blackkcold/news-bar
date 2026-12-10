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
    let archiveController: AISearchArchiveController
    let activeNewsItems: [NewsItem]
    let readingHistory: [ReaderHistoryEntry]
    let pageContext: PageSummaryPanelContext
    let language: AppLanguage
    let isActiveTab: Bool
    let onOpenResult: (URL) -> Void
    let onOpenSource: (URL) -> Void
    let onConfigureAI: () -> Void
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
    @FocusState private var overviewFocused: Bool

    private static let headerHeight: CGFloat = 44

    private var english: Bool { language == .en }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                header
                Divider()
                ZStack {
                    searchPane(availableHeight: max(240, proxy.size.height - Self.headerHeight - 25))
                        .opacity(auxiliary.tab == .search ? 1 : 0)
                        .allowsHitTesting(auxiliary.tab == .search)
                        .accessibilityHidden(auxiliary.tab != .search)
                    overviewPane
                        .opacity(auxiliary.tab == .overview ? 1 : 0)
                        .allowsHitTesting(auxiliary.tab == .overview)
                        .accessibilityHidden(auxiliary.tab != .overview)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(
                    reduceMotion ? DashboardMotion.reduced : .easeInOut(duration: 0.12),
                    value: auxiliary.tab
                )
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .floatingPanelSurface(
            RoundedRectangle(cornerRadius: 12, style: .continuous),
            shadowRadius: isDocked ? 10 : 18,
            shadowX: isDocked ? -3 : -6,
            shadowY: 0
        )
        .background(escapeButton)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("reader.auxiliary.label", language: language))
        .accessibilityValue(L10n.string(
            isDocked ? "reader.auxiliary.docked" : "reader.auxiliary.overlay",
            language: language
        ))
    }

    private var header: some View {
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
            .frame(width: 196)

            statusDot

            Spacer(minLength: 0)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.string("reader.auxiliary.close", language: language))
            .help(L10n.string("reader.auxiliary.close", language: language))
        }
        .padding(.horizontal, 12)
        .frame(height: Self.headerHeight)
    }

    @ViewBuilder
    private var statusDot: some View {
        if let status = otherTabStatus {
            Circle()
                .fill(status.color)
                .frame(width: 6, height: 6)
                .help(status.help)
                .accessibilityLabel(status.help)
        }
    }

    private var otherTabStatus: (color: Color, help: String)? {
        switch auxiliary.tab {
        case .search:
            if auxiliary.isPreparingOverview || auxiliary.phase == .generating {
                return (.accentColor, english ? "The overview is being prepared" : "概览正在准备")
            }
            if case .failed = auxiliary.phase {
                return (.orange, english ? "The overview failed" : "概览生成失败")
            }
            if case .unavailable = auxiliary.phase {
                return (.orange, english ? "No readable page text" : "没有可读页面正文")
            }
        case .overview:
            if searchModel.state.isBusy || quickSearchModel.isSearching || quickSearchModel.webStartPending {
                return (.accentColor, english ? "Search is running" : "搜索正在进行")
            }
            if case .failed = searchModel.state {
                return (.orange, english ? "Search failed" : "搜索失败")
            }
            if quickSearchModel.webState == .failed {
                return (.orange, english ? "Search failed" : "搜索失败")
            }
        case nil:
            return nil
        }
        return nil
    }

    private func searchPane(availableHeight: CGFloat) -> some View {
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
            isActive: isActiveTab && auxiliary.tab == .search,
            fillsAvailableHeight: true,
            availableHeight: availableHeight,
            onOpenResult: onOpenResult,
            onOpenSource: onOpenSource,
            onConfigureAI: onConfigureAI,
            onOpenWorkspaceResult: onOpenWorkspaceResult,
            onCloseSurface: onClose
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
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
