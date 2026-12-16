import AppKit
import SwiftUI
import WebKit

private struct ReaderWebSurface: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

private struct ReaderZoomMenu: View {
    let mode: ReaderZoomMode
    let effectiveScale: CGFloat
    let language: AppLanguage
    let onChange: (ReaderZoomMode) -> Void

    private var percent: Int { ReaderZoomPolicy.percent(effectiveScale) }

    var body: some View {
        Menu {
            Picker(
                L10n.string("reader.zoom.menu", language: language),
                selection: Binding(
                    get: { mode },
                    set: { onChange($0) }
                )
            ) {
                Text(L10n.string("reader.zoom.fit", language: language))
                    .tag(ReaderZoomMode.fit)
                Text(L10n.string("reader.zoom.actual", language: language))
                    .tag(ReaderZoomMode.actual)
                Text(L10n.string("reader.zoom.large", language: language))
                    .tag(ReaderZoomMode.large)
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "textformat.size")
                if percent != 100 {
                    Text("\(percent)%")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .monospacedDigit()
                }
            }
            .frame(minWidth: 28, minHeight: 28)
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(L10n.string("reader.zoom.accessibility", language: language, percent))
        .help(L10n.string("reader.zoom.help", language: language))
    }
}

struct NewsReaderView: View {
    let model: NewsReaderModel
    @Environment(AppSettings.self) private var settings
    var activeNewsItems: [NewsItem] = []
    var readerPresented = true
    var isActiveTab = true
    var onOpenSettings: () -> Void = {}
    var onOpenResearch: (String, String?) -> Void = { _, _ in }
    var onConfigureAI: () -> Void = {}
    var onOpenAISettingsPage: ((AITab.Page) -> Void)? = nil
    var onOpenWorkspaceResult: (WorkspaceSearchResult) -> Void = { _ in }

    init(
        model: NewsReaderModel,
        activeNewsItems: [NewsItem] = [],
        readerPresented: Bool = true,
        isActiveTab: Bool = true,
        onOpenSettings: @escaping () -> Void = {},
        onOpenResearch: @escaping (String, String?) -> Void = { _, _ in },
        onConfigureAI: @escaping () -> Void = {},
        onOpenAISettingsPage: ((AITab.Page) -> Void)? = nil,
        onOpenWorkspaceResult: @escaping (WorkspaceSearchResult) -> Void = { _ in }
    ) {
        self.model = model
        self.activeNewsItems = activeNewsItems
        self.readerPresented = readerPresented
        self.isActiveTab = isActiveTab
        self.onOpenSettings = onOpenSettings
        self.onOpenResearch = onOpenResearch
        self.onConfigureAI = onConfigureAI
        self.onOpenAISettingsPage = onOpenAISettingsPage
        self.onOpenWorkspaceResult = onOpenWorkspaceResult
    }

    var body: some View {
        ReaderContentView(
            model: model,
            activeNewsItems: activeNewsItems,
            readerPresented: readerPresented,
            isActiveTab: isActiveTab,
            onClose: { ReaderTransitionCoordinator.shared.requestClose() },
            onOpenSettings: onOpenSettings,
            onOpenResearch: onOpenResearch,
            onConfigureAI: onConfigureAI,
            onOpenAISettingsPage: onOpenAISettingsPage,
            onOpenWorkspaceResult: onOpenWorkspaceResult
        )
            .task {
                await model.start(options: NewsReaderModel.SessionOptions(
                    cookieMemoryEnabled: settings.readerCookieMemoryEnabled,
                    historyEnabled: settings.readerHistoryEnabled
                ))
            }
            .onReceive(NotificationCenter.default.publisher(for: .interestDataCleared)) { _ in
                model.stop()
                ReaderTransitionCoordinator.shared.requestClose()
            }
    }
}

/// Injected observable state keeps the native chrome independently renderable;
/// the owning NewsReaderView controls the web-session lifecycle.
struct ReaderContentView: View {
    @Bindable var model: NewsReaderModel
    var activeNewsItems: [NewsItem] = []
    var readerPresented = true
    var isActiveTab = true
    var onClose: () -> Void
    var onOpenSettings: () -> Void = {}
    var onOpenResearch: (String, String?) -> Void = { _, _ in }
    var onConfigureAI: () -> Void = {}
    var onOpenAISettingsPage: ((AITab.Page) -> Void)? = nil
    var onOpenWorkspaceResult: (WorkspaceSearchResult) -> Void = { _ in }
    @State private var lastFeedback: UUID?
    @State private var feedbackMessage: String?
    @State private var askExternal = false
    @State private var showPrivacy = false
    @State private var showResearch = false
    @State private var research = ReaderResearchPanelModel()
    @State private var researchReadingToken = UUID()
    @State private var researchRefreshTask: Task<Void, Never>?
    @State private var researchRefreshPending = false
    @State private var explainModel = SelectionExplainModel()
    @State private var searchModel = AISearchPanelModel()
    @State private var quickSearchModel = QuickSearchModel()
    @State private var autoSearchSession = ReaderAutoSearchSessionModel()
    @State private var auxiliary = ReaderAuxiliaryModel()
    @State private var archiveController = AISearchArchiveController.shared
    @State private var browserData = BrowserDataController.shared
    /// Separate from `auxiliary.isOpen` so resizing cannot flip the rail's
    /// layout on every measurement. The two thresholds add hysteresis.
    @State private var railDockPreferred = false
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var researchReadingEnabled: Bool { settings.researchReadingEnabled }

    /// A docked rail keeps a comfortable article column; a narrow reader gets
    /// the same rail as an explicitly temporary trailing panel. Native reader
    /// mode and an unloaded page cannot hold an anchor, so they keep the
    /// overlay instead of squeezing the article.
    private var railDocked: Bool {
        auxiliary.isOpen && railDockPreferred && model.canDockAuxiliaryRail
    }
    private var railWidth: CGFloat { railDocked ? 360 : 340 }
    private var railContentInset: CGFloat { railDocked ? railWidth + 24 : 0 }
    /// The overlay scrim follows the active theme: ink on paper in the retro
    /// skin, a neutral dim on material.
    private var railScrim: Color {
        settings.appTheme == .retroEditorial
            ? RetroEditorialTokens.ink.opacity(0.18)
            : Color.black.opacity(0.10)
    }

    private func updateRailDock(for width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        let wasDocked = railDockPreferred
        if width >= 1040 {
            railDockPreferred = true
        } else if width < 980 {
            railDockPreferred = false
        }
        // A threshold crossing while the rail is open changes the article
        // column. Hold the reading position before the new padding lands.
        if railDockPreferred != wasDocked, auxiliary.isOpen {
            model.captureReadingAnchor()
        }
    }

    private var canRefreshResearch: Bool {
        researchReadingEnabled && readerPresented && isActiveTab && !model.loading
    }

    private var researchRefreshKey: String {
        [
            model.currentURL,
            model.loading.description,
            researchReadingEnabled.description,
            readerPresented.description,
            isActiveTab.description
        ].joined(separator: "\u{1F}")
    }

    init(
        model: NewsReaderModel,
        activeNewsItems: [NewsItem] = [],
        readerPresented: Bool = true,
        isActiveTab: Bool = true,
        onClose: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void = {},
        onOpenResearch: @escaping (String, String?) -> Void = { _, _ in },
        onConfigureAI: @escaping () -> Void = {},
        onOpenAISettingsPage: ((AITab.Page) -> Void)? = nil,
        onOpenWorkspaceResult: @escaping (WorkspaceSearchResult) -> Void = { _ in },
        initialAuxiliaryTab: ReaderAuxiliaryTab? = nil
    ) {
        self.model = model
        self.activeNewsItems = activeNewsItems
        self.readerPresented = readerPresented
        self.isActiveTab = isActiveTab
        self.onClose = onClose
        self.onOpenSettings = onOpenSettings
        self.onOpenResearch = onOpenResearch
        self.onConfigureAI = onConfigureAI
        self.onOpenAISettingsPage = onOpenAISettingsPage
        self.onOpenWorkspaceResult = onOpenWorkspaceResult
        _auxiliary = State(initialValue: ReaderAuxiliaryModel(initialTab: initialAuxiliaryTab))
    }

    private var explainPanel: some View {
        SelectionExplainPanel(
            model: explainModel,
            language: settings.appLanguage,
            providerName: settings.providerDisplayName(forID: settings.aiProvider),
            onClose: { explainModel.dismiss() },
            onCopy: { answer in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(answer, forType: .string)
            },
            onRetry: { explainModel.retry(settings: settings) },
            onOpenSettings: {
                explainModel.dismiss()
                onConfigureAI()
            },
            onOpenSource: { url in
                explainModel.dismiss()
                model.openReaderModeLink(url)
            },
            canLookUp: settings.aiSearchEnabled && !settings.researchSearchProviders.isEmpty,
            onLookUp: { explainModel.requestLookUp() },
            onConfirmLookUp: { explainModel.confirmLookUp(settings: settings) },
            onCancelLookUp: { explainModel.cancelLookUp() }
        )
    }

    private var auxiliaryRail: some View {
        ReaderAuxiliaryRail(
            auxiliary: auxiliary,
            searchModel: searchModel,
            quickSearchModel: quickSearchModel,
            autoSearchModel: autoSearchSession,
            archiveController: archiveController,
            activeNewsItems: activeNewsItems,
            readingHistory: browserData.history,
            pageContext: overviewPageContext,
            language: settings.appLanguage,
            isActiveTab: isActiveTab,
            onOpenResult: { url in
                closeAuxiliary()
                model.openReaderModeLink(url)
            },
            onOpenSource: { url in
                closeAuxiliary()
                model.openReaderModeLink(url)
            },
            onConfigureAI: {
                closeAuxiliary()
                onConfigureAI()
            },
            onOpenAISettingsPage: onOpenAISettingsPage.map { open in
                { page in
                    closeAuxiliary()
                    open(page)
                }
            },
            onOpenWorkspaceResult: { result in
                onOpenWorkspaceResult(result)
            },
            onClose: { closeAuxiliary() },
            onOpenCitation: { citation in
                closeAuxiliary()
                NewsNavigationRouter.shared.open(
                    citation.item,
                    surface: "pageSummary",
                    position: citation.position
                )
            },
            onSwitchToReaderMode: {
                closeAuxiliary()
                Task { await model.toggleReaderMode() }
            },
            width: railWidth,
            isDocked: railDocked
        )
        .onAppear { searchModel.setRevealEnabled(!reduceMotion) }
        .onChange(of: reduceMotion) { _, value in
            searchModel.setRevealEnabled(!value)
        }
    }

    private var english: Bool { settings.appLanguage == .en }
    private var controller: InterestController { InterestController.shared }
    private var isBookmarked: Bool {
        guard let item = model.request.item else { return false }
        return controller.state.feedbacks.contains { $0.kind == .bookmark && ContentIdentity.id(for: $0.item.url) == ContentIdentity.id(for: item.url) }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar()
                .padding(.horizontal, 12)
                .frame(height: 58)
            ProgressView(value: model.progress)
                .progressViewStyle(.linear)
                .tint(.accentColor)
                .opacity(model.loading ? 1 : 0)
                .frame(height: 3)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.loading)
                .accessibilityLabel(english ? "Page loading progress" : "网页加载进度")
                .accessibilityHidden(!model.loading)

            ZStack(alignment: .top) {
                readerContent
                if showResearch {
                    HStack(spacing: 0) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { showResearch = false }
                        ReaderResearchPanel(
                            model: research,
                            language: settings.appLanguage,
                            onClose: { showResearch = false },
                            onOpen: onOpenResearch,
                            onVerify: verifyCurrentPage,
                            canVerify: !model.loading && ReaderNavigationPolicy.allowedURL(model.currentURL) != nil
                        )
                    }
                }
            }
            .overlay(alignment: .trailing) {
                QuickSearchEdgeButton(
                    isVisible: QuickSearchEdgeButton.shouldBeVisible(
                        readerPresented: readerPresented,
                        researchOpen: showResearch,
                        searchOrArchiveOpen: false,
                        selectionExplanationOpen: explainModel.state != .idle,
                        auxiliaryRailOpen: auxiliary.isOpen
                    ),
                    language: settings.appLanguage,
                    action: { openAuxiliarySearch(surface: .local) }
                )
                .padding(.trailing, 8)
            }
            .animation(
                reduceMotion ? nil : DashboardMotion.micro,
                value: auxiliary.isOpen || showResearch || explainModel.state != .idle
            )
            .padding(.trailing, railContentInset)
            .animation(reduceMotion ? nil : DashboardMotion.micro, value: railContentInset)
            .overlay(alignment: .trailing) {
                if auxiliary.isOpen, !railDocked {
                    // The scrim is a separate layer below the rail, so docking
                    // never changes the rail's structural identity or its
                    // state (draft, selection, in-flight progress).
                    railScrim
                        .contentShape(Rectangle())
                        .onTapGesture { closeAuxiliary() }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .trailing) {
                if auxiliary.isOpen {
                    auxiliaryRail
                        .padding(.vertical, 16)
                        .padding(.trailing, 16)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(
                reduceMotion ? DashboardMotion.reduced : DashboardMotion.micro,
                value: auxiliary.isOpen
            )
            .animation(
                reduceMotion ? nil : DashboardMotion.micro,
                value: railDocked
            )
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    if let notice = model.notice {
                        noticeView(notice)
                    }
                    if let message = model.readerModeNotice {
                        readerModeNoticeView(message)
                    }
                }
                .animation(reduceMotion ? nil : DashboardMotion.micro, value: model.notice != nil)
            }
            .overlay(alignment: .bottomTrailing) {
                if explainModel.state != .idle {
                    explainPanel
                    .padding(16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onAppear { explainModel.setRevealEnabled(!reduceMotion) }
                    .onChange(of: reduceMotion) { _, value in
                        explainModel.setRevealEnabled(!value)
                    }
                }
            }
            .animation(reduceMotion ? nil : DashboardMotion.micro, value: explainModel.state)
            .overlay(alignment: .bottom) {
                if model.isPageWidthConstrained,
                   !model.isReaderModeActive,
                   !model.widthFitNoticeDismissed,
                   !model.loading {
                    widthFitNotice
                        .padding(12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : DashboardMotion.micro, value: model.isPageWidthConstrained)
            .overlay(alignment: .bottom) {
                ZStack {
                    if let message = feedbackMessage {
                        feedbackView(message)
                    }
                }
                .animation(reduceMotion ? nil : DashboardMotion.micro, value: feedbackMessage)
            }

            Divider()
            footer
        }
        .onChange(of: settings.readerPageZoomMode, initial: true) { _, rawValue in
            model.setZoomMode(ReaderZoomMode(rawValue: rawValue) ?? .fit)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            updateRailDock(for: width)
        }
        .readerSurface(cornerRadius: 12)
        .disabled(!isActiveTab)
        .task(id: researchRefreshKey) { await refreshResearch() }
        .onChange(of: research.association) { _, _ in updateResearchReadingContext() }
        .onChange(of: readerPresented) { _, _ in updateResearchReadingContext() }
        .onChange(of: isActiveTab) { _, _ in updateResearchReadingContext() }
        .onChange(of: model.loading) { _, _ in updateResearchReadingContext() }
        .onChange(of: researchReadingEnabled) { _, enabled in
            if !enabled { showResearch = false }
        }
        .onDisappear {
            researchRefreshTask?.cancel()
            researchRefreshTask = nil
            researchRefreshPending = false
            research.clear()
            ResearchReadingContextRegistry.remove(token: researchReadingToken)
        }
        .onAppear {
            updateResearchReadingContext()
            // The search session lives with this reader tab, not with the
            // collapsed rail. Hand it the current page's privacy state and
            // re-check the environment before any preserved result is shown.
            autoSearchSession.updatePagePrivacy(model.request.privateSession)
            autoSearchSession.revalidateEnvironment()
            searchModel.pageContextProvider = { [model] in
                if let document = model.readerModeDocument {
                    return AISearchPageContext(url: document.url, title: document.title, text: document.plainText)
                }
                guard let text = await model.currentPagePlainText(), !text.isEmpty else { return nil }
                return AISearchPageContext(url: model.currentURL, title: model.pageTitle, text: text)
            }
            searchModel.onCompletion = { query, scope, page, answer in
                guard AISearchArchivePolicy.shouldRecord(
                    isEnabled: settings.aiSearchHistoryEnabled,
                    isPrivateSession: model.request.privateSession,
                    isPrivateReading: InterestController.shared.privateReading,
                    mode: answer.mode
                ) else { return }
                await AISearchArchiveController.shared.record(AISearchArchiveEntry(
                    query: query,
                    scope: scope,
                    origin: .readerSearch,
                    pageTitle: page?.title,
                    pageURL: page?.url,
                    providerName: settings.providerDisplayName(forID: settings.aiProvider),
                    answer: answer
                ))
            }
            explainModel.onOnlineCompletion = { query, answer in
                guard AISearchArchivePolicy.shouldRecord(
                    isEnabled: settings.aiSearchHistoryEnabled,
                    isPrivateSession: model.request.privateSession,
                    isPrivateReading: InterestController.shared.privateReading,
                    mode: answer.mode
                ) else { return }
                await AISearchArchiveController.shared.record(AISearchArchiveEntry(
                    query: query,
                    scope: .web,
                    origin: .selectionLookup,
                    pageTitle: model.pageTitle,
                    pageURL: model.currentURL,
                    providerName: settings.providerDisplayName(forID: settings.aiProvider),
                    answer: answer
                ))
            }
        }
        .task {
            await browserData.prepare()
            await archiveController.prepare()
        }
        .onChange(of: model.selectionExplainRequest) { _, request in
            guard let request else { return }
            closeAuxiliary()
            explainModel.explain(request.text, settings: settings)
        }
        .onChange(of: model.request.privateSession) { _, isPrivate in
            autoSearchSession.updatePagePrivacy(isPrivate)
        }
        .onChange(of: model.currentURL) { oldURL, newURL in
            // A fragment-only jump is the same document; closing the rail there
            // would lose a draft and a completed web answer for no reason.
            guard !ReaderDocumentIdentity.isSameDocument(oldURL, newURL) else { return }
            explainModel.dismiss()
            // An answer tied to the previous reader page must not survive navigation.
            closeAuxiliary(resetOverview: true)
        }
        .onChange(of: model.isReaderModeActive) { _, active in
            // Native reading cannot hold a web anchor. The rail becomes an
            // overlay there; on leaving it, hold the page position before the
            // column narrows again.
            if !active, auxiliary.isOpen, railDockPreferred {
                model.captureReadingAnchor()
            }
        }
        .onChange(of: model.loading) { _, loading in
            // A dock opened while the page was still loading starts as an
            // overlay and docks once the document can be measured. Hold the
            // position at that moment instead of letting the narrowing jump it.
            guard !loading, auxiliary.isOpen, railDockPreferred,
                  model.canDockAuxiliaryRail else { return }
            model.captureReadingAnchor()
        }
        .onChange(of: auxiliary.tab) { _, tab in
            if tab == .overview {
                prepareOverviewIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .researchRecordsChanged)) { _ in requestResearchRefresh() }
        .onReceive(NotificationCenter.default.publisher(for: .researchWorkspaceChanged)) { _ in requestResearchRefresh() }
        .onReceive(NotificationCenter.default.publisher(for: .newsEventsChanged)) { _ in requestResearchRefresh() }
        .confirmationDialog(english ? "Open in your browser?" : "在系统浏览器打开？", isPresented: $askExternal) {
            Button(english ? "Open" : "打开") {
                let url = model.currentURL
                model.stop(terminal: .handoff)
                NewsNavigationRouter.shared.external(model.request, currentURL: url)
                onClose()
            }
        } message: {
            Text(english ? "Your browser's cookies and history settings will apply. Reading measurement ends at handoff." : "将使用浏览器自身的 Cookie 和历史设置；外开不作为有效阅读。")
        }
    }

    @ViewBuilder
    private var readerContent: some View {
        if let failure = model.failure {
            failureContent(failure)
        } else if let document = model.readerModeDocument {
            ReaderModeView(
                document: document,
                language: settings.appLanguage,
                onOpenLink: { url in model.openReaderModeLink(url) },
                onExit: { model.exitReaderMode() }
            )
        } else if let web = model.webView {
            GeometryReader { proxy in
                ReaderWebSurface(webView: web)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { model.updateReaderViewportWidth(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in
                        model.updateReaderViewportWidth(width)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text(english ? "Preparing the reader…" : "正在准备阅读会话…")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func readerModeNoticeView(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "doc.plaintext")
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { model.dismissReaderModeNotice() } label: { Image(systemName: "xmark") }
                .accessibilityLabel(english ? "Dismiss notice" : "关闭提示")
        }
        .padding(12)
        .background(.quaternary.opacity(0.4))
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var widthFitNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(L10n.string(
                "reader.zoom.constrained",
                language: settings.appLanguage,
                ReaderZoomPolicy.percent(model.pageZoom)
            ))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button(L10n.string("reader.zoom.readerMode", language: settings.appLanguage)) {
                Task { await model.toggleReaderMode() }
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))

            Button {
                model.dismissWidthFitNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.string("reader.zoom.dismiss", language: settings.appLanguage))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .accessibilityElement(children: .contain)
    }

    private func noticeView(_ notice: ReaderFailure) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: notice.symbol).foregroundStyle(.secondary)
            Text(notice.message(language: settings.appLanguage)).font(.caption)
            Spacer(minLength: 0)
            Button { model.dismissNotice() } label: { Image(systemName: "xmark") }
                .accessibilityLabel(english ? "Dismiss notice" : "关闭提示")
        }
        .padding(12)
        .background(.quaternary.opacity(0.4))
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func feedbackView(_ message: String) -> some View {
        HStack {
            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            Text(message)
            Spacer()
            if let id = lastFeedback {
                Button(english ? "Undo" : "撤销") {
                    controller.undo(id)
                    lastFeedback = nil
                    feedbackMessage = nil
                }
            }
            Button { feedbackMessage = nil } label: { Image(systemName: "xmark") }
                .accessibilityLabel(english ? "Dismiss feedback confirmation" : "关闭反馈确认")
        }
        .font(.caption).padding(10)
        .background(.quaternary.opacity(0.4))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func toolbar() -> some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                HStack(spacing: 5) {
                    Image(systemName: "sidebar.left")
                    Text(english ? "Back to list" : "返回列表")
                }
                .frame(minWidth: 28, minHeight: 28)
            }
            .keyboardShortcut(showResearch || explainModel.state != .idle || auxiliary.isOpen ? nil : KeyboardShortcut(.escape, modifiers: []))
            .accessibilityLabel(english ? "Back to list" : "返回列表")
            .help(english ? "Back to list (Esc)" : "返回列表（Esc）")
            HStack(spacing: 2) {
                Button { model.webView?.goBack() } label: { Image(systemName: "chevron.left").frame(width: 28, height: 28) }
                    .disabled(!model.canGoBack)
                    .keyboardShortcut("[", modifiers: .command)
                    .accessibilityLabel(english ? "Previous page" : "上一页")
                    .help(english ? "Previous page (⌘[)" : "上一页（⌘[）")
                Button { model.webView?.goForward() } label: { Image(systemName: "chevron.right").frame(width: 28, height: 28) }
                    .disabled(!model.canGoForward)
                    .keyboardShortcut("]", modifiers: .command)
                    .accessibilityLabel(english ? "Next page" : "下一页")
                    .help(english ? "Next page (⌘])" : "下一页（⌘]）")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(model.pageTitle).font(.system(size: 13, weight: .medium)).lineLimit(1).help(model.pageTitle)
                Text(URL(string: model.currentURL)?.host ?? (english ? "News link" : "新闻链接"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button { model.reload() } label: { Image(systemName: "arrow.clockwise").frame(width: 28, height: 28) }
                .disabled(!model.canRetry)
                .keyboardShortcut("r", modifiers: .command)
                .accessibilityLabel(english ? "Reload page" : "重新加载网页")
                .help(english ? "Reload page (⌘R)" : "重新加载网页（⌘R）")
            ReaderZoomMenu(
                mode: model.zoomMode,
                effectiveScale: model.pageZoom,
                language: settings.appLanguage,
                onChange: { mode in settings.readerPageZoomMode = mode.rawValue }
            )
            .disabled(model.isReaderModeActive)
            // Local-first quick search is always available, with or without an
            // AI provider. The icon opens the same rail as ⌘K and the edge tab.
            Button {
                toggleAuxiliarySearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .frame(width: 28, height: 28)
                    .background(
                        auxiliary.tab == .search ? Color.accentColor.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }
            .keyboardShortcut("k", modifiers: .command)
            .accessibilityLabel(L10n.string("reader.search.toolbar", language: settings.appLanguage))
            .help(L10n.string("reader.search.toolbar.help", language: settings.appLanguage))
            Button {
                Task { await model.toggleReaderMode() }
            } label: {
                if model.isReaderModeExtracting {
                    ProgressView().controlSize(.mini).frame(width: 28, height: 28)
                } else {
                    Image(systemName: model.isReaderModeActive ? "doc.plaintext.fill" : "doc.plaintext")
                        .frame(width: 28, height: 28)
                }
            }
            .disabled((model.loading && !model.isReaderModeActive) || model.isReaderModeExtracting)
            .accessibilityLabel(model.isReaderModeActive
                ? (english ? "Leave reader mode" : "退出阅读模式")
                : (english ? "Reader mode" : "阅读模式"))
            .help(model.isReaderModeActive
                ? (english ? "Back to the web page" : "返回网页")
                : (english ? "Re-layout this article as text" : "以原生排版阅读正文"))
            Button {
                toggleAuxiliaryOverview()
            } label: {
                HStack(spacing: 5) {
                    if auxiliary.tab == .overview, auxiliary.phase == .preparing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "text.badge.star")
                    }
                    Text(english ? "Page overview" : "页面概览")
                }
                .frame(minWidth: 28, minHeight: 28)
                .background(
                    auxiliary.tab == .overview ? Color.accentColor.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .accessibilityLabel(english ? "Page overview" : "页面概览")
            .help(english
                ? "Summarize the page open in this reader without asking a question (⌘⇧O)"
                : "概括当前阅读器打开的页面，不需要输入问题（⌘⇧O）")
            Button {
                if showResearch {
                    showResearch = false
                } else {
                    closeAuxiliary()
                    showResearch = true
                }
            } label: {
                Image(systemName: "sidebar.trailing")
                    .frame(width: 28, height: 28)
                    .overlay(alignment: .topTrailing) {
                        if researchReadingEnabled && research.match != nil {
                            Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                        }
                    }
            }
            .accessibilityLabel(english ? "Toggle research sidebar" : "切换研究侧栏")
            .help(english ? "Research for this page" : "查看当前页面的研究")
            .disabled(!researchReadingEnabled)
            if let item = model.request.item {
                Button {
                    lastFeedback = controller.toggleBookmark(item)
                    feedbackMessage = isBookmarked ? (english ? "Article bookmarked" : "已收藏文章") : (english ? "Bookmark removed" : "已取消收藏")
                } label: { Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark").frame(width: 28, height: 28) }
                .disabled(!controller.canManagePreferences)
                .accessibilityLabel(isBookmarked ? (english ? "Remove bookmark" : "取消收藏") : (english ? "Bookmark article" : "收藏文章"))
                .help(controller.canManagePreferences ? (isBookmarked ? (english ? "Remove bookmark" : "取消收藏") : (english ? "Bookmark article" : "收藏文章"))
                      : (english ? "Local preference storage is unavailable" : "本地偏好存储暂不可用"))
                Menu {
                    Button(english ? "More like this (session)" : "更多同类（本次会话）") { recordFeedback(item, kind: .moreLikeThis) }
                        .disabled(!controller.canLearn)
                        .help(controller.canLearn
                              ? (english ? "Uses this session's short-term interest only." : "仅影响本次会话的短期兴趣。")
                              : InterestFeedbackCopy.softFeedbackUnavailable(english ? .en : .zh))
                    Divider()
                    Button(english ? "Not interested: this article" : "不感兴趣：仅这条") { recordFeedback(item, kind: .notInterested) }
                    Button(english ? "Hide this event" : "不再看这个事件") { recordFeedback(item, kind: .hideEvent) }
                    Button(english ? "Mute this source" : "屏蔽这个来源") { recordFeedback(item, kind: .muteSource) }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 28, height: 28) }
                .disabled(!controller.canManagePreferences)
                .accessibilityLabel(english ? "Article preferences" : "文章偏好操作")
                .help(english ? "More reading preferences" : "更多阅读偏好")
            }
            cookieMenu
            Button { askExternal = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.forward.app")
                    Text(english ? "Browser" : "浏览器打开")
                }
                .frame(minWidth: 28, minHeight: 28)
            }
            .disabled(!model.canOpenExternally)
            .accessibilityLabel(english ? "Open article in browser" : "在浏览器中打开原文")
            .help(english ? "Open article in your browser" : "在系统浏览器中打开原文")
        }
        .buttonStyle(.borderless)
        .controlSize(.regular)
    }

    private func toggleAuxiliarySearch() {
        if auxiliary.tab == .search {
            closeAuxiliary()
        } else {
            openAuxiliary(.search, surface: .local)
        }
    }

    private func openAuxiliarySearch(surface: QuickSearchSurface) {
        openAuxiliary(.search, surface: surface)
    }

    private func toggleAuxiliaryOverview() {
        if auxiliary.tab == .overview {
            closeAuxiliary()
        } else {
            openAuxiliary(.overview)
        }
    }

    private func openAuxiliary(_ tab: ReaderAuxiliaryTab, surface: QuickSearchSurface? = nil) {
        if let surface {
            auxiliary.searchSurface = surface
        }
        // Opening a docked rail narrows the article. Capture the reading
        // position before the padding change, not after the reflow. Native
        // reader mode and an unloaded page keep the overlay instead.
        if railDockPreferred, !auxiliary.isOpen, model.canDockAuxiliaryRail {
            model.captureReadingAnchor()
        }
        showResearch = false
        if explainModel.state != .idle {
            explainModel.dismiss()
        }
        auxiliary.open(tab)
        if tab == .overview {
            prepareOverviewIfNeeded()
        }
        if tab == .search, auxiliary.searchSurface == .ai {
            searchModel.present()
        }
    }

    private func closeAuxiliary(resetOverview: Bool = false) {
        // Closing a docked rail widens the article back. Hold the position
        // before the padding drops.
        if railDocked {
            model.captureReadingAnchor()
        }
        if resetOverview {
            auxiliary.resetForNavigation()
        } else {
            auxiliary.close()
        }
        searchModel.dismiss()
        // Esc/X should hand the keyboard back to the page, not leave focus on
        // a control that has just left the hierarchy.
        if let web = model.webView {
            DispatchQueue.main.async {
                web.window?.makeFirstResponder(web)
            }
        }
    }

    private func prepareOverviewIfNeeded() {
        let context = ReaderOverviewContext(
            title: model.pageTitle,
            url: model.currentURL,
            isPrivate: model.request.privateSession || InterestController.shared.privateReading,
            language: settings.appLanguage
        )
        auxiliary.prepareOverview(
            context: context,
            webSupplementDefault: settings.aiOverviewWebSupplement
        ) { [model] in
            if let document = model.readerModeDocument {
                return document.plainText
            }
            return await model.currentPagePlainText()
        }
    }

    private var overviewPageContext: PageSummaryPanelContext {
        PageSummaryPanelContext(
            title: model.pageTitle,
            url: model.currentURL,
            isPrivate: model.request.privateSession || InterestController.shared.privateReading,
            language: settings.appLanguage
        )
    }

    private func refreshResearch() async {
        guard !Task.isCancelled else { return }
        guard canRefreshResearch else {
            research.clear()
            updateResearchReadingContext()
            return
        }
        await research.refresh(item: model.request.item, requestURL: model.request.url, currentURL: model.currentURL)
        updateResearchReadingContext()
    }

    private func requestResearchRefresh() {
        guard canRefreshResearch else { return }
        if researchRefreshTask != nil {
            researchRefreshPending = true
            return
        }
        researchRefreshTask = Task { @MainActor in
            await Task.yield()
            repeat {
                researchRefreshPending = false
                await refreshResearch()
            } while researchRefreshPending && !Task.isCancelled
            researchRefreshTask = nil
        }
    }

    private func updateResearchReadingContext() {
        let association = research.association
        ResearchReadingContextRegistry.update(
            token: researchReadingToken,
            eventID: association?.eventID,
            recordID: association?.recordID,
            isVisible: readerPresented && isActiveTab && !model.loading
        )
    }

    private func verifyCurrentPage() {
        guard !model.loading, let item = ReaderResearchPanelModel.verificationItem(
            original: model.request.item, requestURL: model.request.url,
            currentURL: model.currentURL, title: model.pageTitle
        ) else { return }
        NotificationCenter.default.post(name: .researchRequested, object: nil, userInfo: ["item": item])
    }

    private var cookieMenu: some View {
        Menu {
            Button(english ? "Remember this site's sign-in" : "记住此站登录") {
                Task { await saveSiteCookies() }
            }
            if let host = model.currentHost, browserData.hasSite(host) {
                Button(english ? "Update saved cookies" : "更新已保存的 Cookie") {
                    Task { await saveSiteCookies() }
                }
                Button(english ? "Forget this site" : "移除此站登录", role: .destructive) {
                    Task { await forgetSite() }
                }
            }
            Divider()
            Button(english ? "Manage browser data…" : "管理浏览器数据…") {
                NotificationCenter.default.post(name: .browserSettingsRequested, object: nil)
            }
        } label: {
            Image(systemName: "key")
                .frame(width: 24, height: 28)
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(english ? "Saved sign-ins" : "登录与 Cookie")
        .help(english ? "Remember this site's sign-in" : "记住此站登录")
    }

    private func saveSiteCookies() async {
        if !settings.readerCookieMemoryEnabled {
            settings.readerCookieMemoryEnabled = true
        }
        let count = await model.captureCurrentSite(force: true)
        lastFeedback = nil
        feedbackMessage = count > 0
            ? (english ? "Saved \(count) cookies for this site (encrypted on this Mac)" : "已保存 \(count) 条 Cookie（仅本机加密）")
            : (english ? "No cookies found for this site yet" : "当前站点暂无可保存的 Cookie")
    }

    private func forgetSite() async {
        guard let host = model.currentHost else { return }
        let removed = await browserData.removeSite(host)
        lastFeedback = nil
        feedbackMessage = removed
            ? (english ? "Saved sign-in removed for this site" : "已移除此站的登录 Cookie")
            : (english ? "Could not confirm removal. Check Browser settings." : "无法确认移除结果，请检查浏览器设置。")
    }

    private func failureContent(_ failure: ReaderFailure) -> some View {
        VStack(spacing: 16) {
            Image(systemName: failure.symbol).font(.system(size: 36, weight: .light)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(failure.title(language: settings.appLanguage)).font(.title3.weight(.semibold))
            Text(failure.message(language: settings.appLanguage)).font(.callout).foregroundStyle(.secondary).lineSpacing(4)
            if model.blockedByFakeIPPolicy {
                Text(english
                     ? "This network uses a router Fake-IP range. Automatic detection did not accept it, or strict Fake-IP blocking is on. Open the article in your browser, or check Reader network settings."
                     : "当前网络使用旁路由 Fake-IP。自动检测未通过，或已开启严格阻止。可在浏览器打开原文，或检查阅读器网络设置。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if failure == .proxyTrustRequired || failure == .proxyUnavailable
                    || (failure == .privateDestination && model.blockedByFakeIPPolicy) {
                    Button(english ? "Reader network settings" : "阅读器网络设置", action: onOpenSettings)
                        .buttonStyle(EditorialActionButtonStyle())
                }
                if model.canRetry {
                    Button(english ? "Try again" : "重新加载") { model.reload() }
                        .buttonStyle(EditorialActionButtonStyle())
                }
                if model.canOpenExternally {
                    Button { askExternal = true } label: { Label(english ? "Open in browser" : "在浏览器打开", systemImage: "arrow.up.forward.app") }
                        .buttonStyle(EditorialActionButtonStyle(tone: .primary))
                }
            }
            Button(english ? "Back to news list" : "返回新闻列表", action: onClose).buttonStyle(.borderless)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 440)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Label(settings.readerCookieMemoryEnabled
                  ? (english ? "Sign-in memory" : "登录记忆")
                  : (english ? "Temporary session" : "临时会话"),
                  systemImage: settings.readerCookieMemoryEnabled ? "key.fill" : "lock.shield")
            if model.usesTrustedProxy {
                Text(english ? "· Trusted proxy" : "· 受信任代理")
                    .help(english ? "Destination resolution is delegated to the proxy; the reader cannot verify its final destination IP." : "目标解析交给代理；阅读器无法核验其最终连接 IP。")
            }
            Text("·").accessibilityHidden(true)
            Text(model.request.privateSession || !controller.canLearn || model.request.consentEpoch != controller.state.consentEpoch
                 ? (english ? "Not learning from this session" : "本次不参与学习")
                 : (english ? "Learning stays on this Mac" : "仅在本机学习"))
            Spacer(minLength: 0)
            Button { showPrivacy = true } label: { Image(systemName: "info.circle") }
                .accessibilityLabel(english ? "Reading privacy details" : "阅读隐私说明")
                .popover(isPresented: $showPrivacy) {
                    Text(english ? "The reader uses an isolated web session. Only first-party cookies saved on this Mac are replayed on your next visit to keep you signed in. System browser cookies are never imported, and site restrictions still apply." : "阅读器使用独立网页会话；只有你保存在本机的该站第一方 Cookie 会在下次打开时回填，用于保持登录。不会导入系统浏览器 Cookie，也不会绕过网站限制。")
                        .font(.callout).padding(16).frame(width: 320)
                }
            Button(english ? "Privacy settings" : "隐私设置", action: onOpenSettings)
        }
        .font(.caption).foregroundStyle(.secondary)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func recordFeedback(_ item: NewsItem, kind: InterestFeedbackKind) {
        lastFeedback = controller.feedback(item, kind: kind)
        if lastFeedback != nil { feedbackMessage = english ? "Reading preference updated" : "已更新阅读偏好" }
    }
}
