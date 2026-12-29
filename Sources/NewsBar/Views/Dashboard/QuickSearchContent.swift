import AppKit
import SwiftUI

/// A trip belongs to one answer. Only the destination's layout can release
/// its pending scroll; late geometry from a previous trip is ignored.
@MainActor @Observable
final class ReaderCitationNavigation {
    typealias Target = ReaderSearchInsightCard.CitationTarget
    enum Destination: Equatable, Sendable {
        case quote(Target)
        case marker(Target)
    }
    struct Request: Equatable, Sendable {
        let id = UUID()
        let destination: Destination
    }
    struct Answer: Equatable {
        let query: String
        let points: [ReaderAutoSearchSummary.Point]
        let sources: [AISearchSource]
    }
    private struct Visit {
        let target: Target
        let y: CGFloat
        let sentenceY: CGFloat?
        let expanded: Bool
        let answer: Answer
    }
    // Card-local coordinates stay fixed during scrolling. A new highlight
    // can rewrap a long preceding excerpt and move the next sentence.
    @ObservationIgnored private var sentencePositions: [Int: CGFloat] = [:]
    private var resumedReading = false
    private var disclosed = false
    var expanded: Bool {
        get { disclosed }
        set {
            // Explicit header toggles and host resets end the round trip.
            cancel()
            disclosed = newValue
        }
    }
    private var visit: Visit?
    private(set) var pending: Request?
    private(set) var ready: Request?
    private(set) var focus: Request?
    var selected: Target? { visit?.target }
    var ownsScroll: Bool { pending != nil || (visit != nil && !resumedReading) }

    func recordSentence(_ id: Int, y: CGFloat) {
        sentencePositions[id] = y
    }

    func reveal(_ target: Target, at y: CGFloat, in answer: Answer) {
        // Only replacing an existing highlight changes the layout above
        // the origin. Never mix the collapsed and expanded view branches.
        let replacing = expanded && visit != nil && visit?.target != target
        visit = Visit(target: target, y: y, sentenceY: replacing ? sentencePositions[target.pointID] : nil,
                      expanded: expanded, answer: answer)
        resumedReading = false
        disclosed = true
        ready = nil
        pending = Request(destination: .quote(target))
    }

    @discardableResult
    func returnToMarker() -> Bool {
        guard let visit else { return false }
        if case .marker = pending?.destination { return true }
        disclosed = visit.expanded
        ready = nil
        pending = Request(destination: .marker(visit.target))
        return true
    }

    func handleEscape() -> Bool {
        if returnToMarker() { return true }
        guard expanded else { return false }
        expanded = false
        return true
    }

    func validate(_ answer: Answer?) {
        if let visit, visit.answer != answer { cancel() }
    }

    func laidOut(_ request: Request) {
        guard request == pending else { return }
        ready = request
    }

    func perform(_ request: Request, show: (String) -> Void, restore: (CGFloat) -> Void) {
        guard request == pending, request == ready, let visit else { return }
        pending = nil
        ready = nil
        switch request.destination {
        case .quote(let target):
            show(target.scrollID)
        case .marker(let target):
            self.visit = nil
            let shift: CGFloat
            if let previous = visit.sentenceY, let current = sentencePositions[target.pointID] {
                shift = current - previous
            } else {
                shift = 0
            }
            restore(max(0, visit.y + shift))
        }
        focus = request
    }

    func cancel() {
        sentencePositions.removeAll(keepingCapacity: true)
        visit = nil
        pending = nil
        ready = nil
        focus = nil
    }

    func interrupt() {
        if pending != nil {
            cancel()
        } else if visit != nil {
            resumedReading = true
        }
    }
}

struct ReaderCitationScroll: ViewModifier {
    let navigation: ReaderCitationNavigation
    let answer: ReaderCitationNavigation.Answer?
    @Binding var position: ScrollPosition

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onChange(of: answer) { _, value in navigation.validate(value) }
                .onChange(of: navigation.ready) { _, request in
                    guard let request else { return }
                    navigation.validate(answer)
                    navigation.perform(request) { id in
                        proxy.scrollTo(id, anchor: .top)
                    } restore: { y in
                        position.scrollTo(y: y)
                    }
                }
                .task(id: navigation.pending) { @MainActor in
                    guard let request = navigation.pending else { return }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    // A disappearing destination degrades to ordinary disclosure.
                    if navigation.pending == request { navigation.cancel() }
                }
                .onDisappear { navigation.cancel() }
        }
    }
}

enum QuickSearchSurface: String, CaseIterable, Identifiable {
    case local
    case web
    case ai
    case archive

    var id: String { rawValue }

    static func transferDraft(
        from oldSurface: QuickSearchSurface,
        to newSurface: QuickSearchSurface,
        quickQuery: inout String,
        aiQuestion: inout String
    ) {
        if oldSurface == .ai {
            quickQuery = aiQuestion
        }
        if newSurface == .ai {
            aiQuestion = quickQuery
        }
    }
}

enum QuickSearchAccessibilityLabels {
    static func surface(_ surface: QuickSearchSurface, language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.\(surface.rawValue)", language: language)
    }

    static func close(language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.close", language: language)
    }

    static func copy(language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.copy", language: language)
    }

    static func openSource(_ title: String, language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.openSource", language: language, title)
    }

    static func remove(language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.remove", language: language)
    }

    static func returnToSearch(language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.backToSearch", language: language)
    }

    static func backToArchive(language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.backToArchive", language: language)
    }

    static func openArchive(language: AppLanguage) -> String {
        L10n.string("reader.quickSearch.openArchive", language: language)
    }

    static func archiveRow(_ entry: AISearchArchiveEntry, language: AppLanguage) -> String {
        [entry.query, entry.pageTitle, entry.answer.oneLine]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

/// Internal fallback only. The reader never asks the user to pick a mode on the
/// first screen; setting this variable renders the pre-unification surface tabs
/// for diagnosis. It is deliberately not exposed in Settings.
enum QuickSearchRouting {
    static var usesLegacySurfaces: Bool {
        ProcessInfo.processInfo.environment["NEWSBAR_QUICK_SEARCH_LEGACY"] == "1"
    }
}

private struct QuickSearchSourceCount: Identifiable {
    let source: QuickSearchResultSource
    let count: Int

    var id: String { source.rawValue }
}

private enum QuickSearchBadgeTone {
    case accent
    case secondary
    case warning
}

/// Search content for the reader auxiliary rail. It owns no outer chrome:
/// the rail supplies the width, material, padding and the close control, so
/// the AI surface cannot end up inside a second floating panel.
struct QuickSearchContent: View {
    @Bindable var model: QuickSearchModel
    @Bindable var aiModel: AISearchPanelModel
    @Bindable var archiveController: AISearchArchiveController
    let activeNewsItems: [NewsItem]
    let readingHistory: [ReaderHistoryEntry]
    @Bindable var settings: AppSettings
    let language: AppLanguage
    @Binding var surface: QuickSearchSurface
    @Binding var selectedArchiveEntry: AISearchArchiveEntry?
    /// Automatic side-window session. Tab-scoped by the reader so closing the
    /// rail does not lose first-batch candidates or a finished summary.
    var autoSearch: ReaderAutoSearchSessionModel = ReaderAutoSearchSessionModel()
    /// The article is private (private reader session or private reading).
    /// The session is cancelled and cannot dispatch while this is true.
    var isPrivateContext = false
    /// The rail sets this false while the overview tab is showing. Only the
    /// visible tab may take first responder.
    var isActive = true
    /// The rail fills the free height under its header. The standalone preview
    /// keeps the historical fixed caps so its existing snapshot stays stable.
    var fillsAvailableHeight = true
    /// Free height inside the rail, used to cap the answer canvas and archive.
    var availableHeight: CGFloat = 520
    let onOpenResult: (URL) -> Void
    let onOpenSource: (URL) -> Void
    let onConfigureAI: () -> Void
    /// One optional, target-aware settings action for the reader stack:
    /// `.connection` for model/key, `.features` for side-window consent and
    /// `.research` for search providers. Falls back to `onConfigureAI` in
    /// previews/test hosts that only inject the legacy callback.
    var onOpenAISettingsPage: ((AITab.Page) -> Void)? = nil
    var onOpenWorkspaceResult: (WorkspaceSearchResult) -> Void = { _ in }
    /// Escape at the outermost layer closes the rail. The rail passes its own
    /// close action; the default keeps the standalone preview harmless.
    var onCloseSurface: () -> Void = {}

    /// The rail's header "More" menu raises this counter. Archive state stays
    /// inside the search surface, so the rail does not need to own it.
    var archiveRequest = 0
    /// The rail owns the transient return-to-summary affordance. The search
    /// surface reports when a new answer arrived while the reader is scrolled
    /// away, and the rail raises `returnToSummaryRequest` when it is tapped.
    var onSummaryReadyChange: (Bool) -> Void = { _ in }
    var returnToSummaryRequest = 0
    /// The rail swaps to the 96pt single-layer search chrome only while the
    /// search surface is showing its normal page. Archive replay/browser,
    /// the AI layer and legacy surfaces report false and keep the old layout.
    var onSearchPageChange: (Bool) -> Void = { _ in }

    @State private var webGateway = ManualSearchGateway()
    @State private var workspaceSearch = WorkspaceSearchService()
    private var researchReadingEnabled: Bool { settings.researchReadingEnabled }
    @FocusState private var queryFocused: Bool

    // Filters and the filtered/merged rows live on the model so they are
    // computed once per change rather than on every body pass.
    @State private var showAllPrimary = false
    @State private var showPartial = false
    @State private var showResearchDisclosure = false
    /// Only an explicit ↑/↓ selection arms Return to open a row. A plain
    /// Return with no arrow selection submits the unified search.
    @State private var keyboardSelectionActive = false
    @State private var showAllWeb = false
    /// The insight starts collapsed to one or two sentences. Quotes are an
    /// explicit, in-place disclosure, never a second card.
    @State private var citations = ReaderCitationNavigation()
    private var insightExpanded: Bool {
        get { citations.expanded }
        nonmutating set { citations.expanded = newValue }
    }
    @State private var selectedID: String?
    @FocusState private var focusedRowID: String?
    @State private var hoveredID: String?
    @State private var focusRequest = 0
    @State private var isComposing = false
    @State private var editorFocused = false
    @State private var searchField = SearchFieldReference()
    /// Committed input revision. A first-consent request remembers the
    /// revision, query and session it belongs to so editing, switching tab,
    /// composing or an intervening submit invalidates the old callback.
    @State private var inputRevision = 0
    @State private var pendingConsent: PendingConsent?
    @State private var aiExpanded = false
    @State private var archiveOpen = false
    @State private var archiveQuery = ""
    /// Where archive replay was entered from, so Back/Escape returns focus to
    /// the archive filter or the originating search row.
    @State private var archiveReplayOrigin: ArchiveReplayOrigin = .archiveBrowser
    @FocusState private var archiveFilterFocused: Bool
    @State private var pendingArchiveDeletion: AISearchArchiveEntry?
    // Reading anchor + one-shot scroll correction for batch/summary insertion.
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var scrollTracker = ReaderSearchScrollTracker()
    @State private var pendingAnchorSnapshot: ReaderSearchAnchorPolicy.Snapshot?
    @State private var pendingAnchorRetries = 0
    @State private var pendingSummaryReadyCheck = false
    @State private var skipNextAnchorCapture = false
    @State private var observedAnswerSignature = ""
    @State private var summaryReadyOffered = false
    @State private var lastAnnouncedFeedback = ""
    // The completed web answer, its query and its window belong to the
    // tab-scoped `QuickSearchModel`, so closing the rail (which destroys this
    // view) does not lose them. Only the in-flight task handle is view-local.
    @State private var webTask: Task<Void, Never>?

    // Workspace snapshots keep the real metadata/partial/truncation facts when
    // a local refresh is caused by an archive or setting change.
    @State private var workspaceMetadata: [String: WorkspaceSearchResultMetadata] = [:]
    @State private var workspacePartialResults: [WorkspaceSearchResult] = []
    @State private var workspaceTruncated = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.newsBarTheme) private var theme

    private var isRetro: Bool { theme == .retroEditorial }
    private var increasedContrast: Bool { colorSchemeContrast == .increased }
    private var isPlainSearchPage: Bool {
        !QuickSearchRouting.usesLegacySurfaces
            && selectedArchiveEntry == nil
            && !archiveOpen
            && !aiExpanded
    }
    private var privateReadingContext: Bool {
        isPrivateContext || InterestController.shared.privateReading
    }
    private var networkOnline: Bool {
        ReaderAutoSearchNetworkMonitor.shared.isOnline
    }

    private static let primaryPreviewLimit = 5

    /// Section-level changes fade once; rows never animate in a loop and no
    /// layout animation runs while results are re-ranked, so the scroll
    /// position stays put.
    private var sectionMotion: Animation? {
        reduceMotion ? nil : DashboardMotion.reveal
    }

    var body: some View {
        baseContent
            .onChange(of: settings.aiSearchEnabled) { _, isEnabled in
                if !isEnabled {
                    let wasExpanded = aiExpanded
                    aiExpanded = false
                    if wasExpanded { requestFieldFocus() }
                    if QuickSearchRouting.usesLegacySurfaces, surface == .ai {
                        legacySelectSurface(.local)
                    }
                }
            }
            .onChange(of: autoSearch.revision) { _, _ in
                pruneKeyboardSelection()
            }
            .onChange(of: autoSearch.summary) { _, summary in
                // A retry may replace the answer; never leave a previous
                // disclosure open over different quotes.
                insightExpanded = false
                if summary == nil { pendingSummaryReadyCheck = false }
            }
            .onChange(of: autoSearch.needsConsent) { _, needs in
                // The session can withdraw the pending prompt when consent or
                // the live environment changes; the stale callback must die.
                if !needs { pendingConsent = nil }
            }
            .onChange(of: returnToSummaryRequest) { oldValue, newValue in
                guard newValue != oldValue else { return }
                returnToSummary()
            }
            .onChange(of: currentLayoutSignature) { _, _ in
                handleLayoutChange()
            }
            .onChange(of: archiveRequest) { _, _ in
                openArchive()
            }
            .onDisappear {
                // Closing the rail stops an in-flight request so a hidden surface
                // never spends a ticket, but the completed answer stays on the
                // tab's model for the next open. The session owns authorization,
                // privacy and network invalidation; the view only stops its own run
                // and discards the retry snapshot/pending consent.
                abandonPendingConsent()
                preserveWebWorkAcrossClose()
                pauseAutoSearch()
                clearTransientSurfaceState()
                onSummaryReadyChange(false)
            }
            .confirmationDialog(
                L10n.string("reader.quickSearch.archive.deleteConfirmTitle", language: language),
                isPresented: Binding(
                    get: { pendingArchiveDeletion != nil },
                    set: { presented in
                        if !presented { pendingArchiveDeletion = nil }
                    }
                ),
                presenting: pendingArchiveDeletion
            ) { entry in
                Button(
                    L10n.string("reader.quickSearch.archive.delete", language: language),
                    role: .destructive
                ) {
                    Task {
                        await archiveController.remove(id: entry.id)
                        if selectedArchiveEntry?.id == entry.id {
                            selectedArchiveEntry = nil
                        }
                    }
                    pendingArchiveDeletion = nil
                }
                Button(L10n.string("reader.quickSearch.archive.cancel", language: language), role: .cancel) {
                    pendingArchiveDeletion = nil
                }
            } message: { entry in
                Text(L10n.string(
                    "reader.quickSearch.archive.deleteConfirmMessage",
                    language: language,
                    entry.query
                ))
            }
    }

    private var baseContent: some View {
        Group {
            if QuickSearchRouting.usesLegacySurfaces {
                legacyBody
            } else {
                unifiedBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .onAppear {
            if !QuickSearchRouting.usesLegacySurfaces {
                autoSearch.revalidateEnvironment()
            }
            activateIfNeeded()
            scrollTracker.displayedIDs = currentRows().visible.map(\.id)
            observedAnswerSignature = currentAnswerSignature
        }
        .onChange(of: isPlainSearchPage, initial: true) { _, plain in
            if !plain {
                citations.cancel()
                pendingConsent = nil
                stopSummaryReadyAffordance()
            }
            onSearchPageChange(plain)
        }
        .onChange(of: isActive) { _, active in
            if active {
                reactivateSearchSurface()
            } else {
                queryFocused = false
                archiveFilterFocused = false
                focusedRowID = nil
                abandonPendingConsent()
                pauseWebWork()
                pauseAutoSearch()
                clearTransientSurfaceState()
                onSummaryReadyChange(false)
            }
        }
        .onChange(of: model.query) { _, newValue in
            inputRevision &+= 1
            pendingConsent = nil
            pendingAnchorSnapshot = nil
            stopSummaryReadyAffordance()
            model.workspaceResults = []
            model.workspaceSubjectTitles = [:]
            model.workspaceActiveResearchRuns = []
            workspaceMetadata = [:]
            workspacePartialResults = []
            workspaceTruncated = false
            keyboardSelectionActive = false
            showAllWeb = false
            showAllPrimary = false
            showPartial = false
            showResearchDisclosure = false
            insightExpanded = false
            selectedID = nil
            focusedRowID = nil
            hoveredID = nil
            skipNextAnchorCapture = true
            refreshLocalResults()
            handleQueryChange(newValue)
            scrollToTop(animated: false)
        }
        .task(id: model.query) {
            await loadWorkspaceResults()
        }
        .onChange(of: archiveController.entries) { _, _ in
            refreshLocalResults()
        }
        // The corpus keeps changing while the rail is open (a refresh lands, or
        // the reader returns from an article). Read state, dates and history
        // rows must follow it instead of showing the state from first open.
        .onChange(of: activeNewsItems) { _, _ in
            refreshLocalResults()
        }
        .onChange(of: readingHistory) { _, _ in
            refreshLocalResults()
        }
        .onChange(of: model.presentationRevision) { _, _ in
            pruneKeyboardSelection()
        }
        .onChange(of: researchReadingEnabled) { _, _ in
            refreshLocalResults()
        }
        .onChange(of: surface) { _, newSurface in
            guard QuickSearchRouting.usesLegacySurfaces else { return }
            if newSurface == .local {
                refreshLocalResults()
                Task { await loadWorkspaceResults() }
            }
            if newSurface == .ai { aiModel.present() }
            queryFocused = newSurface != .ai
        }
    }

    // MARK: - Unified surface

    private var unifiedBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let selectedArchiveEntry {
                archiveReplay(selectedArchiveEntry)
            } else if archiveOpen {
                unifiedArchiveBrowser
            } else if aiExpanded {
                unifiedAILayer
            } else {
                unifiedSearch
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
        .background(escapeButton)
    }

    private var unifiedSearch: some View {
        let rows = currentRows()
        let input = feedbackInput(rows: rows)
        let feedback = ReaderSearchFeedback.resolve(input)
        return VStack(alignment: .leading, spacing: 0) {
            searchBar(input: input)
                .frame(height: ReaderSearchMetrics.searchFieldHeight)
            resultsList(rows: rows, input: input, feedback: feedback)
                .padding(.top, ReaderSearchMetrics.bottomInset)
                .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
        .background(webShortcutButton(input: input))
    }

    private var isAutoBusy: Bool {
        autoSearch.isRunning || autoSearch.isRetryingSummary
    }

    // MARK: - Search field and submit control

    private var fieldShape: some InsettableShape {
        EditorialSurfaceShape(
            cornerRadius: ReaderSearchMetrics.searchFieldCornerRadius,
            isRetro: isRetro
        )
    }

    private var fieldFill: Color {
        if isRetro { return RetroEditorialTokens.raisedPaper }
        if increasedContrast || reduceTransparency {
            return Color(nsColor: .controlBackgroundColor)
        }
        return Color(nsColor: .controlBackgroundColor)
            .opacity(colorScheme == .dark ? 0.86 : 0.92)
    }

    private var fieldRestingBorder: Color {
        if isRetro { return RetroEditorialTokens.rule.opacity(0.55) }
        if increasedContrast { return Color(nsColor: .labelColor).opacity(0.55) }
        return Color(nsColor: .separatorColor).opacity(0.62)
    }

    private var fieldFocusRing: Color {
        if isRetro { return RetroEditorialTokens.brick }
        if increasedContrast { return Color(nsColor: .labelColor) }
        return Color(nsColor: .controlAccentColor)
    }

    private func searchBar(input: ReaderSearchFeedback.Input) -> some View {
        let arrowEnabled = submitArrowEnabled(input: input)
        return HStack(spacing: ReaderSearchMetrics.searchFieldControlGap) {
            QuickSearchInput(
                text: $model.query,
                placeholder: ReaderSearchFeedbackCopy.placeholder(language),
                accessibilityLabel: L10n.string("reader.quickSearch.query", language: language),
                help: L10n.string("reader.quickSearch.keyboardHint", language: language),
                focusRequest: focusRequest,
                isFocused: isActive && isPlainSearchPage,
                onSubmit: handlePrimarySubmit,
                onWebSubmit: handleExplicitSubmit,
                onMoveSelection: moveSelection,
                onEscape: handleEscape,
                onCompositionChange: { composing in
                    if isComposing != composing { isComposing = composing }
                },
                onFocusChange: { focused in
                    if editorFocused != focused { editorFocused = focused }
                },
                reference: searchField
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if settings.readerAutoSearchConsent != .off {
                QuickSearchSubmitArrow(
                    isBusy: isAutoBusy,
                    isEnabled: arrowEnabled,
                    language: language,
                    helpText: submitArrowHelp(input: input),
                    action: handleSubmitArrow
                )
                .frame(
                    width: ReaderSearchMetrics.submitHitSize,
                    height: ReaderSearchMetrics.submitHitSize
                )
            }
        }
        .padding(.trailing, ReaderSearchMetrics.submitTrailingInset)
        .frame(height: ReaderSearchMetrics.searchFieldHeight)
        .background(fieldFill, in: fieldShape)
        .overlay {
            fieldShape
                .strokeBorder(fieldRestingBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay {
            if editorFocused && isActive && isPlainSearchPage {
                fieldShape
                    .strokeBorder(fieldFocusRing, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: editorFocused)
    }

    private func submitArrowEnabled(input: ReaderSearchFeedback.Input) -> Bool {
        if isComposing { return false }
        if isAutoBusy { return true }
        guard !trimmedQuery.isEmpty else { return false }
        if input.restriction != nil { return false }
        if settings.readerAutoSearchConsent == .off || settings.readerAutoSearchConsent == .localOnly {
            return false
        }
        if autoSearch.isCurrentQuery(trimmedQuery) {
            if autoSearch.phase == .localOnly {
                switch autoSearch.localOnlyReason {
                case .automaticBudgetUnavailable, .automaticQuotaUnavailable, .noProviders:
                    return false
                default:
                    break
                }
            }
            if autoSearch.notes.contains(.automaticBudgetUnavailable)
                || autoSearch.notes.contains(.automaticQuotaUnavailable) {
                return false
            }
        }
        return true
    }

    private func submitArrowHelp(input: ReaderSearchFeedback.Input) -> String {
        if isAutoBusy { return ReaderSearchFeedbackCopy.cancelTitle(language) }
        return ReaderSearchFeedbackCopy.submitHelp(input: input, language: language)
    }

    /// One gesture for the single search path: run the same automatic session
    /// as Return, or stop the run without discarding what has already arrived.
    private func handleSubmitArrow() {
        guard !searchField.hasMarkedText, !isComposing else { return }
        if isAutoBusy {
            stopSummaryReadyAffordance()
            autoSearch.cancel(preserveResults: true)
            requestFieldFocus()
        } else {
            submitAutoSearch()
        }
    }

    private func toggleAutoSearch() {
        handleSubmitArrow()
    }

    // MARK: - Single feedback slot

    private func feedbackInput(rows: ReaderSearchRows) -> ReaderSearchFeedback.Input {
        let trimmed = trimmedQuery
        let isPrivate = privateReadingContext
        let restriction = ReaderAutoSearchIntentDetector.liveRestriction(
            query: trimmed,
            isPrivate: isPrivate,
            isOnline: networkOnline
        )
        let verified = autoSearch.verifiedPoints
        let webVisible = autoSearch.showsResults(for: trimmed) && liveExternalDisplayAllowed
        var input = ReaderSearchFeedback.Input()
        input.isEmpty = trimmed.isEmpty
        input.isComposing = isComposing
        input.isCurrent = autoSearch.query.isEmpty || autoSearch.isCurrentQuery(trimmed)
        input.isActive = isActive && isPlainSearchPage
        if keyboardSelectionActive, let selectedID, rows.row(id: selectedID) != nil {
            input.hasSelection = true
        }
        input.isQuestion = Self.looksLikeQuestion(trimmed)
        input.consent = settings.readerAutoSearchConsent
        input.restriction = restriction
        input.needsConsent = autoSearch.needsConsent
        input.canSummarize = ReaderAutoSearchRuntime.summaryBlock(for: settings) == nil
        input.isPrivateContext = isPrivate
        input.phase = autoSearch.phase
        input.stage = autoSearch.stage
        input.deliveryStage = autoSearch.deliveryStage
        input.isRetrying = autoSearch.isRetryingSummary
        input.hasAnswer = !verified.isEmpty
        input.hasWebRows = webVisible && !autoSearch.candidates.isEmpty
        input.hasResults = !(rows.primary.isEmpty && rows.research.isEmpty && rows.partial.isEmpty)
        input.outcome = autoSearch.summaryOutcome
        input.reason = autoSearch.reason
        input.notes = autoSearch.notes
        // Provider id + fixed reason only; no query text, URL or raw response.
        input.providerFailures = autoSearch.failures
        input.canRetry = autoSearch.canRetrySummary
        input.localOnlyReason = autoSearch.localOnlyReason
        input.failureCode = autoSearch.failure?.code
        input.summaryIssue = mappedSummaryIssue
        return input
    }

    /// Only fixed app-owned failure codes leave the session. Raw provider
    /// messages, URLs and arbitrary error strings never reach the view.
    private var mappedSummaryIssue: SummaryIssue? {
        guard let failure = autoSearch.summaryFailure else { return nil }
        switch failure.code {
        case "no_key": return .missingCredential
        case "no_model": return .missingModel
        case "configuration_changed", "authorization_changed": return .identityChanged
        case "quota": return .quota
        case "dispatch_ceiling": return .dispatchLimit
        case "http_401", "http_403": return .httpRejected
        case "http_400", "http_404", "http_405", "http_415", "http_422":
            return .requestRejected
        case "protocol": return .protocolViolation
        default: return nil
        }
    }

    /// Whether the reader phrased this as a question or explicit request. The
    /// intent's route cannot stand in for this: ordinary topics also take the
    /// automatic path, but must not get a no-increment notice.
    private static func looksLikeQuestion(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("?") || trimmed.contains("？") { return true }
        let hasChineseQuestion = [
            "为什么", "为何", "怎么", "如何", "哪些", "哪个", "什么",
            "是否", "能否", "可否", "多少", "多久", "何时", "哪里", "哪儿",
            "谁", "吗", "呢", "请问", "帮我", "请帮", "查一下", "告诉我",
            "解释", "比较", "对比", "总结一下", "有没有", "是不是", "能不能",
            "可不可以", "值得", "区别", "原因",
        ].contains { trimmed.contains($0) }
        if hasChineseQuestion { return true }
        let lowered = trimmed.lowercased()
        let pattern = #"(?:^|[^a-z])(?:why|how|what|when|where|which|who|whom|whose|is|are|was|were|do|does|did|can|could|should|would|will|has|have|explain|compare|summari[sz]e|tell me|find|look up|guide|steps)(?:[^a-z]|$)"#
        return lowered.range(of: pattern, options: .regularExpression) != nil
    }

    @ViewBuilder
    private func feedbackSlot(
        rows: ReaderSearchRows,
        input: ReaderSearchFeedback.Input,
        feedback: ReaderSearchFeedback
    ) -> some View {
        switch feedback {
        case .none:
            EmptyView()
        case .hint:
            feedbackStatusRow(
                text: ReaderSearchFeedbackCopy.text(for: feedback, input: input, language: language),
                showsRule: true
            )
        case .consent:
            feedbackConsentRow()
        case .progress(let progress):
            if progress == .summary || progress == .supplement || progress == .verify {
                insightCard(delivery: insightDelivery(for: feedback))
            } else {
                feedbackStatusRow(
                    text: ReaderSearchFeedbackCopy.text(for: feedback, input: input, language: language),
                    showsRule: true
                )
            }
        case .answer:
            insightCard(delivery: .complete)
        case .notice(let message, let action):
            feedbackNoticeRow(message: message, action: action, input: input)
        }
    }

    private func insightDelivery(for feedback: ReaderSearchFeedback) -> ReaderSearchInsightCard.Delivery {
        if case .answer = feedback { return .complete }
        if case .progress(let progress) = feedback,
           progress == .summary || progress == .supplement || progress == .verify {
            let verified = autoSearch.verifiedPoints
            if !verified.isEmpty {
                return .verifiedPrefix(verified)
            }
            if let stage = autoSearch.deliveryStage {
                return .progress(stage)
            }
            return .progress(.generating)
        }
        return .complete
    }

    private func insightSources() -> [AISearchSource] {
        if let summary = autoSearch.summary, !summary.sources.isEmpty {
            return summary.sources
        }
        return autoSearch.summaryEvidence?.sources ?? []
    }

    private var citationAnswer: ReaderCitationNavigation.Answer {
        .init(query: model.query, points: autoSearch.verifiedPoints, sources: insightSources())
    }

    private func insightCard(delivery: ReaderSearchInsightCard.Delivery) -> some View {
        let missingExtension: String? = {
            guard case .complete = delivery,
                  autoSearch.summary?.notes.contains(.missingExtension) == true else { return nil }
            return L10n.string("reader.quickSearch.auto.summary.missingExtension", language: language)
        }()
        let answer = citationAnswer
        return ReaderSearchInsightCard(
            points: answer.points,
            sources: answer.sources,
            language: language,
            expanded: insightExpanded,
            onToggleQuotes: {
                guard case .complete = delivery else { return }
                withAnimation(sectionMotion) {
                    insightExpanded.toggle()
                }
            },
            onOpenSource: onOpenSource,
            returnToSummaryRequest: returnToSummaryRequest,
            delivery: delivery,
            limitationText: missingExtension,
            navigation: citations,
            onCitation: { target in
                guard case .complete = delivery, isActive, isPlainSearchPage,
                      !scrollTracker.isDragging, answer == citationAnswer else { return }
                pendingAnchorSnapshot = nil
                stopSummaryReadyAffordance()
                citations.reveal(target, at: scrollTracker.currentY, in: answer)
            }
        )
        .transition(.opacity)
        .animation(citations.ownsScroll ? nil : sectionMotion, value: insightExpanded)
    }

    private var feedbackMutedColor: Color {
        if isRetro { return RetroEditorialTokens.fadedInk }
        return Color(nsColor: .secondaryLabelColor)
    }

    private var feedbackRuleColor: Color {
        if isRetro { return RetroEditorialTokens.rule.opacity(0.32) }
        return Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.5 : 0.45)
    }

    private var feedbackAccentColor: Color {
        if isRetro { return RetroEditorialTokens.brick }
        return Color(nsColor: .controlAccentColor)
    }

    private func feedbackStatusRow(text: String, showsRule: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(text)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(feedbackMutedColor)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: ReaderSearchMetrics.statusRowMinHeight, alignment: .leading)
        .overlay(alignment: .bottom) {
            if showsRule {
                Rectangle()
                    .fill(feedbackRuleColor)
                    .frame(height: 1)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private func feedbackNoticeRow(
        message: ReaderSearchFeedback.Message,
        action: ReaderSearchFeedback.Action?,
        input: ReaderSearchFeedback.Input
    ) -> some View {
        let text = ReaderSearchFeedbackCopy.text(for: message, input: input, language: language)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(feedbackMutedColor)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if let action {
                Button {
                    handleFeedbackAction(action, message: message)
                } label: {
                    Text(ReaderSearchFeedbackCopy.actionTitle(for: action, language: language))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(feedbackAccentColor)
                        .padding(.horizontal, 4)
                        .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(isComposing)
                .accessibilityLabel(ReaderSearchFeedbackCopy.actionTitle(for: action, language: language))
            }
        }
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: ReaderSearchMetrics.statusRowMinHeight, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(feedbackRuleColor)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: action == nil ? .ignore : .contain)
        .accessibilityLabel(text)
    }

    private func feedbackConsentRow() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ReaderSearchFeedbackCopy.consentTitle(language))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isRetro ? RetroEditorialTokens.ink : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(ReaderSearchFeedbackCopy.consentBody(language))
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(feedbackMutedColor)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(ReaderSearchFeedbackCopy.consentLocalOnlyTitle(language)) {
                    resolvePendingConsent(allowWeb: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
                .contentShape(Rectangle())
                .disabled(isComposing || !isActive)
                .accessibilityLabel(ReaderSearchFeedbackCopy.consentLocalOnlyTitle(language))

                Button(ReaderSearchFeedbackCopy.consentAllowTitle(language)) {
                    resolvePendingConsent(allowWeb: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
                .contentShape(Rectangle())
                .disabled(isComposing || !isActive)
                .accessibilityLabel(ReaderSearchFeedbackCopy.consentAllowTitle(language))

                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(feedbackRuleColor)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ReaderSearchFeedbackCopy.consentTitle(language))
    }

    private func openAISettings(_ page: AITab.Page) {
        if let onOpenAISettingsPage {
            onOpenAISettingsPage(page)
        } else {
            onConfigureAI()
        }
    }

    private func handleFeedbackAction(
        _ action: ReaderSearchFeedback.Action,
        message: ReaderSearchFeedback.Message? = nil
    ) {
        switch action {
        case .retrySummary:
            retrySummaryFromUI()
        case .searchAgain:
            submitAutoSearch()
        case .settings:
            // Model/key failures stay on connection; side-window consent is
            // on features; provider/source settings live on research.
            switch message {
            case .noProvider:
                openAISettings(.research)
            case .localSearchOnly:
                openAISettings(.features)
            default:
                openAISettings(.connection)
            }
        }
    }

    private func retrySummaryFromUI() {
        guard !searchField.hasMarkedText, !isComposing,
              isActive, isPlainSearchPage,
              !trimmedQuery.isEmpty,
              autoSearch.isCurrentQuery(trimmedQuery),
              autoSearch.phase == .completed,
              autoSearch.canRetrySummary,
              !autoSearch.isRunning,
              !autoSearch.isRetryingSummary,
              ReaderAutoSearchIntentDetector.liveRestriction(
                query: trimmedQuery,
                isPrivate: privateReadingContext,
                isOnline: networkOnline
              ) == nil
        else {
            requestFieldFocus()
            return
        }
        insightExpanded = false
        pendingSummaryReadyCheck = false
        _ = autoSearch.retrySummary(
            settings: settings,
            isPrivate: privateReadingContext
        )
        requestFieldFocus()
    }

    private func resolvePendingConsent(allowWeb: Bool) {
        guard !searchField.hasMarkedText, !isComposing,
              isActive, isPlainSearchPage,
              let pending = pendingConsent,
              pending.inputRevision == inputRevision,
              pending.query == trimmedQuery,
              pending.queryIdentity == Self.queryIdentity(trimmedQuery),
              autoSearch.isCurrentQuery(trimmedQuery),
              autoSearch.needsConsent,
              autoSearch.revision == pending.sessionRevision,
              settings.readerAutoSearchConsent == .notAsked,
              ReaderAutoSearchIntentDetector.liveRestriction(
                query: trimmedQuery,
                isPrivate: privateReadingContext,
                isOnline: networkOnline
              ) == nil
        else {
            requestFieldFocus()
            return
        }
        // Consume before writing the preference: the callback can only act
        // once even if a settings observation fires synchronously.
        pendingConsent = nil
        let query = trimmedQuery
        if allowWeb {
            settings.readerAutoSearchConsent = .granted
            guard ReaderAutoSearchIntentDetector.liveRestriction(
                query: query,
                isPrivate: privateReadingContext,
                isOnline: networkOnline
            ) == nil,
                  !isComposing,
                  isActive,
                  isPlainSearchPage,
                  trimmedQuery == query
            else {
                requestFieldFocus()
                return
            }
            insightExpanded = false
            autoSearch.submit(
                query: query,
                settings: settings,
                isPrivate: privateReadingContext,
                localResults: autoSearchLocalResults()
            )
        } else {
            settings.readerAutoSearchConsent = .localOnly
            autoSearch.reset()
        }
        requestFieldFocus()
    }

    private func feedbackAnnouncement(
        _ feedback: ReaderSearchFeedback,
        input: ReaderSearchFeedback.Input
    ) -> String {
        switch feedback {
        case .none:
            return ""
        case .answer:
            return L10n.string("reader.quickSearch.auto.summary.title", language: language)
        default:
            return ReaderSearchFeedbackCopy.text(for: feedback, input: input, language: language)
        }
    }

    private static func queryIdentity(_ value: String) -> String {
        value
            .folding(
                options: [.widthInsensitive, .caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// The rows on screen belong to the query in the field.
    private var localResultsAreCurrent: Bool {
        model.localSnapshotIsCurrent && !model.isLocalBuildPending
    }

    /// The active scope in words. A filled filter icon alone does not tell the
    /// reader *what* is being hidden.
    private var scopeSummaryText: String {
        var parts: [String] = []
        if case let .source(source) = model.sourceFilter {
            parts.append(sourceLabel(source))
        }
        switch model.readFilter {
        case .all: break
        case .unread: parts.append(L10n.string("reader.quickSearch.filter.unread", language: language))
        case .read: parts.append(L10n.string("reader.quickSearch.filter.readDone", language: language))
        }
        switch model.dateFilter {
        case .all: break
        case .day: parts.append(L10n.string("reader.quickSearch.filter.date.day", language: language))
        case .week: parts.append(L10n.string("reader.quickSearch.filter.date.week", language: language))
        case .month: parts.append(L10n.string("reader.quickSearch.filter.date.month", language: language))
        case .year: parts.append(L10n.string("reader.quickSearch.filter.date.year", language: language))
        }
        if model.sort != .relevance {
            parts.append(L10n.string("reader.quickSearch.filter.newest", language: language))
        }
        return parts.joined(separator: " · ")
    }

    private var scopeSummary: some View {
        HStack(spacing: 5) {
            Text(scopeSummaryText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(scopeSummaryText)
                .accessibilityLabel(
                    L10n.string("reader.quickSearch.scope.local", language: language)
                        + ": " + scopeSummaryText
                )
            Spacer(minLength: 0)
            Button {
                resetFilters()
            } label: {
                Text(L10n.string("reader.quickSearch.filter.reset", language: language))
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.string("reader.quickSearch.filter.reset", language: language))
        }
        .padding(.leading, 2)
    }

    /// Filters stay reachable even when no primary local row survives them.
    /// The row carries no empty-state copy of its own, so the single empty
    /// message below remains the only one.
    private var localFilterControls: some View {
        HStack(spacing: 6) {
            if hasActiveLocalFilter {
                scopeSummary
            } else {
                Spacer(minLength: 0)
            }
            filterMenu
        }
        .padding(.top, 2)
    }

    private static let scrollSpace = "reader.search.scroll"

    /// The view never renders external rows for a query that the live
    /// restriction/consent state no longer permits. The session owns actual
    /// invalidation and cancellation; this gate prevents a stale frame from
    /// flashing old content before that update lands.
    private var liveExternalDisplayAllowed: Bool {
        guard settings.readerAutoSearchConsent == .granted else { return false }
        return ReaderAutoSearchIntentDetector.liveRestriction(
            query: trimmedQuery,
            isPrivate: privateReadingContext,
            isOnline: networkOnline
        ) == nil
    }

    private func currentRows() -> ReaderSearchRows {
        composedRows()
    }

    private func composedRows(
        expanded: Bool? = nil,
        researchOpen: Bool? = nil,
        partialOpen: Bool? = nil
    ) -> ReaderSearchRows {
        let webCurrent = autoSearch.showsResults(for: trimmedQuery) && liveExternalDisplayAllowed
        return ReaderSearchRows.compose(
            local: model.localSnapshot,
            localIsCurrent: localResultsAreCurrent,
            web: autoSearch.candidates,
            webIsCurrent: webCurrent,
            expanded: expanded ?? showAllPrimary,
            researchOpen: researchOpen ?? showsExpandedResearch,
            partialOpen: partialOpen ?? showsExpandedPartials
        )
    }

    private var currentAnswerSignature: String {
        guard autoSearch.phase == .completed, !autoSearch.verifiedPoints.isEmpty else { return "" }
        let points = autoSearch.verifiedPoints
            .map { "\($0.id):\($0.text)" }
            .joined(separator: ",")
        let stamp = autoSearch.summary?.generatedAt.timeIntervalSince1970 ?? 0
        return "\(stamp)|\(points)"
    }

    /// Layout identity that does not require composing the row list on every
    /// body evaluation. It covers batch/summary insertions, expansion state
    /// and feedback slot height so the reading anchor reacts exactly once per
    /// actual layout change.
    private var currentLayoutSignature: String {
        let phase: String
        switch autoSearch.phase {
        case .idle: phase = "idle"
        case .running: phase = "running"
        case .completed: phase = "completed"
        case .localOnly: phase = "localOnly"
        case .cancelled: phase = "cancelled"
        case .invalidated: phase = "invalidated"
        case .failed: phase = "failed"
        }
        let delivery: String
        if let stage = autoSearch.deliveryStage { delivery = String(describing: stage) } else { delivery = "-" }
        let candidateIDs = autoSearch.candidates.map(\.id).joined(separator: ",")
        let pointText = autoSearch.verifiedPoints.map { "\($0.id):\($0.text)" }.joined(separator: "§")
        let notes = autoSearch.notes.map(\.rawValue).joined(separator: ",")
        return [
            String(model.presentationRevision),
            String(autoSearch.revision),
            isComposing ? "1" : "0",
            isActive ? "1" : "0",
            autoSearch.query,
            trimmedQuery,
            candidateIDs,
            phase,
            String(describing: autoSearch.stage),
            delivery,
            String(describing: autoSearch.summaryOutcome),
            notes,
            autoSearch.summary?.generatedAt.timeIntervalSince1970.description ?? "-",
            pointText,
            showAllPrimary ? "1" : "0",
            showPartial ? "1" : "0",
            showResearchDisclosure ? "1" : "0",
            insightExpanded ? "1" : "0",
            hasActiveLocalFilter ? "1" : "0",
            autoSearch.isRetryingSummary ? "1" : "0",
            autoSearch.needsConsent ? "1" : "0",
            String(describing: settings.readerAutoSearchConsent),
            String(describing: ReaderAutoSearchRuntime.summaryBlock(for: settings)),
            String(describing: ReaderAutoSearchIntentDetector.liveRestriction(
                query: trimmedQuery,
                isPrivate: privateReadingContext,
                isOnline: networkOnline
            )),
        ].joined(separator: "|")
    }

    private func resultsList(
        rows: ReaderSearchRows,
        input: ReaderSearchFeedback.Input,
        feedback: ReaderSearchFeedback
    ) -> some View {
        let answer: ReaderCitationNavigation.Answer? = {
            guard case .answer = feedback, isActive, isPlainSearchPage else { return nil }
            return citationAnswer
        }()
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                feedbackSlot(rows: rows, input: input, feedback: feedback)

                if !trimmedQuery.isEmpty {
                    listHeader(rows: rows, input: input)
                    if hasActiveLocalFilter {
                        unifiedFilterScopeRow()
                    }
                }

                if !trimmedQuery.isEmpty, !localResultsAreCurrent {
                    localLoadingRow
                }
                if localResultsAreCurrent {
                    let displayedPrimary = Array(rows.visible.prefix(rows.visiblePrimaryCount))
                    ForEach(displayedPrimary) { row in
                        projectedRow(row)
                    }
                    if rows.moreCount > 0 {
                        showMoreButton(expanded: showAllPrimary, hiddenCount: rows.moreCount) {
                            togglePrimaryExpansion()
                        }
                    }
                    if !rows.research.isEmpty {
                        projectedResearchHeader(rows: rows)
                        if showsExpandedResearch {
                            ForEach(rows.research) { row in
                                projectedRow(row)
                            }
                        }
                    }
                    if !rows.partial.isEmpty {
                        projectedPartialHeader(rows: rows)
                        if showsExpandedPartials {
                            ForEach(rows.partial) { row in
                                projectedRow(row)
                            }
                        }
                    }
                    if !researchReadingEnabled,
                       model.workspaceResults.contains(where: \.isResearchMatch) {
                        Label(
                            L10n.string("reader.quickSearch.researchOff", language: language),
                            systemImage: "eye.slash"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2)
                        .padding(.top, 4)
                    }
                    if model.isLocalTruncated {
                        Text(L10n.string("reader.quickSearch.truncated", language: language))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 2)
                            .padding(.top, 4)
                    }
                    if model.localCoverage.workspaceTruncated {
                        Label(
                            L10n.string("reader.quickSearch.workspaceTruncated", language: language),
                            systemImage: "info.circle"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)
                        .padding(.top, 4)
                    }
                }

                if shouldShowUnifiedEmptyState(rows: rows, feedback: feedback) {
                    unifiedEmptyState(
                        title: L10n.string("reader.quickSearch.emptyTitle", language: language),
                        message: hasActiveLocalFilter
                            ? L10n.string("reader.quickSearch.filter.empty", language: language)
                            : L10n.string("reader.quickSearch.emptyHint", language: language),
                        systemImage: "doc.text.magnifyingglass"
                    )
                }
            }
            .padding(.vertical, 2)
            .scrollTargetLayout()
        }
        .coordinateSpace(name: Self.scrollSpace)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: ReaderSearchScrollMetrics.self) { geometry in
            let y = max(0, geometry.contentOffset.y)
            let maxY = max(0, geometry.contentSize.height - geometry.containerSize.height)
            return ReaderSearchScrollMetrics(y: y, maxY: maxY, viewportHeight: geometry.containerSize.height)
        } action: { old, new in
            scrollTracker.updateScroll(
                y: new.y,
                maxY: new.maxY,
                viewportHeight: new.viewportHeight,
                oldY: old.y,
                hasPendingAnchor: pendingAnchorSnapshot != nil
            )
            if new.y <= ReaderSearchAnchorPolicy.topTolerance {
                if summaryReadyOffered {
                    summaryReadyOffered = false
                    onSummaryReadyChange(false)
                }
            }
        }
        .onScrollPhaseChange { _, phase in
            let active = phase == .tracking || phase == .interacting
            if active { citations.interrupt() }
            scrollTracker.setDragging(active, hasPendingAnchor: pendingAnchorSnapshot != nil)
        }
        .modifier(ReaderCitationScroll(navigation: citations, answer: answer, position: $scrollPosition))
        .onChange(of: citations.pending) { _, request in
            if request != nil { pendingAnchorSnapshot = nil }
        }
        .mask { resultsFadeMask }
        .frame(
            maxWidth: .infinity,
            minHeight: fillsAvailableHeight ? nil : 160,
            maxHeight: fillsAvailableHeight ? .infinity : 470
        )
        .onChange(of: selectedID) { _, newValue in
            guard keyboardSelectionActive, let newValue else { return }
            let visible = scrollTracker.isRowVisible(newValue, viewportHeight: scrollTracker.viewportHeight)
            guard ReaderSearchAnchorPolicy.shouldScrollSelectionIntoView(
                keyboardInitiated: true,
                isVisibleInViewport: visible
            ) else { return }
            let motion = reduceMotion ? nil : Animation.easeInOut(duration: 0.12)
            withAnimation(motion) {
                scrollPosition.scrollTo(id: newValue, anchor: .center)
            }
        }
        .onChange(of: feedback) { old, new in
            guard old != new else { return }
            let text = feedbackAnnouncement(new, input: input)
            guard !text.isEmpty, text != lastAnnouncedFeedback else { return }
            lastAnnouncedFeedback = text
            AccessibilityNotification.Announcement(text).post()
        }
        .onAppear {
            if lastAnnouncedFeedback.isEmpty {
                lastAnnouncedFeedback = feedbackAnnouncement(feedback, input: input)
            }
        }
    }

    private func shouldShowUnifiedEmptyState(
        rows: ReaderSearchRows,
        feedback: ReaderSearchFeedback
    ) -> Bool {
        guard case .none = feedback else { return false }
        return !trimmedQuery.isEmpty
            && localResultsAreCurrent
            && rows.primary.isEmpty
            && rows.research.isEmpty
            && rows.partial.isEmpty
            && !model.isSearching
            && !model.webStartPending
            && !autoSearch.isRunning
            && !autoSearch.isRetryingSummary
            && !model.localCoverage.workspaceTruncated
    }

    private func listHeader(rows: ReaderSearchRows, input: ReaderSearchFeedback.Input) -> some View {
        let searchMode = input.consent == .granted
            && input.restriction == nil
            && autoSearch.showsResults(for: trimmedQuery)
            && autoSearch.phase != .localOnly
        let title: String
        if rows.primary.isEmpty {
            // No rows: keep the scope honest. An active web search says
            // "Search results · 0"; local-only search says "Local results · 0".
            let key = searchMode
                ? "reader.quickSearch.section.results"
                : "reader.quickSearch.section.localResults"
            title = L10n.string(key, language: language)
        } else {
            var hasWeb = false
            var hasLocal = false
            for row in rows.primary {
                switch row.payload {
                case .web(_, let local):
                    hasWeb = true
                    if local != nil { hasLocal = true }
                case .local:
                    hasLocal = true
                case .research:
                    continue
                }
            }
            let key: String
            if hasWeb && hasLocal {
                key = "reader.quickSearch.section.results"
            } else if hasWeb {
                key = "reader.quickSearch.section.webResults"
            } else {
                key = "reader.quickSearch.section.localResults"
            }
            title = L10n.string(key, language: language)
        }
        // Zero-row titles stay hidden while a local build or a web search is
        // still loading; real primary rows still show their deduplicated count
        // and the filter control stays available.
        let isLoading = !localResultsAreCurrent || autoSearch.isRunning || autoSearch.isRetryingSummary
        let showsTitle = !rows.primary.isEmpty || !isLoading
        return HStack(spacing: 8) {
            if showsTitle {
                Text(verbatim: "\(title) · \(rows.primary.count)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(feedbackMutedColor)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            filterMenu
        }
        .frame(minHeight: 32)
    }

    private func unifiedFilterScopeRow() -> some View {
        let text = scopeSummaryText
        return HStack(spacing: 8) {
            Text(verbatim: text)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(feedbackMutedColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
                .accessibilityLabel(
                    L10n.string("reader.quickSearch.scope.local", language: language) + ": " + text
                )
            Spacer(minLength: 0)
            Button {
                resetFilters()
            } label: {
                Text(L10n.string("reader.quickSearch.filter.reset", language: language))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(feedbackAccentColor)
                    .padding(.horizontal, 4)
                    .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(L10n.string("reader.quickSearch.filter.reset", language: language))
        }
        .frame(minHeight: 28)
    }

    private func togglePrimaryExpansion() {
        skipNextAnchorCapture = true
        withAnimation(sectionMotion) {
            showAllPrimary.toggle()
        }
    }

    private func projectedResearchHeader(rows: ReaderSearchRows) -> some View {
        let count = rows.research.count
        return Button {
            skipNextAnchorCapture = true
            showResearchDisclosure.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: showsExpandedResearch ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .accessibilityHidden(true)
                Text(verbatim: "\(L10n.string("reader.quickSearch.workspaceSection", language: language)) · \(count)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(feedbackMutedColor)
                if researchActiveRunCount > 0 {
                    HStack(spacing: 3) {
                        ProgressView().controlSize(.mini)
                        Text(L10n.string(
                            "reader.quickSearch.research.live",
                            language: language,
                            researchActiveRunCount
                        ))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(feedbackMutedColor)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
        .accessibilityLabel(projectedResearchAccessibilityLabel(count: count))
        .accessibilityHint(L10n.string("reader.quickSearch.research.hint", language: language))
    }

    private func projectedResearchAccessibilityLabel(count: Int) -> String {
        var label = "\(L10n.string("reader.quickSearch.workspaceSection", language: language)) \(count)"
        if researchActiveRunCount > 0 {
            label += ", " + L10n.string(
                "reader.quickSearch.research.live",
                language: language,
                researchActiveRunCount
            )
        }
        return label
    }

    private func projectedPartialHeader(rows: ReaderSearchRows) -> some View {
        let count = rows.partial.count
        if !hasAnyLocalPrimary {
            return AnyView(sectionHeader(
                L10n.string("reader.quickSearch.section.partial.title", language: language),
                count: count
            ))
        }
        return AnyView(
            Button {
                skipNextAnchorCapture = true
                showPartial.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showsExpandedPartials ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .accessibilityHidden(true)
                    Text(L10n.string(
                        "reader.quickSearch.section.partial",
                        language: language,
                        count
                    ))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(feedbackMutedColor)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityLabel(L10n.string(
                "reader.quickSearch.section.partial",
                language: language,
                count
            ))
            .accessibilityHint(L10n.string("reader.quickSearch.section.partial.hint", language: language))
        )
    }

    private func activateRow(id: String) {
        let rows = currentRows()
        guard let row = rows.row(id: id) else {
            pruneKeyboardSelection()
            return
        }
        selectedID = id
        keyboardSelectionActive = false
        switch row.payload {
        case .web(let candidate, _):
            guard let destination = Self.allowedReaderURL(for: candidate.hit) else { return }
            onOpenResult(destination)
        case .local(let entry):
            activate(entry.result, originRowID: id)
        case .research(let workspace):
            onOpenWorkspaceResult(workspace)
        }
    }

    private func projectedRow(_ row: ReaderSearchRows.Row) -> some View {
        Group {
            switch row.payload {
            case .web(let candidate, let local):
                projectedWebRow(row: row, candidate: candidate, local: local)
            case .local(let entry):
                projectedLocalRow(row: row, entry: entry)
            case .research(let workspace):
                projectedResearchRow(row: row, workspace: workspace)
            }
        }
        .onGeometryChange(for: ReaderSearchRowFrame.self) { proxy in
            let frame = proxy.frame(in: .named("reader.search.scroll"))
            return ReaderSearchRowFrame(minY: frame.minY, maxY: frame.maxY)
        } action: { _, frame in
            scrollTracker.updateFrame(id: row.id, minY: frame.minY, maxY: frame.maxY)
        }
    }

    private func projectedLocalRow(row: ReaderSearchRows.Row, entry: QuickSearchRowEntry) -> some View {
        let result = entry.result
        let presentation = model.presentation(for: result)
        let title = resultTitle(result)
        let destination = Self.allowedReaderURL(for: result)
        let isActionable = destination != nil || isReplayable(result) || workspaceResult(for: result) != nil
        let bodySnippet: String? = presentation?.quality == .bodyPhrase
            ? Self.cleanSnippet(presentation?.snippet, title: title)
            : nil
        let meta = projectedMeta(source: presentation?.sourceName ?? "", date: dateLabel(for: presentation))
        let readState = presentation?.readState ?? .unknown
        let label = projectedAccessibilityLabel(
            title: title,
            snippet: bodySnippet,
            meta: meta,
            readState: readState
        )
        return ZStack(alignment: .bottomTrailing) {
            Button {
                activateRow(id: row.id)
            } label: {
                projectedRowLabel(
                    title: title,
                    snippet: bodySnippet,
                    meta: meta,
                    isSelected: selectedID == row.id,
                    isHovered: hoveredID == row.id,
                    trailingInset: entry.duplicates.isEmpty ? 0 : 62
                )
            }
            .buttonStyle(.plain)
            .disabled(!isActionable)
            .focused($focusedRowID, equals: row.id)
            .accessibilityLabel(label)
            .accessibilityHint(isActionable ? "" : L10n.string("reader.quickSearch.unavailable", language: language))
            .accessibilityAddTraits(selectedID == row.id ? .isSelected : [])
            .contextMenu { rowContextMenu(entry, originRowID: row.id) }

            if !entry.duplicates.isEmpty {
                Menu {
                    ForEach(entry.duplicates) { duplicate in
                        Button(duplicateActionLabel(duplicate)) {
                            selectedID = row.id
                            keyboardSelectionActive = false
                            activate(duplicate, originRowID: row.id)
                        }
                    }
                } label: {
                    Text(L10n.string(
                        "reader.quickSearch.sameItem",
                        language: language,
                        entry.duplicates.count
                    ))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(feedbackMutedColor)
                    .padding(.horizontal, 6)
                    .frame(minHeight: ReaderSearchMetrics.actionMinHitHeight)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, 2)
                .accessibilityLabel(L10n.string(
                    "reader.quickSearch.sameItem.label",
                    language: language,
                    entry.duplicates.count + 1
                ))
            }
        }
        .onHover { hovering in updateHover(row.id, hovering: hovering) }
    }

    private func projectedWebRow(
        row: ReaderSearchRows.Row,
        candidate: QuickSearchWebCandidate,
        local: QuickSearchRowEntry?
    ) -> some View {
        let hit = candidate.hit
        let title = hit.title
        let destination = Self.allowedReaderURL(for: hit)
        let dateText = hit.publishedAt.map {
            Self.dateLabel($0, kind: .published, language: language)
        }
        let meta = projectedMeta(source: hit.domain, date: dateText)
        var readState: QuickSearchReadState = .unknown
        if let local, let presentation = model.presentation(for: local.result) {
            readState = presentation.readState
        }
        let label = projectedAccessibilityLabel(
            title: title,
            snippet: nil,
            meta: meta,
            readState: readState
        )
        return ZStack(alignment: .bottomTrailing) {
            Button {
                activateRow(id: row.id)
            } label: {
                projectedRowLabel(
                    title: title,
                    snippet: nil,
                    meta: meta,
                    isSelected: selectedID == row.id,
                    isHovered: hoveredID == row.id,
                    trailingInset: local == nil ? 0 : 62
                )
            }
            .buttonStyle(.plain)
            .disabled(destination == nil)
            .focused($focusedRowID, equals: row.id)
            .accessibilityLabel(label)
            .accessibilityHint(destination == nil
                ? L10n.string("reader.quickSearch.unavailable", language: language)
                : "")
            .accessibilityAddTraits(selectedID == row.id ? .isSelected : [])
            .contextMenu {
                if let local {
                    localActionMenuContent(entry: local, originRowID: row.id)
                }
                if let url = destination {
                    Button(L10n.string("reader.quickSearch.copyLink", language: language)) {
                        copy(url.absoluteString)
                    }
                }
            }

            if let local {
                Menu {
                    localActionMenuContent(entry: local, originRowID: row.id)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(feedbackMutedColor)
                        .frame(
                            width: ReaderSearchMetrics.actionMinHitHeight,
                            height: ReaderSearchMetrics.actionMinHitHeight
                        )
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, 2)
                .accessibilityLabel(L10n.string("reader.quickSearch.moreActions", language: language))
            }
        }
        .onHover { hovering in updateHover(row.id, hovering: hovering) }
    }

    private func projectedResearchRow(
        row: ReaderSearchRows.Row,
        workspace: WorkspaceSearchResult
    ) -> some View {
        let title = projectedWorkspaceTitle(workspace)
        let kind = resultSubtitle(.workspace(workspace))
        let presentation = model.presentation(for: .workspace(workspace))
        let source = presentation?.sourceName ?? kind
        let meta = projectedMeta(source: source, date: dateLabel(for: presentation))
        let snippetText = Self.cleanSnippet(presentation?.snippet, title: title)
            .flatMap { $0.isEmpty ? nil : $0 }
        let label = projectedAccessibilityLabel(
            title: title,
            snippet: nil,
            meta: meta.isEmpty ? kind : "\(kind), \(meta)",
            readState: .unknown
        )
        return Button {
            activateRow(id: row.id)
        } label: {
            projectedRowLabel(
                title: title,
                snippet: nil,
                meta: meta.isEmpty ? kind : meta,
                isSelected: selectedID == row.id,
                isHovered: hoveredID == row.id,
                trailingInset: 0
            )
        }
        .buttonStyle(.plain)
        .focused($focusedRowID, equals: row.id)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selectedID == row.id ? .isSelected : [])
        .contextMenu {
            Button(L10n.string("reader.quickSearch.openWorkspace", language: language)) {
                activateRow(id: row.id)
            }
        }
        .onHover { hovering in updateHover(row.id, hovering: hovering) }
        .help(snippetText ?? title)
    }

    private func projectedWorkspaceTitle(_ result: WorkspaceSearchResult) -> String {
        switch result {
        case let .subject(_, title, _, _): return title
        case let .report(_, _, title, _, _): return title
        case let .evidence(_, _, title, _, _): return title
        case let .answer(_, query, _, _): return query
        }
    }

    private func projectedMeta(source: String, date: String?) -> String {
        var parts: [String] = []
        if !source.isEmpty { parts.append(source) }
        if let date, !date.isEmpty { parts.append(date) }
        return parts.joined(separator: " · ")
    }

    private func projectedAccessibilityLabel(
        title: String,
        snippet: String?,
        meta: String,
        readState: QuickSearchReadState
    ) -> String {
        var parts: [String] = [title]
        if let snippet, !snippet.isEmpty { parts.append(snippet) }
        if !meta.isEmpty { parts.append(meta) }
        switch readState {
        case .read: parts.append(L10n.string("reader.quickSearch.read", language: language))
        case .unread: parts.append(L10n.string("reader.quickSearch.unread", language: language))
        case .unknown: break
        }
        return parts.joined(separator: ", ")
    }

    private func projectedRowLabel(
        title: String,
        snippet: String?,
        meta: String,
        isSelected: Bool,
        isHovered: Bool,
        trailingInset: CGFloat
    ) -> some View {
        let selectedFill: Color = isRetro
            ? RetroEditorialTokens.brick.opacity(0.14)
            : Color(nsColor: .controlAccentColor).opacity(0.12)
        let hoverFill: Color = isRetro
            ? RetroEditorialTokens.ink.opacity(0.05)
            : Color(nsColor: .labelColor).opacity(0.05)
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
                .font(.system(
                    size: 13,
                    weight: isSelected ? .semibold : .medium,
                    design: isRetro ? .serif : .default
                ))
                .foregroundStyle(isRetro ? RetroEditorialTokens.ink : Color(nsColor: .labelColor))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let snippet, !snippet.isEmpty {
                Text(verbatim: snippet)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(feedbackMutedColor)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
            }
            if !meta.isEmpty || trailingInset > 0 {
                Text(verbatim: meta)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(feedbackMutedColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.trailing, trailingInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .background(
            isSelected ? selectedFill : (isHovered ? hoverFill : Color.clear),
            in: EditorialSurfaceShape(cornerRadius: 8, isRetro: isRetro)
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(feedbackRuleColor.opacity(0.55))
                .frame(height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .animation(reduceMotion ? nil : DashboardMotion.micro, value: isHovered)
        .animation(reduceMotion ? nil : DashboardMotion.micro, value: isSelected)
        .help(title)
    }

    @ViewBuilder
    private func localActionMenuContent(entry: QuickSearchRowEntry, originRowID: String) -> some View {
        Button(duplicateActionLabel(entry.result)) {
            selectedID = originRowID
            keyboardSelectionActive = false
            activate(entry.result, originRowID: originRowID)
        }
        if !entry.duplicates.isEmpty {
            Divider()
            ForEach(entry.duplicates) { duplicate in
                Button(duplicateActionLabel(duplicate)) {
                    selectedID = originRowID
                    keyboardSelectionActive = false
                    activate(duplicate, originRowID: originRowID)
                }
            }
        }
    }

    private func updateHover(_ id: String, hovering: Bool) {
        if hovering {
            hoveredID = id
        } else if hoveredID == id {
            hoveredID = nil
        }
    }

    /// A static top/bottom fade gives the single scroll area depth without a
    /// material or a blur layer. Reduce Transparency keeps solid content.
    @ViewBuilder
    private var resultsFadeMask: some View {
        if reduceTransparency {
            Rectangle().fill(.black)
        } else {
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.clear, .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 7)
                Rectangle().fill(.black)
                LinearGradient(
                    colors: [.black, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 14)
            }
        }
    }

    @ViewBuilder
    private var noResultsBlock: some View {
        if showsNoResultsAtAll {
            unifiedEmptyState(
                title: L10n.string("reader.quickSearch.emptyTitle", language: language),
                message: hasActiveLocalFilter
                    ? L10n.string("reader.quickSearch.filter.empty", language: language)
                    : L10n.string("reader.quickSearch.emptyHint", language: language),
                systemImage: "doc.text.magnifyingglass"
            )
        }
    }

    @ViewBuilder
    private func localSections() -> some View {
        if !localResultsAreCurrent {
            if !trimmedQuery.isEmpty {
                localLoadingRow
            }
        } else {
            let primaryRows = mergedPrimaryRows
            if !primaryRows.isEmpty {
                sectionHeader(
                    L10n.string("reader.quickSearch.section.local", language: language),
                    count: primaryRows.count,
                    showsFilter: true
                )
                if hasActiveLocalFilter {
                    scopeSummary
                }
                ForEach(displayedPrimaryRows(primaryRows)) { entry in
                    localRow(entry)
                }
                if primaryRows.count > Self.primaryPreviewLimit {
                    showMoreButton(
                        expanded: showAllPrimary,
                        hiddenCount: primaryRows.count - Self.primaryPreviewLimit
                    ) {
                        showAllPrimary.toggle()
                    }
                }
            } else if hasActiveLocalFilter
                        || !mergedPartialRows.isEmpty
                        || !researchPrimaryResults.isEmpty {
                // A filter can remove every primary row while partial or
                // workspace rows remain. Keep the filter and its reset
                // reachable instead of trapping the list in an empty scope.
                localFilterControls
            }

            if !researchPrimaryResults.isEmpty {
                researchDisclosure
            }

            if !mergedPartialRows.isEmpty {
                partialHeader
                if showPartial || !hasAnyLocalPrimary {
                    ForEach(mergedPartialRows) { entry in
                        localRow(entry)
                    }
                }
            }

            if !researchReadingEnabled,
               model.workspaceResults.contains(where: \.isResearchMatch) {
                // The filter is silent otherwise: research rows simply vanish
                // and the list looks complete. Say why they are missing.
                Label(
                    L10n.string("reader.quickSearch.researchOff", language: language),
                    systemImage: "eye.slash"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
            }

            if model.isLocalTruncated {
                Text(L10n.string("reader.quickSearch.truncated", language: language))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }

            if model.localCoverage.workspaceTruncated {
                Label(
                    L10n.string("reader.quickSearch.workspaceTruncated", language: language),
                    systemImage: "info.circle"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)
            }
        }
    }

    /// Honest placeholder while an off-main local build for a new query is
    /// running: never the previous query's rows, counts or keyboard order.
    private var localLoadingRow: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
            Text(L10n.string("reader.quickSearch.localSearching", language: language))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .transition(.opacity)
    }

    @ViewBuilder
    private var researchDisclosure: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                showResearchDisclosure.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showsExpandedResearch ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                    Text("\(L10n.string("reader.quickSearch.workspaceSection", language: language)) · \(researchPrimaryResults.count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if researchActiveRunCount > 0 {
                        HStack(spacing: 3) {
                            ProgressView().controlSize(.mini)
                            Text(L10n.string(
                                "reader.quickSearch.research.live",
                                language: language,
                                researchActiveRunCount
                            ))
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityLabel(researchDisclosureAccessibilityLabel)
            .accessibilityHint(L10n.string("reader.quickSearch.research.hint", language: language))

            if showsExpandedResearch {
                WorkspaceResearchSearchDisclosureList(
                    results: researchPrimaryResults,
                    subjectTitles: model.workspaceSubjectTitles,
                    activeRuns: model.workspaceActiveResearchRuns,
                    language: language,
                    onOpenResult: onOpenWorkspaceResult,
                    onOpenSource: { url, _ in onOpenSource(url) },
                    onExpandSubject: { subjectID in
                        let query = trimmedQuery
                        Task {
                            let runs = await workspaceSearch.refreshActiveResearchRuns(subjectID: subjectID)
                            guard trimmedQuery == query else { return }
                            model.workspaceActiveResearchRuns.removeAll { $0.subjectID == subjectID }
                            model.workspaceActiveResearchRuns.append(contentsOf: runs)
                        }
                    }
                )
            }
        }
    }

    /// With no general row on screen, the research group is the only content
    /// and opens by default. Once other rows exist it stays an on-demand
    /// disclosure.
    private var showsExpandedResearch: Bool {
        showResearchDisclosure
            || (!hasAnyLocalPrimary && mergedPartialRows.isEmpty)
    }

    private var researchDisclosureAccessibilityLabel: String {
        var label = "\(L10n.string("reader.quickSearch.workspaceSection", language: language)) \(researchPrimaryResults.count)"
        if researchActiveRunCount > 0 {
            label += ", " + L10n.string(
                "reader.quickSearch.research.live",
                language: language,
                researchActiveRunCount
            )
        }
        return label
    }

    @ViewBuilder
    private var partialHeader: some View {
        if !hasAnyLocalPrimary {
            sectionHeader(
                L10n.string("reader.quickSearch.section.partial.title", language: language),
                count: mergedPartialRows.count
            )
        } else {
            Button {
                showPartial.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showsExpandedPartials ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                    Text(L10n.string(
                        "reader.quickSearch.section.partial",
                        language: language,
                        mergedPartialRows.count
                    ))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityLabel(L10n.string(
                "reader.quickSearch.section.partial",
                language: language,
                mergedPartialRows.count
            ))
            .accessibilityHint(L10n.string("reader.quickSearch.section.partial.hint", language: language))
        }
    }

    private var showsExpandedPartials: Bool {
        showPartial || !hasAnyLocalPrimary
    }

    private func sectionHeader(
        _ title: String,
        count: Int,
        showsFilter: Bool = false
    ) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: "\(title) · \(count)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(feedbackMutedColor)
            LinearGradient(
                colors: [
                    (isRetro ? RetroEditorialTokens.rule : Color(nsColor: .separatorColor))
                        .opacity(0.45),
                    (isRetro ? RetroEditorialTokens.rule : Color(nsColor: .separatorColor))
                        .opacity(0.05),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 1)
            if showsFilter {
                filterMenu
            }
        }
        .frame(minHeight: 28)
        .padding(.top, 4)
        .accessibilityAddTraits(.isHeader)
    }

    private func showMoreButton(expanded: Bool, hiddenCount: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                Text(expanded
                     ? L10n.string("reader.quickSearch.showLess", language: language)
                     : L10n.string("reader.quickSearch.showMore", language: language, hiddenCount))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(feedbackMutedColor)
            .frame(maxWidth: .infinity, minHeight: ReaderSearchMetrics.actionMinHitHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded
            ? L10n.string("reader.quickSearch.showLess", language: language)
            : L10n.string("reader.quickSearch.showMore", language: language, hiddenCount))
    }

    private var idleState: some View {
        unifiedEmptyState(
            title: L10n.string("reader.quickSearch.localPrompt", language: language),
            message: L10n.string("reader.quickSearch.idleHint", language: language),
            systemImage: "magnifyingglass"
        )
    }

    private func unifiedEmptyState(
        title: String,
        message: String,
        systemImage: String
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 22)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Local rows

    private var researchPrimaryResults: [WorkspaceSearchResult] {
        model.localSnapshot.researchResults
    }

    private var mergedPrimaryRows: [QuickSearchRowEntry] {
        model.localSnapshot.primaryRows
    }

    /// True when the local snapshot has any primary row, including the one
    /// pinned above the web section. Partial matches stay collapsed whenever a
    /// primary result exists anywhere on screen.
    private var hasAnyLocalPrimary: Bool {
        !mergedPrimaryRows.isEmpty
    }

    private var mergedPartialRows: [QuickSearchRowEntry] {
        model.localSnapshot.partialRows
    }

    private func displayedPrimaryRows(_ rows: [QuickSearchRowEntry]) -> [QuickSearchRowEntry] {
        guard !showAllPrimary else { return rows }
        return Array(rows.prefix(Self.primaryPreviewLimit))
    }

    private var hasVisibleLocalMatches: Bool {
        localResultsAreCurrent && model.localSnapshot.hasVisibleMatches
    }

    private var hasActiveLocalFilter: Bool {
        model.hasActiveFilters
    }

    private func resetFilters() {
        model.resetFilters()
    }

    private var hasKnownDates: Bool {
        model.localSnapshot.hasKnownDates
    }

    private var researchActiveRunCount: Int {
        let subjectIDs = Set(researchPrimaryResults.compactMap(\.associatedSubjectID))
        guard !subjectIDs.isEmpty else { return 0 }
        return model.workspaceActiveResearchRuns.filter {
            subjectIDs.contains($0.subjectID)
        }.count
    }

    private var showsNoResultsAtAll: Bool {
        localResultsAreCurrent
            && !hasVisibleLocalMatches
            && !model.isSearching
            && !model.webStartPending
            && !autoSearch.isRunning
            && !autoSearch.isRetryingSummary
            && !autoSearch.needsConsent
            && !autoSearch.showsResults(for: trimmedQuery)
            && !model.hasWebOutcome(for: trimmedQuery)
            && !model.localCoverage.workspaceTruncated
    }

    private func localRow(_ entry: QuickSearchRowEntry) -> some View {
        let result = entry.result
        let presentation = model.presentation(for: result)
        let rowID = result.id
        let isSelected = selectedID == rowID
        let destination = Self.allowedReaderURL(for: result)
        let isActionable = destination != nil || isReplayable(result) || workspaceResult(for: result) != nil
        let title = resultTitle(result)
        let cleanedSnippet = Self.cleanSnippet(presentation?.snippet, title: title)

        return ZStack(alignment: .bottomTrailing) {
            Button {
                selectedID = rowID
                keyboardSelectionActive = false
                activate(result)
            } label: {
                QuickSearchRowContent(
                    title: Self.highlighted(title, query: model.query),
                    snippet: snippetText(cleanedSnippet),
                    source: presentation?.sourceName ?? "",
                    dateText: dateLabel(for: presentation),
                    isSelected: isSelected,
                    isHovered: hoveredID == rowID,
                    duplicateCount: entry.duplicates.count
                )
            }
            .buttonStyle(.plain)
            .disabled(!isActionable)
            .accessibilityLabel(accessibilityLabel(
                for: result,
                presentation: presentation,
                snippet: cleanedSnippet
            ))
            .accessibilityHint(isActionable ? "" : L10n.string("reader.quickSearch.unavailable", language: language))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .contextMenu { rowContextMenu(entry) }

            if !entry.duplicates.isEmpty {
                Menu {
                    ForEach(entry.duplicates) { duplicate in
                        Button(duplicateActionLabel(duplicate)) {
                            selectedID = duplicate.id
                            activate(duplicate)
                        }
                    }
                } label: {
                    Text(L10n.string(
                        "reader.quickSearch.sameItem",
                        language: language,
                        entry.duplicates.count
                    ))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, 6)
                .padding(.bottom, 5)
                .accessibilityLabel(L10n.string(
                    "reader.quickSearch.sameItem.label",
                    language: language,
                    entry.duplicates.count
                ))
            }
        }
        .onHover { hovering in
            if hovering {
                hoveredID = rowID
            } else if hoveredID == rowID {
                hoveredID = nil
            }
        }
        .id(rowID)
    }

    private func snippetText(_ cleaned: String?) -> Text? {
        guard let cleaned else { return nil }
        return Self.highlighted(cleaned, query: model.query)
    }

    /// Snippets arrive from search providers and page text, not from a
    /// renderer. Strip the markup noise that would otherwise read as content
    /// ("##", list bullets, HTML tags), drop fragments that only repeat the
    /// title, and keep the sign of a leading negative number. Input work is
    /// bounded; the row itself controls how many lines are shown.
    static func cleanSnippet(_ raw: String?, title: String?) -> String? {
        guard let raw else { return nil }
        var text = String(raw.prefix(600))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(
                of: "(?m)^\\s{0,3}#{1,6}(?:\\s+|$)",
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: "(?m)^\\s*(?:[-*•>]\\s+)",
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 12 else { return nil }

        guard let title else { return text }
        let cleanTitle = String(title.prefix(600)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return text }
        if QuickSearchText.normalized(text) == QuickSearchText.normalized(cleanTitle) {
            return nil
        }
        if let range = text.range(
            of: cleanTitle,
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        ), range.lowerBound == text.startIndex {
            let remainder = String(text[range.upperBound...])
                .replacingOccurrences(
                    of: #"^(?:[\s:：|·]|[-—–](?!\d))+"#,
                    with: "",
                    options: .regularExpression
                )
            guard remainder.count >= 12 else { return nil }
            text = remainder
        }
        return text
    }

    private func accessibilityLabel(
        for result: QuickSearchResult,
        presentation: QuickSearchResultPresentation?,
        snippet: String?
    ) -> String {
        var parts = [resultTitle(result)]
        if let snippet {
            parts.append(snippet)
        }
        if let source = presentation?.sourceName, !source.isEmpty {
            parts.append(source)
        }
        if let date = dateLabel(for: presentation) {
            parts.append(date)
        }
        switch presentation?.readState ?? .unknown {
        case .read:
            parts.append(L10n.string("reader.quickSearch.read", language: language))
        case .unread:
            parts.append(L10n.string("reader.quickSearch.unread", language: language))
        case .unknown:
            break
        }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private func rowContextMenu(_ entry: QuickSearchRowEntry, originRowID: String? = nil) -> some View {
        let result = entry.result
        Button(L10n.string("reader.quickSearch.open", language: language)) {
            activate(result, originRowID: originRowID)
        }
        if let url = Self.allowedReaderURL(for: result) {
            Button(L10n.string("reader.quickSearch.copyLink", language: language)) {
                copy(url.absoluteString)
            }
        }
        if let workspace = workspaceResult(for: result) {
            Button(L10n.string("reader.quickSearch.openWorkspace", language: language)) {
                onOpenWorkspaceResult(workspace)
            }
        }
        if !entry.duplicates.isEmpty {
            Divider()
            ForEach(entry.duplicates) { duplicate in
                Button(duplicateActionLabel(duplicate)) {
                    activate(duplicate, originRowID: originRowID)
                }
            }
        }
    }

    private func duplicateActionLabel(_ result: QuickSearchResult) -> String {
        let name = model.presentation(for: result)?.sourceName ?? ""
        let action: String
        switch result {
        case .archive:
            action = L10n.string("reader.quickSearch.replay", language: language)
        case .workspace:
            action = L10n.string("reader.quickSearch.openWorkspace", language: language)
        case .news, .readerHistory:
            action = L10n.string("reader.quickSearch.open", language: language)
        }
        return name.isEmpty ? action : "\(action) · \(name)"
    }

    private func isReplayable(_ result: QuickSearchResult) -> Bool {
        if case .archive = result { return true }
        return false
    }

    private func workspaceResult(for result: QuickSearchResult) -> WorkspaceSearchResult? {
        if case let .workspace(workspace) = result { return workspace }
        return nil
    }

    private func activate(_ result: QuickSearchResult, originRowID: String? = nil) {
        switch result {
        case .archive(let entry):
            stopSummaryReadyAffordance()
            pendingSummaryReadyCheck = false
            archiveReplayOrigin = originRowID.map { ArchiveReplayOrigin.row($0) } ?? .archiveBrowser
            archiveOpen = originRowID == nil
            selectedArchiveEntry = entry
            selectedID = nil
            keyboardSelectionActive = false
            focusedRowID = nil
        case .workspace(let workspace):
            onOpenWorkspaceResult(workspace)
        case .news, .readerHistory:
            guard let url = Self.allowedReaderURL(for: result) else { return }
            onOpenResult(url)
        }
    }

    // MARK: - Filter menu

    private var filterMenu: some View {
        Menu {
            Section(L10n.string("reader.quickSearch.filter.source", language: language)) {
                filterButton(
                    L10n.string("reader.quickSearch.filter.all", language: language),
                    active: model.sourceFilter == .all
                ) {
                    model.setSourceFilter(.all)
                }
                ForEach(availableSourceCounts) { entry in
                    filterButton(
                        "\(sourceLabel(entry.source)) · \(entry.count)",
                        active: model.sourceFilter == .source(entry.source)
                    ) {
                        model.setSourceFilter(.source(entry.source))
                    }
                }
            }

            if hasKnownReadState {
                Section(L10n.string("reader.quickSearch.filter.read", language: language)) {
                    filterButton(
                        L10n.string("reader.quickSearch.filter.all", language: language),
                        active: model.readFilter == .all
                    ) {
                        model.setReadFilter(.all)
                    }
                    filterButton(
                        L10n.string("reader.quickSearch.filter.unread", language: language),
                        active: model.readFilter == .unread
                    ) {
                        model.setReadFilter(.unread)
                    }
                    filterButton(
                        L10n.string("reader.quickSearch.filter.readDone", language: language),
                        active: model.readFilter == .read
                    ) {
                        model.setReadFilter(.read)
                    }
                }
            }

            if hasKnownDates {
                Section(L10n.string("reader.quickSearch.filter.date", language: language)) {
                    filterButton(
                        L10n.string("reader.quickSearch.filter.date.all", language: language),
                        active: model.dateFilter == .all
                    ) {
                        model.setDateFilter(.all)
                    }
                    filterButton(
                        L10n.string("reader.quickSearch.filter.date.day", language: language),
                        active: model.dateFilter == .day
                    ) {
                        model.setDateFilter(.day)
                    }
                    filterButton(
                        L10n.string("reader.quickSearch.filter.date.week", language: language),
                        active: model.dateFilter == .week
                    ) {
                        model.setDateFilter(.week)
                    }
                    filterButton(
                        L10n.string("reader.quickSearch.filter.date.month", language: language),
                        active: model.dateFilter == .month
                    ) {
                        model.setDateFilter(.month)
                    }
                    filterButton(
                        L10n.string("reader.quickSearch.filter.date.year", language: language),
                        active: model.dateFilter == .year
                    ) {
                        model.setDateFilter(.year)
                    }
                }
            }

            Section(L10n.string("reader.quickSearch.filter.sort", language: language)) {
                filterButton(
                    L10n.string("reader.quickSearch.filter.relevance", language: language),
                    active: model.sort == .relevance
                ) {
                    model.setSort(.relevance)
                }
                filterButton(
                    L10n.string("reader.quickSearch.filter.newest", language: language),
                    active: model.sort == .newest
                ) {
                    model.setSort(.newest)
                }
            }

            if hasActiveLocalFilter {
                Divider()
                Button(L10n.string("reader.quickSearch.filter.reset", language: language)) {
                    resetFilters()
                }
            }
        } label: {
            Image(systemName: hasActiveLocalFilter
                  ? "line.3.horizontal.decrease.circle.fill"
                  : "line.3.horizontal.decrease.circle")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(hasActiveLocalFilter ? feedbackAccentColor : feedbackMutedColor)
                .frame(
                    width: ReaderSearchMetrics.actionMinHitHeight,
                    height: ReaderSearchMetrics.actionMinHitHeight
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(L10n.string("reader.quickSearch.filter.localLabel", language: language))
        .help(L10n.string("reader.quickSearch.filter.localLabel", language: language))
    }

    private func filterButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            if active {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var availableSourceCounts: [QuickSearchSourceCount] {
        let counts = model.localSnapshot.sourceCounts
        return QuickSearchResultSource.allCases.compactMap { source in
            guard let count = counts[source], count > 0 else { return nil }
            return QuickSearchSourceCount(source: source, count: count)
        }
    }

    private var hasKnownReadState: Bool {
        model.localSnapshot.hasKnownReadState
    }

    private func sourceLabel(_ source: QuickSearchResultSource) -> String {
        switch source {
        case .news:
            return L10n.string("reader.quickSearch.source.news", language: language)
        case .readerHistory:
            return L10n.string("reader.quickSearch.source.history", language: language)
        case .archive:
            return L10n.string("reader.quickSearch.source.archive", language: language)
        case .workspace:
            return L10n.string("reader.quickSearch.source.workspace", language: language)
        }
    }

    // MARK: - Web section

    @ViewBuilder
    private var webSection: some View {
        if QuickSearchRouting.usesLegacySurfaces {
            if model.isSearching || model.webStartPending || model.hasWebOutcome(for: trimmedQuery) {
                VStack(alignment: .leading, spacing: 6) {
                    webHeader
                    webBody
                }
                .padding(.top, 6)
            }
        } else if autoSearch.showsResults(for: trimmedQuery) {
            autoWebSection
        }
    }

    // MARK: - Automatic web section

    private var autoCandidates: [QuickSearchWebCandidate] {
        guard autoSearch.showsResults(for: trimmedQuery) else { return [] }
        return autoSearch.candidates
    }

    private var displayedAutoCandidates: [QuickSearchWebCandidate] {
        guard !showAllWeb else { return autoCandidates }
        return Array(autoCandidates.prefix(Self.primaryPreviewLimit))
    }

    private var autoWebSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            autoWebHeader
            if autoSearch.isRunning, autoCandidates.isEmpty {
                // The arrow already shows the run. A progress line appears only
                // where it explains an otherwise empty section; it never pushes
                // an already-visible first result down.
                autoProgressRow
            }
            if autoCandidates.isEmpty {
                if let emptyText = autoWebEmptyText {
                    Text(emptyText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if autoWebCanRetry {
                    Button(L10n.string("reader.quickSearch.auto.retry", language: language)) {
                        submitAutoSearch()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            } else {
                ForEach(displayedAutoCandidates) { candidate in
                    webRow(candidate)
                }
                if autoCandidates.count > Self.primaryPreviewLimit {
                    showMoreButton(
                        expanded: showAllWeb,
                        hiddenCount: autoCandidates.count - Self.primaryPreviewLimit
                    ) {
                        showAllWeb.toggle()
                    }
                }
                if !autoSearch.failures.isEmpty || autoSearch.notes.contains(.partialResults) {
                    Text(L10n.string("reader.quickSearch.auto.partial", language: language))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .help(autoSearch.failures.map(\.description).joined(separator: "\n"))
                        .padding(.horizontal, 2)
                }
            }
        }
        .padding(.top, 6)
        .transition(.opacity)
    }

    private var autoWebHeader: some View {
        HStack(spacing: 5) {
            Text(L10n.string("reader.quickSearch.webSection", language: language)
                 + " · \(autoCandidates.count)")
                .font(.system(size: 9, weight: .bold))
                .tracking(0.3)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            LinearGradient(
                colors: [
                    (isRetro ? RetroEditorialTokens.rule : Color(nsColor: .separatorColor))
                        .opacity(0.35),
                    .clear,
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 1)
            if let recency = autoSearch.intent?.recency {
                Text(Self.recencyWindowLabel(recency, language: language))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .accessibilityLabel(L10n.string(
                        "reader.quickSearch.webWindow",
                        language: language
                    ) + ": " + Self.recencyWindowLabel(recency, language: language))
            }
        }
        .padding(.top, 2)
    }

    private var autoProgressRow: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini)
            Text(autoProgressText)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var autoProgressText: String {
        if autoSearch.readingProgress != nil {
            // The reading status is intentionally count-free: dispatched is
            // starts, not completed pages, and the shared copy has no
            // specifiers. Keep the call shape aligned with that copy.
            return L10n.string("reader.quickSearch.auto.reading", language: language)
        }
        if !autoSearch.pages.isEmpty, autoSearch.summaryPossible {
            return L10n.string("reader.quickSearch.auto.summarizing", language: language)
        }
        return L10n.string("reader.quickSearch.auto.searching", language: language)
    }

    /// Distinguishes the four honest outcomes: nothing found, provider
    /// unavailable, permission stopped before dispatch, and no readable page.
    private var autoWebEmptyText: String? {
        guard !autoSearch.isRunning else { return nil }
        switch autoSearch.phase {
        case .localOnly:
            guard autoSearch.requestedExternal else { return nil }
            return autoLocalOnlyText(autoSearch.localOnlyReason)
        case .invalidated:
            return L10n.string("reader.quickSearch.auto.invalidated", language: language)
        case .failed:
            return autoSearch.failure?.message(language)
                ?? L10n.string("reader.quickSearch.auto.unavailable", language: language)
        case .completed:
            if autoSearch.notes.contains(.automaticQuotaUnavailable) {
                return L10n.string(
                    "reader.quickSearch.auto.feedback.searchQuotaUnavailable",
                    language: language
                )
            }
            if autoSearch.notes.contains(.searchUnavailable) {
                return L10n.string("reader.quickSearch.auto.unavailable", language: language)
            }
            if autoSearch.notes.contains(.automaticBudgetUnavailable) {
                return L10n.string("reader.quickSearch.webBudget", language: language)
            }
            if autoSearch.notes.contains(.deadlineReached) {
                return L10n.string("reader.quickSearch.auto.deadline", language: language)
            }
            return L10n.string("reader.quickSearch.auto.empty", language: language)
        case .cancelled:
            return L10n.string("reader.quickSearch.webCancelled", language: language)
        case .idle, .running:
            return nil
        }
    }

    private var autoWebCanRetry: Bool {
        guard !autoSearch.isRunning, autoSearch.requestedExternal else { return false }
        guard autoCandidates.isEmpty else { return false }
        switch autoSearch.phase {
        case .failed:
            return true
        case .completed:
            return true
        case .localOnly:
            switch autoSearch.localOnlyReason {
            case .offline, .notAuthorized, .noProviders:
                return true
            case .automaticBudgetUnavailable, .automaticQuotaUnavailable,
                 .obviouslyLocal, .privateContent, .emptyQuery, nil:
                return false
            }
        case .idle, .running, .cancelled, .invalidated:
            return false
        }
    }

    private func autoLocalOnlyText(_ reason: ReaderAutoSearchLocalOnlyReason?) -> String {
        switch reason {
        case .privateContent:
            return L10n.string("reader.quickSearch.auto.private", language: language)
        case .offline:
            return L10n.string("reader.quickSearch.auto.offline", language: language)
        case .notAuthorized:
            return L10n.string("reader.quickSearch.auto.notAuthorized", language: language)
        case .automaticBudgetUnavailable:
            return L10n.string("reader.quickSearch.webBudget", language: language)
        case .automaticQuotaUnavailable:
            return L10n.string(
                "reader.quickSearch.auto.feedback.searchQuotaUnavailable",
                language: language
            )
        case .noProviders:
            return L10n.string("reader.quickSearch.auto.noProviders", language: language)
        case .emptyQuery:
            return L10n.string("reader.quickSearch.auto.empty", language: language)
        case .obviouslyLocal, nil:
            return L10n.string("reader.quickSearch.auto.localIntent", language: language)
        }
    }

    /// One-line acknowledgement after the reader explicitly keeps the side
    /// window local. It disappears as soon as the query changes.
    private var autoLocalOnlyKeptVisible: Bool {
        !trimmedQuery.isEmpty
            && settings.readerAutoSearchConsent == .localOnly
            && autoSearch.phase == .invalidated
            && !autoSearch.requestedExternal
    }

    private var webHeader: some View {
        HStack(spacing: 5) {
            Image(systemName: "globe")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(L10n.string("reader.quickSearch.webSection", language: language)
                 + " · " + L10n.string(
                    "reader.quickSearch.webNewCount",
                    language: language,
                    newWebCandidates.count
                 ))
            .font(.system(size: 9, weight: .bold))
            .tracking(0.3)
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            webRecencyMenu
        }
    }

    @ViewBuilder
    private var webBody: some View {
        if model.isSearching || model.webStartPending {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.string("reader.quickSearch.webSearching", language: language))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(L10n.string("reader.quickSearch.webCancel", language: language)) {
                    cancelWebSearchFromUI()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            .padding(.vertical, 4)
        } else if model.webWasCancelled, currentWebCandidates.isEmpty {
            Label(
                L10n.string("reader.quickSearch.webCancelled", language: language),
                systemImage: "stop.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 2)
        } else if model.error != nil, currentWebCandidates.isEmpty {
            let guidance = QuickSearchWebFailureGuidance.forFailures(model.webCoverage.failures)
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.string("reader.quickSearch.webFailed", language: language),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                if !model.webCoverage.failures.isEmpty {
                    Text(model.webCoverage.failures.map(\.description).joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .help(model.webCoverage.failures.map(\.description).joined(separator: "\n"))
                } else if let error = model.error {
                    // A gateway-level error (no provider failure list) is
                    // technical detail; keep it available but secondary.
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
                if guidance == .budget {
                    // A spent budget cannot be fixed by pressing Retry; say so
                    // instead of offering an action that will fail again.
                    Text(L10n.string("reader.quickSearch.webBudget", language: language))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    if guidance == .retry {
                        Button(L10n.string("reader.quickSearch.webRetry", language: language)) {
                            submitWebSearch()
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(model.isSearching || model.webStartPending || trimmedQuery.isEmpty)
                    }

                    if guidance == .settings || guidance == .budget {
                        Button(L10n.string("reader.quickSearch.webSettings", language: language)) {
                            openAISettings(.research)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }

                    if guidance == .retry {
                        widenButton
                    }
                }
            }
            .padding(.vertical, 2)
        } else if currentWebCandidates.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.string("reader.quickSearch.webEmpty", language: language))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                widenButton
            }
            .padding(.vertical, 2)
        } else {
            if !newWebCandidates.isEmpty {
                webSubsectionHeader(L10n.string(
                    "reader.quickSearch.web.section.new",
                    language: language,
                    newWebCandidates.count
                ))
                ForEach(newWebCandidates) { candidate in
                    webRow(candidate)
                }
            }
            if !relatedWebCandidates.isEmpty {
                webSubsectionHeader(L10n.string(
                    "reader.quickSearch.web.section.related",
                    language: language,
                    relatedWebCandidates.count
                ))
                ForEach(relatedWebCandidates) { candidate in
                    webRow(candidate)
                }
            }
            webCoverageNote
        }
    }

    private func webSubsectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .padding(.top, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private var webCoverageNote: some View {
        let coverage = model.webCoverage
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if coverage.servedFromCache {
                    badge(L10n.string("reader.quickSearch.webCached", language: language), tone: .secondary)
                }
                if coverage.isPartial {
                    badge(L10n.string("reader.quickSearch.webPartial", language: language), tone: .warning)
                }
                if coverage.failoverCompleted {
                    badge(L10n.string("reader.quickSearch.webFailover", language: language), tone: .secondary)
                }
                if !coverage.failures.isEmpty {
                    badge(
                        L10n.string(
                            "reader.quickSearch.webFailures",
                            language: language,
                            coverage.failures.count
                        ),
                        tone: .warning
                    )
                    .help(coverage.failures.map(\.description).joined(separator: "\n"))
                }
                Spacer(minLength: 0)
            }
            if coverage.isPartial {
                if QuickSearchWebFailureGuidance.forFailures(coverage.failures) == .budget {
                    // Widening would ask for another search the budget cannot
                    // serve; explain the cap instead of offering it.
                    Text(L10n.string("reader.quickSearch.webBudget", language: language))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    widenButton
                }
            }
            if let fetchedAt = coverage.fetchedAt ?? model.webFetchedAt {
                Text(L10n.string(
                    coverage.servedFromCache
                        ? "reader.quickSearch.webCacheTime"
                        : "reader.quickSearch.webFetchedTime",
                    language: language,
                    fetchedAt.formatted(date: .abbreviated, time: .shortened)
                ))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 2)
    }

    private func badge(_ text: String, tone: QuickSearchBadgeTone) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(tone == .warning ? Color.orange : (tone == .accent ? Color.accentColor : Color.secondary))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                (tone == .warning ? Color.orange : (tone == .accent ? Color.accentColor : Color.secondary))
                    .opacity(0.1),
                in: EditorialSurfaceShape(cornerRadius: 999, isRetro: isRetro)
            )
    }

    private var currentWebCandidates: [QuickSearchWebCandidate] {
        guard model.hasCompletedWebAnswer(for: trimmedQuery) else { return [] }
        return model.webCandidates
    }

    private var newWebCandidates: [QuickSearchWebCandidate] {
        currentWebCandidates.filter { $0.isExternalNew && $0.duplicateOf == nil }
    }

    private var relatedWebCandidates: [QuickSearchWebCandidate] {
        currentWebCandidates.filter { !($0.isExternalNew && $0.duplicateOf == nil) }
    }

    private func webRow(_ candidate: QuickSearchWebCandidate) -> some View {
        let hit = candidate.hit
        let rowID = Self.webRowID(candidate)
        let destination = Self.allowedReaderURL(for: hit)
        let isSelected = selectedID == rowID
        let cleanedSnippet = Self.cleanSnippet(hit.snippet, title: hit.title)

        return Button {
            selectedID = rowID
            keyboardSelectionActive = false
            guard let destination else { return }
            onOpenResult(destination)
        } label: {
            QuickSearchRowContent(
                title: Self.highlighted(hit.title, query: model.query),
                snippet: snippetText(cleanedSnippet),
                source: hit.domain,
                dateText: hit.publishedAt.map {
                    Self.dateLabel($0, kind: .published, language: language)
                },
                isSelected: isSelected,
                isHovered: hoveredID == rowID,
                duplicateCount: 0
            )
        }
        .buttonStyle(.plain)
        .disabled(destination == nil)
        .accessibilityLabel([hit.title, cleanedSnippet ?? "", hit.domain]
            .filter { !$0.isEmpty }
            .joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            if hovering {
                hoveredID = rowID
            } else if hoveredID == rowID {
                hoveredID = nil
            }
        }
        .id(rowID)
    }

    private var webRecencyMenu: some View {
        Menu {
            Section(L10n.string("reader.quickSearch.webWindow", language: language)) {
                ForEach(SearchRecency.allCases, id: \.rawValue) { recency in
                    Button {
                        model.webRecency = recency
                    } label: {
                        if model.webRecency == recency {
                            Label(Self.recencyLabel(recency, language: language), systemImage: "checkmark")
                        } else {
                            Text(Self.recencyLabel(recency, language: language))
                        }
                    }
                }
            }
            Divider()
            Button(L10n.string("reader.quickSearch.webSearchThisWindow", language: language)) {
                submitWebSearch()
            }
            .disabled(trimmedQuery.isEmpty || model.isSearching || model.webStartPending)
        } label: {
            HStack(spacing: 2) {
                Text(Self.recencyLabel(model.webCompletedRecency ?? model.webRecency, language: language))
                    .font(.caption2)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.isSearching || model.webStartPending)
        .accessibilityLabel(L10n.string("reader.quickSearch.webWindow", language: language))
    }

    @ViewBuilder
    private var widenButton: some View {
        let current = model.webCompletedRecency ?? model.webRecency
        if let next = Self.widerRecency(after: current) {
            Button(L10n.string(
                "reader.quickSearch.webWiden",
                language: language,
                Self.recencyLabel(next, language: language)
            )) {
                model.webRecency = next
                submitWebSearch()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(trimmedQuery.isEmpty || model.isSearching || model.webStartPending)
        }
    }

    // MARK: - AI layer

    private var unifiedAILayer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    collapseAI()
                } label: {
                    Label(
                        L10n.string("reader.quickSearch.backToResults", language: language),
                        systemImage: "chevron.left"
                    )
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel(L10n.string("reader.quickSearch.backToResults", language: language))
                Spacer(minLength: 0)
                Button(action: onConfigureAI) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel(L10n.string("reader.search.openSettings", language: language))
                .help(L10n.string("reader.search.openSettings", language: language))
            }
            Text(L10n.string("reader.quickSearch.aiIndependence", language: language))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !trimmedQuery.isEmpty {
                Text(L10n.string(
                    "reader.quickSearch.aiCurrentQuery",
                    language: language,
                    trimmedQuery
                ))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
            aiPanel
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    private var aiPanel: some View {
        AISearchPanel(
            model: aiModel,
            language: language,
            providerName: settings.providerDisplayName(forID: settings.aiProvider),
            modelName: settings.effectiveAISearchModel,
            webEnabled: settings.aiSearchUseWeb,
            onSubmit: { aiModel.submit(settings: settings) },
            onRetry: { aiModel.retry(settings: settings) },
            onClose: {},
            onOpenCitation: { url in
                guard let allowedURL = ReaderNavigationPolicy.allowedURL(url.absoluteString) else { return }
                onOpenSource(allowedURL)
            },
            onCopy: copy,
            onOpenSettings: onConfigureAI,
            onReturnToSearch: { collapseAI() },
            onOpenArchive: { openArchive() },
            embedded: true,
            isActive: isActive && (aiExpanded
                || (QuickSearchRouting.usesLegacySurfaces && surface == .ai)),
            answerMaxHeight: answerMaxHeight,
            thinking: searchThinkingCapability.normalized(settings.aiSearchThinking),
            thinkingOptions: searchThinkingCapability.options,
            showsThinkingControl: false,
            onThinkingChange: { settings.aiSearchThinking = $0 }
        )
    }

    private var searchThinkingCapability: AIThinkingCapability {
        AIThinkingResolver.capability(
            connection: settings.resolvedAIConnection,
            model: settings.effectiveAISearchModel,
            language: language
        )
    }

    private func expandAI() {
        guard settings.aiSearchEnabled else { return }
        abandonPendingConsent()
        stopSummaryReadyAffordance()
        if aiModel.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let current = trimmedQuery
            if !current.isEmpty { aiModel.question = current }
        }
        aiExpanded = true
        archiveOpen = false
        selectedID = nil
        aiModel.present()
    }

    private func collapseAI() {
        aiExpanded = false
        requestFieldFocus()
    }

    // MARK: - Archive layer

    private var unifiedArchiveBrowser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: closeArchive) {
                    Label(
                        L10n.string("reader.quickSearch.backToResults", language: language),
                        systemImage: "chevron.left"
                    )
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                Text(L10n.string("reader.quickSearch.archive.title", language: language))
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 0)
            }
            TextField(
                L10n.string("reader.quickSearch.archive.filter", language: language),
                text: $archiveQuery
            )
            .textFieldStyle(.roundedBorder)
            .focused($archiveFilterFocused)
            .accessibilityLabel(L10n.string("reader.quickSearch.archive.filter", language: language))

            if let storageError = archiveController.storageError {
                Text(L10n.string("settings.browser.aiSearchHistory.error", language: language, storageError))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AISearchArchiveView(
                entries: archiveController.entries,
                query: archiveQuery,
                language: language,
                onSelect: { entry in
                    archiveReplayOrigin = .archiveBrowser
                    selectedArchiveEntry = entry
                    onSummaryReadyChange(false)
                },
                onCopy: { copy(AISearchArchiveView.restoredAnswer(for: $0).plainText(language)) },
                onOpenSource: openArchivedSource,
                onRemove: { pendingArchiveDeletion = $0 },
                maxHeight: archiveMaxHeight
            )
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    private func openArchive() {
        abandonPendingConsent()
        stopSummaryReadyAffordance()
        pendingSummaryReadyCheck = false
        aiExpanded = false
        archiveOpen = true
        archiveQuery = ""
        archiveReplayOrigin = .archiveBrowser
        selectedArchiveEntry = nil
        selectedID = nil
        keyboardSelectionActive = false
        focusedRowID = nil
        DispatchQueue.main.async { archiveFilterFocused = true }
    }

    private func closeArchive() {
        archiveOpen = false
        selectedArchiveEntry = nil
        archiveReplayOrigin = .archiveBrowser
        archiveFilterFocused = false
        selectedID = nil
        focusedRowID = nil
        requestFieldFocus()
    }

    private func exitArchiveReplay() {
        guard selectedArchiveEntry != nil else { return }
        let origin = archiveReplayOrigin
        selectedArchiveEntry = nil
        stopSummaryReadyAffordance()
        switch origin {
        case .archiveBrowser:
            if !QuickSearchRouting.usesLegacySurfaces {
                archiveOpen = true
            }
            DispatchQueue.main.async { archiveFilterFocused = true }
        case .row(let rowID):
            archiveOpen = false
            archiveReplayOrigin = .archiveBrowser
            archiveFilterFocused = false
            let rows = currentRows()
            if rows.row(id: rowID) != nil {
                selectedID = rowID
                keyboardSelectionActive = false
                DispatchQueue.main.async { focusedRowID = rowID }
            } else {
                selectedID = nil
                focusedRowID = nil
                requestFieldFocus()
            }
        }
    }

    private func archiveReplay(_ entry: AISearchArchiveEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    exitArchiveReplay()
                } label: {
                    Label(
                        L10n.string("reader.quickSearch.archive.back", language: language),
                        systemImage: "chevron.left"
                    )
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(QuickSearchAccessibilityLabels.backToArchive(language: language))
                Spacer(minLength: 0)
                Button {
                    copy(AISearchArchiveView.restoredAnswer(for: entry).plainText(language))
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(QuickSearchAccessibilityLabels.copy(language: language))
                Button(role: .destructive) {
                    pendingArchiveDeletion = entry
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(QuickSearchAccessibilityLabels.remove(language: language))
            }
            Text(entry.query)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if let pageTitle = entry.pageTitle, !pageTitle.isEmpty {
                Text(pageTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            AnswerDocumentView(
                document: AISearchArchiveView.restoredAnswer(for: entry),
                language: language,
                maxHeight: replayMaxHeight,
                onOpenSource: { source in
                    guard let url = ReaderNavigationPolicy.allowedURL(source.url) else { return }
                    onOpenSource(url)
                }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    // MARK: - Keyboard and focus

    private var isResultsLayer: Bool {
        selectedArchiveEntry == nil && !archiveOpen && !aiExpanded
    }

    /// Legacy surfaces keep their historical keyboard order. The unified path
    /// consumes the exact same projection as the visible rows.
    private var navigableIDs: [String] {
        if !QuickSearchRouting.usesLegacySurfaces {
            return currentRows().navigableIDs
        }
        let localIDs = localResultsAreCurrent ? model.localSnapshot.navigableIDs : []
        return localIDs
            + newWebCandidates.map(Self.webRowID)
            + relatedWebCandidates.map(Self.webRowID)
    }

    private func moveSelection(_ delta: Int) {
        if QuickSearchRouting.usesLegacySurfaces {
            let ids = navigableIDs
            guard !ids.isEmpty else { return }
            let nextIndex: Int
            if let selectedID, let current = ids.firstIndex(of: selectedID) {
                nextIndex = min(max(current + delta, 0), ids.count - 1)
            } else {
                nextIndex = delta > 0 ? 0 : ids.count - 1
            }
            selectedID = ids[nextIndex]
            keyboardSelectionActive = true
            return
        }
        guard !searchField.hasMarkedText, !isComposing, isPlainSearchPage else { return }
        var rows = currentRows()
        let from = keyboardSelectionActive ? selectedID : nil
        if keyboardSelectionActive,
           rows.shouldExpandPrimaryForMove(from: from, delta: delta),
           !showAllPrimary {
            skipNextAnchorCapture = true
            pendingAnchorSnapshot = nil
            showAllPrimary = true
            rows = currentRows()
        }
        guard let target = rows.selectionTarget(from: from, delta: delta) else { return }
        if rows.requiresPrimaryExpansion(toKeep: [target], expanded: showAllPrimary) {
            skipNextAnchorCapture = true
            pendingAnchorSnapshot = nil
            showAllPrimary = true
        }
        selectedID = target
        keyboardSelectionActive = true
        hoveredID = nil
    }

    /// Plain Return with no ↑/↓ selection submits; only an explicit keyboard
    /// selection opens a row. ⌘↩ always submits.
    private func handlePrimarySubmit() {
        if QuickSearchRouting.usesLegacySurfaces {
            activateSelected()
            return
        }
        guard !searchField.hasMarkedText, !isComposing else { return }
        if keyboardSelectionActive {
            guard let selectedID else { return }
            let rows = currentRows()
            guard rows.row(id: selectedID) != nil else {
                // The selected row disappeared between the key and this
                // callback: disarm and do not open a neighbor or dispatch.
                pruneKeyboardSelection()
                return
            }
            activateSelected()
        } else {
            submitAutoSearch()
        }
    }

    private func handleExplicitSubmit() {
        guard !searchField.hasMarkedText, !isComposing else { return }
        submitAutoSearch()
    }

    private func activateSelected() {
        if QuickSearchRouting.usesLegacySurfaces {
            guard let selectedID else {
                moveSelection(1)
                return
            }
            guard navigableIDs.contains(selectedID) else { return }
            if let result = (model.localResults + model.localPartialResults).first(where: { $0.id == selectedID }) {
                activate(result)
                return
            }
            let candidates = QuickSearchRouting.usesLegacySurfaces
                ? currentWebCandidates
                : autoCandidates
            if let candidate = candidates.first(where: { Self.webRowID($0) == selectedID }),
               let url = Self.allowedReaderURL(for: candidate.hit) {
                onOpenResult(url)
            }
            return
        }
        guard let selectedID else { return }
        let rows = currentRows()
        guard let row = rows.row(id: selectedID) else {
            pruneKeyboardSelection()
            return
        }
        activateRow(id: row.id)
    }

    private func handleEscape() {
        guard !searchField.hasMarkedText, !isComposing else { return }
        if selectedArchiveEntry != nil {
            exitArchiveReplay()
            return
        }
        if archiveOpen {
            closeArchive()
            return
        }
        if aiExpanded {
            collapseAI()
            return
        }
        if citations.handleEscape() { return }
        if pendingConsent != nil || autoSearch.needsConsent {
            abandonPendingConsent()
            requestFieldFocus()
            return
        }
        if selectedID != nil || keyboardSelectionActive {
            selectedID = nil
            keyboardSelectionActive = false
            focusedRowID = nil
            requestFieldFocus()
            return
        }
        if isAutoBusy {
            stopSummaryReadyAffordance()
            autoSearch.cancel(preserveResults: true)
            requestFieldFocus()
            return
        }
        if hasActiveLocalFilter {
            resetFilters()
            return
        }
        if !trimmedQuery.isEmpty {
            stopSummaryReadyAffordance()
            pendingSummaryReadyCheck = false
            pendingAnchorSnapshot = nil
            cancelWebWork(clearCompleted: true)
            autoSearch.reset()
            model.query = ""
            showAllPrimary = false
            showPartial = false
            showResearchDisclosure = false
            insightExpanded = false
            selectedID = nil
            keyboardSelectionActive = false
            focusedRowID = nil
            model.resetFilters()
            return
        }
        onCloseSurface()
    }

    private func handleQueryChange(_ newValue: String) {
        let normalized = QuickSearchText.normalized(newValue)
        if !autoSearch.isCurrentQuery(newValue) || autoSearch.needsConsent {
            // A different text invalidates the whole automatic answer; the
            // local rows are rebuilt separately and stay instant.
            autoSearch.reset()
        }
        if let activeQuery = model.webActiveQuery,
           QuickSearchText.normalized(activeQuery) != normalized {
            // Stop the request that belongs to the old text; it must not land
            // under the new query. The completed answer (if any) is kept until
            // the query itself proves different below.
            cancelWebWork(clearCompleted: false)
        }
        if let outcomeQuery = model.webCompletedQuery ?? model.webAttemptedQuery,
           QuickSearchText.normalized(outcomeQuery) != normalized {
            model.clearCompletedWebAnswer()
        }
        if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedID = nil
            showAllPrimary = false
            showPartial = false
            showResearchDisclosure = false
            return
        }
        showAllPrimary = false
        showPartial = false
        showResearchDisclosure = false
    }

    private func requestFieldFocus() {
        guard isActive else { return }
        focusRequest &+= 1
    }

    private var escapeButton: some View {
        Button("") { handleEscape() }
            .keyboardShortcut(.escape, modifiers: [])
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            .disabled(!isActive)
    }

    /// ⌘↩ stays available even when focus has moved to a result or filter
    /// control. The search field handles the same chord natively; the sequence
    /// guard in `submitAutoSearch` makes a double delivery harmless.
    private func webShortcutButton(input: ReaderSearchFeedback.Input) -> some View {
        let enabled: Bool
        if QuickSearchRouting.usesLegacySurfaces {
            enabled = isActive
                && !isComposing
                && !trimmedQuery.isEmpty
                && !model.isSearching
                && !model.webStartPending
        } else {
            enabled = isActive
                && isPlainSearchPage
                && !isComposing
                && !trimmedQuery.isEmpty
                && settings.readerAutoSearchConsent != .off
                && settings.readerAutoSearchConsent != .localOnly
                && input.restriction == nil
                && !isAutoBusy
        }
        return Button("") { handleExplicitSubmit() }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            .disabled(!enabled)
    }

    // MARK: - Scroll anchor and transient summary return

    private func scrollToTop(animated: Bool) {
        pendingAnchorSnapshot = nil
        if animated && !reduceMotion {
            withAnimation(.easeInOut(duration: 0.18)) {
                scrollPosition.scrollTo(y: 0)
            }
        } else {
            scrollPosition.scrollTo(y: 0)
        }
    }

    private func stopSummaryReadyAffordance() {
        pendingSummaryReadyCheck = false
        guard summaryReadyOffered else { return }
        summaryReadyOffered = false
        onSummaryReadyChange(false)
    }

    private func returnToSummary() {
        citations.cancel()
        guard !trimmedQuery.isEmpty,
              autoSearch.phase == .completed,
              !autoSearch.verifiedPoints.isEmpty
        else {
            stopSummaryReadyAffordance()
            return
        }
        stopSummaryReadyAffordance()
        pendingAnchorSnapshot = nil
        if reduceMotion {
            scrollPosition.scrollTo(y: 0)
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                scrollPosition.scrollTo(y: 0)
            }
        }
        scrollTracker.currentY = 0
    }

    private func handleLayoutChange() {
        if QuickSearchRouting.usesLegacySurfaces {
            pruneKeyboardSelection()
            return
        }
        let oldAnchor = scrollTracker.captureAnchor(
            visibleIDs: scrollTracker.displayedIDs,
            viewportHeight: scrollTracker.viewportHeight
        )
        let answerSignature = currentAnswerSignature
        if answerSignature.isEmpty {
            stopSummaryReadyAffordance()
        } else if answerSignature != observedAnswerSignature {
            observedAnswerSignature = answerSignature
            pendingSummaryReadyCheck = true
        }

        let rowsBefore = currentRows()
        let keepIDs: [String?] = [oldAnchor?.id, selectedID]
        let primaryNeedsExpansion = rowsBefore.requiresPrimaryExpansion(
            toKeep: keepIDs,
            expanded: showAllPrimary
        )
        let researchNeedsExpansion = !showsExpandedResearch
            && rowsBefore.research.contains { row in keepIDs.contains(row.id) }
        let partialNeedsExpansion = !showsExpandedPartials
            && rowsBefore.partial.contains { row in keepIDs.contains(row.id) }
        let willExpand = primaryNeedsExpansion || researchNeedsExpansion || partialNeedsExpansion
        let wasSkipping = skipNextAnchorCapture

        if !citations.ownsScroll, !wasSkipping, pendingAnchorSnapshot == nil, let anchor = oldAnchor,
           let captured = ReaderSearchAnchorPolicy.capture(
               oldY: scrollTracker.currentY,
               keyboardSelectionActive: keyboardSelectionActive,
               anchor: anchor,
               visibleIDs: scrollTracker.displayedIDs
           ) {
            pendingAnchorSnapshot = captured
            pendingAnchorRetries = 0
            scrollTracker.beginPendingAnchor()
        }

        var rows = rowsBefore
        if willExpand {
            // A prepend may push the anchored or selected row past the
            // collapsed five-row preview. Expand first so the anchor resolves
            // to the same row instead of a neighbor.
            if primaryNeedsExpansion { showAllPrimary = true }
            if researchNeedsExpansion { showResearchDisclosure = true }
            if partialNeedsExpansion { showPartial = true }
            skipNextAnchorCapture = true
            rows = composedRows(
                expanded: primaryNeedsExpansion ? true : showAllPrimary,
                researchOpen: researchNeedsExpansion ? true : showsExpandedResearch,
                partialOpen: partialNeedsExpansion ? true : showsExpandedPartials
            )
        } else {
            skipNextAnchorCapture = false
        }

        scrollTracker.displayedIDs = rows.visible.map(\.id)
        pruneKeyboardSelection(in: rows)
        if pendingAnchorSnapshot != nil || pendingSummaryReadyCheck {
            DispatchQueue.main.async { [self] in
                applyPendingAnchorAndSummaryReady()
            }
        }
    }

    private func applyPendingAnchorAndSummaryReady() {
        guard !citations.ownsScroll else {
            pendingAnchorSnapshot = nil
            return
        }
        if let snapshot = pendingAnchorSnapshot {
            let currentIDs = scrollTracker.displayedIDs
            if let resolved = ReaderSearchAnchorPolicy.resolve(snapshot, currentVisibleIDs: currentIDs),
               let currentOffset = scrollTracker.offset(for: resolved.id) {
                pendingAnchorSnapshot = nil
                pendingAnchorRetries = 0
                if let corrected = ReaderSearchAnchorPolicy.correctedY(
                    currentY: scrollTracker.currentY,
                    savedOffset: snapshot.anchor.offset,
                    currentOffset: currentOffset,
                    maxY: scrollTracker.maxY,
                    isDragging: scrollTracker.isDragging,
                    userMoved: scrollTracker.userMovedSinceCapture
                ) {
                    if abs(corrected - scrollTracker.currentY) > 0.5 {
                        scrollPosition.scrollTo(y: corrected)
                    }
                    scrollTracker.currentY = corrected
                }
            } else if pendingAnchorRetries < 2 {
                // Newly expanded/prepended rows may not have reported their
                // local frame yet. Retry briefly without touching selection.
                pendingAnchorRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [self] in
                    applyPendingAnchorAndSummaryReady()
                }
                return
            } else {
                pendingAnchorSnapshot = nil
                pendingAnchorRetries = 0
            }
        }
        if pendingSummaryReadyCheck {
            pendingSummaryReadyCheck = false
            let settled = scrollTracker.currentY
            if ReaderSearchAnchorPolicy.shouldOfferReturnToSummary(settledY: settled) {
                if !summaryReadyOffered {
                    summaryReadyOffered = true
                    onSummaryReadyChange(true)
                }
            } else if summaryReadyOffered {
                summaryReadyOffered = false
                onSummaryReadyChange(false)
            }
        }
    }

    private func abandonPendingConsent() {
        pendingConsent = nil
        if autoSearch.needsConsent {
            autoSearch.reset()
        }
    }

    private func clearTransientSurfaceState() {
        pendingConsent = nil
        archiveOpen = false
        aiExpanded = false
        selectedArchiveEntry = nil
        archiveReplayOrigin = .archiveBrowser
        archiveFilterFocused = false
        selectedID = nil
        keyboardSelectionActive = false
        focusedRowID = nil
        hoveredID = nil
        insightExpanded = false
        showAllPrimary = false
        showPartial = false
        showResearchDisclosure = false
        pendingAnchorSnapshot = nil
        pendingAnchorRetries = 0
        pendingSummaryReadyCheck = false
        skipNextAnchorCapture = false
        summaryReadyOffered = false
        lastAnnouncedFeedback = ""
        if !trimmedQuery.isEmpty {
            scrollPosition.scrollTo(y: 0)
            scrollTracker.currentY = 0
        }
    }

    private func reactivateSearchSurface() {
        if QuickSearchRouting.usesLegacySurfaces {
            activateIfNeeded()
            return
        }
        autoSearch.revalidateEnvironment()
        onSummaryReadyChange(false)
        // Deactivation already cleared archive/AI overlays and pending consent.
        // Re-activation resets only presentation state, so an archive request
        // arriving in the same update as a tab switch is preserved.
        pendingConsent = nil
        selectedID = nil
        keyboardSelectionActive = false
        focusedRowID = nil
        hoveredID = nil
        insightExpanded = false
        showAllPrimary = false
        showPartial = false
        showResearchDisclosure = false
        pendingAnchorSnapshot = nil
        pendingAnchorRetries = 0
        pendingSummaryReadyCheck = false
        skipNextAnchorCapture = false
        summaryReadyOffered = false
        lastAnnouncedFeedback = ""
        observedAnswerSignature = currentAnswerSignature
        scrollTracker.displayedIDs = currentRows().visible.map(\.id)
        scrollToTop(animated: false)
        activateIfNeeded()
        if archiveOpen, selectedArchiveEntry == nil {
            DispatchQueue.main.async { archiveFilterFocused = true }
        }
    }

    // MARK: - Legacy routing (internal fallback)

    private var legacyBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            legacySurfacePicker
            if let selectedArchiveEntry {
                archiveReplay(selectedArchiveEntry)
            } else {
                legacySurfaceContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
        .background(escapeButton)
    }

    private var legacySurfacePicker: some View {
        HStack(spacing: 4) {
            ForEach(QuickSearchSurface.allCases) { candidate in
                if surface == candidate {
                    legacySurfaceButton(candidate)
                        .buttonStyle(.borderedProminent)
                } else {
                    legacySurfaceButton(candidate)
                        .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func legacySurfaceButton(_ candidate: QuickSearchSurface) -> some View {
        Button {
            legacySelectSurface(candidate)
        } label: {
            Text(QuickSearchAccessibilityLabels.surface(candidate, language: language))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .controlSize(.small)
        .disabled(candidate == .ai && !settings.aiSearchEnabled)
        .accessibilityLabel(QuickSearchAccessibilityLabels.surface(candidate, language: language))
    }

    @ViewBuilder
    private var legacySurfaceContent: some View {
        switch surface {
        case .local: legacyLocalSearch
        case .web: legacyWebSearch
        case .ai: aiPanel
        case .archive: legacyArchiveBrowse
        }
    }

    private var legacyLocalSearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            legacyQueryField
            Text(L10n.string("reader.quickSearch.localHint", language: language))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emptyState(
                    L10n.string("reader.quickSearch.localPrompt", language: language),
                    systemImage: "magnifyingglass",
                    minHeight: 180
                )
            } else if model.localResults.isEmpty {
                emptyState(
                    L10n.string("reader.quickSearch.noResults", language: language),
                    systemImage: "doc.text.magnifyingglass",
                    minHeight: 180
                )
            } else {
                Text(L10n.string(
                    "reader.quickSearch.resultCount",
                    language: language,
                    regularResults.count + workspaceLocalResults.count
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(regularResults) { result in
                            legacyLocalResultRow(result)
                        }
                        if !workspaceLocalResults.isEmpty {
                            HStack(spacing: 5) {
                                Text("reader.quickSearch.workspaceSection".localized.uppercased())
                                    .font(.system(size: 8.5, weight: .black))
                                    .tracking(0.5)
                                    .foregroundStyle(.secondary)
                                Rectangle()
                                    .fill(Color(nsColor: .separatorColor).opacity(0.4))
                                    .frame(height: 1)
                            }
                            .padding(.top, 2)
                            ForEach(workspaceOtherResults) { result in
                                legacyLocalResultRow(result)
                            }
                            if !workspaceResearchResults.isEmpty {
                                WorkspaceResearchSearchDisclosureList(
                                    results: workspaceResearchResults,
                                    subjectTitles: model.workspaceSubjectTitles,
                                    activeRuns: model.workspaceActiveResearchRuns,
                                    language: language,
                                    onOpenResult: onOpenWorkspaceResult,
                                    onOpenSource: { url, _ in onOpenSource(url) },
                                    onExpandSubject: { subjectID in
                                        Task {
                                            let runs = await workspaceSearch.refreshActiveResearchRuns(subjectID: subjectID)
                                            model.workspaceActiveResearchRuns.removeAll { $0.subjectID == subjectID }
                                            model.workspaceActiveResearchRuns.append(contentsOf: runs)
                                        }
                                    }
                                )
                            }
                        }
                    }
                }
                .frame(maxHeight: resultsMaxHeight(470))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    private var legacyWebSearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                legacyQueryField
                Button(action: submitWebSearch) {
                    if model.isSearching {
                        ProgressView().controlSize(.small).frame(width: 20, height: 20)
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isSearching || model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(L10n.string("reader.quickSearch.submit", language: language))
            }
            Text(L10n.string("reader.quickSearch.webHint", language: language))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.isSearching {
                ProgressView(L10n.string("reader.quickSearch.searching", language: language))
                    .frame(
                        maxWidth: .infinity,
                        minHeight: fillsAvailableHeight ? nil : 120,
                        maxHeight: fillsAvailableHeight ? .infinity : nil
                    )
            } else if let error = model.error {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(L10n.string("reader.quickSearch.retry", language: language), action: submitWebSearch)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: fillsAvailableHeight ? nil : 120,
                    maxHeight: fillsAvailableHeight ? .infinity : nil
                )
            } else if !model.webHits.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.webHits, id: \.canonicalURL) { hit in
                            legacyWebResultRow(hit)
                        }
                    }
                }
                .frame(maxHeight: resultsMaxHeight(470))
            } else {
                emptyState(
                    L10n.string("reader.quickSearch.webPrompt", language: language),
                    systemImage: "globe",
                    minHeight: 160
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    private var legacyArchiveBrowse: some View {
        VStack(alignment: .leading, spacing: 8) {
            legacyQueryField
            if let storageError = archiveController.storageError {
                Text(L10n.string("settings.browser.aiSearchHistory.error", language: language, storageError))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AISearchArchiveView(
                entries: archiveController.entries,
                query: model.query,
                language: language,
                onSelect: { entry in
                    archiveReplayOrigin = .archiveBrowser
                    selectedArchiveEntry = entry
                    onSummaryReadyChange(false)
                },
                onCopy: { copy(AISearchArchiveView.restoredAnswer(for: $0).plainText(language)) },
                onOpenSource: openArchivedSource,
                onRemove: { pendingArchiveDeletion = $0 },
                maxHeight: archiveMaxHeight
            )
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    private var legacyQueryField: some View {
        TextField(
            L10n.string("reader.quickSearch.query", language: language),
            text: $model.query
        )
        .textFieldStyle(.roundedBorder)
        .focused($queryFocused)
        .onSubmit {
            if surface == .web { submitWebSearch() }
            if surface == .local { refreshLocalResults() }
        }
        .accessibilityLabel(L10n.string("reader.quickSearch.query", language: language))
    }

    private func legacyLocalResultRow(_ result: QuickSearchResult) -> some View {
        let title = resultTitle(result)
        let subtitle = resultSubtitle(result)
        let presentation = model.presentation(for: result)
        var metaParts: [String] = []
        if let source = presentation?.sourceName, !source.isEmpty {
            metaParts.append(source)
        }
        if let date = dateLabel(for: presentation) {
            metaParts.append(date)
        }
        switch presentation?.readState ?? .unknown {
        case .read: metaParts.append(L10n.string("reader.quickSearch.read", language: language))
        case .unread: metaParts.append(L10n.string("reader.quickSearch.unread", language: language))
        case .unknown: break
        }
        let meta = metaParts.joined(separator: " · ")
        let canReplayArchive: Bool = {
            if case .archive = result { return true }
            return false
        }()
        let workspaceResult: WorkspaceSearchResult? = {
            if case let .workspace(result) = result { return result }
            return nil
        }()
        return Button {
            if case .archive(let entry) = result {
                legacySelectSurface(.archive)
                selectedArchiveEntry = entry
            } else if let workspaceResult {
                onOpenWorkspaceResult(workspaceResult)
            } else if let url = Self.allowedReaderURL(for: result) {
                onOpenResult(url)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .contentShape(Rectangle())
            .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!canReplayArchive && workspaceResult == nil && Self.allowedReaderURL(for: result) == nil)
        .contextMenu {
            if let workspaceResult {
                Button("reader.quickSearch.openWorkspace".localized) {
                    onOpenWorkspaceResult(workspaceResult)
                }
            }
        }
        .accessibilityLabel([title, meta.isEmpty ? subtitle : meta]
            .filter { !$0.isEmpty }
            .joined(separator: ", "))
    }

    private func legacyWebResultRow(_ hit: SearchHit) -> some View {
        let destination = Self.allowedReaderURL(for: hit)
        return Button {
            guard let destination else { return }
            onOpenResult(destination)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(hit.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !hit.snippet.isEmpty {
                    Text(hit.snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
                Text(hit.domain)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .contentShape(Rectangle())
            .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(destination == nil)
        .accessibilityLabel(L10n.string("reader.quickSearch.result", language: language, hit.title, hit.domain))
    }

    private func legacySelectSurface(_ nextSurface: QuickSearchSurface) {
        guard nextSurface != .ai || settings.aiSearchEnabled else { return }
        var quickQuery = model.query
        var aiQuestion = aiModel.question
        QuickSearchSurface.transferDraft(
            from: surface,
            to: nextSurface,
            quickQuery: &quickQuery,
            aiQuestion: &aiQuestion
        )
        model.query = quickQuery
        aiModel.question = aiQuestion
        surface = nextSurface
        selectedArchiveEntry = nil
        queryFocused = nextSurface != .ai
        if nextSurface == .ai { aiModel.present() }
    }

    // MARK: - Shared legacy helpers

    private func emptyState(_ title: String, systemImage: String, minHeight: CGFloat) -> some View {
        ContentUnavailableView(title, systemImage: systemImage)
            .frame(
                maxWidth: .infinity,
                minHeight: fillsAvailableHeight ? nil : minHeight,
                maxHeight: fillsAvailableHeight ? .infinity : nil
            )
    }

    private func resultsMaxHeight(_ fallback: CGFloat) -> CGFloat? {
        fillsAvailableHeight ? .infinity : fallback
    }

    private var answerMaxHeight: CGFloat {
        guard fillsAvailableHeight else { return 360 }
        let chrome: CGFloat = aiExpanded ? 250 : 230
        return min(360, max(140, availableHeight - chrome))
    }

    private var archiveMaxHeight: CGFloat {
        fillsAvailableHeight ? max(160, availableHeight - 120) : 460
    }

    private var replayMaxHeight: CGFloat {
        fillsAvailableHeight ? max(160, availableHeight - 160) : 400
    }

    private func activateIfNeeded() {
        guard isActive else { return }
        if QuickSearchRouting.usesLegacySurfaces {
            if surface == .local { refreshLocalResults() }
            if surface == .ai { aiModel.present() }
            queryFocused = surface != .ai
            return
        }
        refreshLocalResults()
        if isResultsLayer { requestFieldFocus() }
    }

    private func resultTitle(_ result: QuickSearchResult) -> String {
        switch result {
        case .news(let item): return item.displayTitle
        case .readerHistory(let entry): return entry.title
        case .archive(let entry): return entry.query
        case .workspace(let result):
            switch result {
            case let .subject(_, title, _, _): return title
            case let .report(_, _, title, _, _): return title
            case let .evidence(_, _, title, _, _): return title
            case let .answer(_, query, _, _): return query
            }
        }
    }

    private func resultSubtitle(_ result: QuickSearchResult) -> String {
        switch result {
        case .news(let item): return item.url
        case .readerHistory(let entry): return entry.host
        case .archive(let entry): return entry.pageTitle ?? entry.answer.oneLine
        case .workspace(let result):
            switch result {
            case .subject:
                return "workspace.result.subject".localized
            case .report:
                return "workspace.result.report".localized
            case .evidence:
                return "workspace.result.evidence".localized
            case .answer:
                return "workspace.result.answer".localized
            }
        }
    }

    private var regularResults: [QuickSearchResult] {
        model.localResults.filter {
            if case .workspace = $0 { return false }
            return true
        }
    }

    private var workspaceLocalResults: [QuickSearchResult] {
        model.localResults.filter {
            if case .workspace = $0 { return true }
            return false
        }
    }

    private var workspaceResearchResults: [WorkspaceSearchResult] {
        workspaceLocalResults.compactMap { result in
            guard case let .workspace(workspaceResult) = result,
                  workspaceResult.isResearchMatch else { return nil }
            return workspaceResult
        }
    }

    private var workspaceOtherResults: [QuickSearchResult] {
        workspaceLocalResults.filter { result in
            guard case let .workspace(workspaceResult) = result else { return false }
            return !workspaceResult.isResearchMatch
        }
    }

    // MARK: - Workspace and web actions

    private var trimmedQuery: String {
        model.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The globe action is labelled once the list already has local content;
    /// an unmarked icon alone is not a discoverable supplement action.
    private var webActionTitle: String {
        if model.localResults.isEmpty, model.localPartialResults.isEmpty {
            return L10n.string("reader.quickSearch.webAction", language: language)
        }
        return L10n.string("reader.quickSearch.webSupplement", language: language)
    }

    private func loadWorkspaceResults() async {
        let query = trimmedQuery
        guard !query.isEmpty else {
            workspaceMetadata = [:]
            workspacePartialResults = []
            workspaceTruncated = false
            model.workspaceResults = []
            model.workspaceSubjectTitles = [:]
            model.workspaceActiveResearchRuns = []
            refreshLocalResults()
            return
        }

        do {
            try await Task.sleep(for: .milliseconds(200))
        } catch {
            return
        }
        guard !Task.isCancelled,
              trimmedQuery == query
        else { return }

        let response = await workspaceSearch.searchLocal(query, scopes: .all, limit: 8)
        guard !Task.isCancelled,
              trimmedQuery == query
        else { return }

        workspaceMetadata = response.metadata
        workspacePartialResults = response.partialResults
        workspaceTruncated = response.truncated
        model.workspaceResults = response.results
        model.workspaceSubjectTitles = response.subjectTitles
        model.workspaceActiveResearchRuns = response.activeResearchRuns
        refreshLocalResults(querySnapshot: query)
    }

    private func refreshLocalResults(querySnapshot: String? = nil) {
        let query = querySnapshot ?? model.query
        model.searchLocal(
            query: query,
            newsItems: activeNewsItems,
            readingHistory: readingHistory,
            archiveEntries: archiveController.entries,
            workspaceResults: filteredWorkspaceResults(model.workspaceResults),
            workspaceSubjectTitles: model.workspaceSubjectTitles,
            workspaceActiveResearchRuns: model.workspaceActiveResearchRuns,
            allWorkspaceResults: model.workspaceResults,
            workspaceMetadata: workspaceMetadata,
            workspacePartialResults: filteredWorkspaceResults(workspacePartialResults),
            workspaceTruncated: workspaceTruncated
        )
    }

    private func filteredWorkspaceResults(_ results: [WorkspaceSearchResult]) -> [WorkspaceSearchResult] {
        guard !researchReadingEnabled else { return results }
        return results.filter { result in
            switch result {
            case .report, .evidence: return false
            case .subject, .answer: return true
            }
        }
    }

    private func submitWebSearch() {
        // `isSearching` covers the gateway call; `webStartPending` covers the
        // window before it starts. Both must block a second dispatch, or a
        // double click spends two tickets.
        guard !model.isSearching, !model.webStartPending else { return }
        let query = trimmedQuery
        guard !query.isEmpty else {
            requestFieldFocus()
            return
        }

        webTask?.cancel()
        let ticket = model.beginWebSearch(query: query, recency: model.webRecency)

        webTask = Task { @MainActor in
            let keys = await SearchKeyStore.loadAll()
            // A cancel or a newer submission invalidates this ticket before the
            // request starts; no provider is called in that case.
            guard !Task.isCancelled, model.isCurrentWebTicket(ticket) else {
                model.abandonWebSearch(ticket)
                return
            }
            await model.searchWeb(
                query: ticket.query,
                language: language,
                enabledProviders: settings.enabledSearchProviders,
                keys: keys,
                gateway: webGateway,
                recency: ticket.recency
            )
            model.completeWebSearch(ticket, cancelled: Task.isCancelled)
        }
    }

    /// One submit runs the web lookup and the optional summary. There is no
    /// mode picker and no second button: local rows are already on screen.
    ///
    /// Every entry point (Return, ⌘↩, the round arrow, the hidden shortcut)
    /// converges here. The order is deliberate: visible search layer, native
    /// IME state, non-empty query, live restriction, consent state, then
    /// same-run busy. Repeated submits never stop or dispatch twice.
    private func submitAutoSearch() {
        guard isActive else { return }
        if searchField.hasMarkedText || isComposing { return }
        if QuickSearchRouting.usesLegacySurfaces {
            submitWebSearch()
            return
        }
        guard isPlainSearchPage else { return }
        let query = trimmedQuery
        guard !query.isEmpty else {
            requestFieldFocus()
            return
        }
        let restriction = ReaderAutoSearchIntentDetector.liveRestriction(
            query: query,
            isPrivate: privateReadingContext,
            isOnline: networkOnline
        )
        guard restriction == nil else {
            requestFieldFocus()
            return
        }
        let consent = settings.readerAutoSearchConsent
        if consent == .off || consent == .localOnly {
            requestFieldFocus()
            return
        }
        if autoSearch.needsConsent || pendingConsent != nil {
            // The prompt is already waiting for an explicit choice. Repeating
            // Return/⌘↩/arrow must not answer it or dispatch anything.
            requestFieldFocus()
            return
        }
        if isAutoBusy, autoSearch.isCurrentQuery(query) {
            requestFieldFocus()
            return
        }
        if autoSearch.isCurrentQuery(query),
           (autoSearch.notes.contains(.automaticBudgetUnavailable)
            || autoSearch.notes.contains(.automaticQuotaUnavailable)) {
            // A spent or unverifiable automatic search budget gets an
            // explanation, not a retry loop.
            requestFieldFocus()
            return
        }
        insightExpanded = false
        pendingSummaryReadyCheck = false
        stopSummaryReadyAffordance()
        if consent == .notAsked {
            autoSearch.submit(
                query: query,
                settings: settings,
                isPrivate: privateReadingContext,
                localResults: autoSearchLocalResults()
            )
            pendingConsent = autoSearch.needsConsent
                ? PendingConsent(
                    query: query,
                    inputRevision: inputRevision,
                    sessionRevision: autoSearch.revision,
                    queryIdentity: Self.queryIdentity(query)
                )
                : nil
            requestFieldFocus()
            return
        }
        skipNextAnchorCapture = true
        pendingAnchorSnapshot = nil
        autoSearch.submit(
            query: query,
            settings: settings,
            isPrivate: privateReadingContext,
            localResults: autoSearchLocalResults()
        )
        pendingConsent = nil
        scrollToTop(animated: false)
        // A mouse click on the submit control must not leave the rail without
        // a first responder: typing, IME and the arrow keys keep working.
        requestFieldFocus()
    }

    /// Snapshot of the rows already shown. The service only uses these for
    /// URL de-duplication and the local-only signal; it never builds an index.
    private func autoSearchLocalResults() -> [ReaderAutoSearchLocalResult] {
        (model.localResults + model.localPartialResults).map { result in
            let presentation = model.presentation(for: result)
            let url = presentation?.identityKey
                ?? Self.allowedReaderURL(for: result)?.absoluteString
            switch result {
            case .news(let item):
                return ReaderAutoSearchLocalResult(
                    id: result.id,
                    title: item.displayTitle,
                    url: url ?? item.url,
                    subtitle: item.source.displayName,
                    kind: .news
                )
            case .readerHistory(let entry):
                return ReaderAutoSearchLocalResult(
                    id: result.id,
                    title: entry.title,
                    url: url ?? entry.url,
                    subtitle: entry.host,
                    kind: .history
                )
            case .archive(let entry):
                return ReaderAutoSearchLocalResult(
                    id: result.id,
                    title: entry.query,
                    url: entry.pageURL,
                    subtitle: entry.pageTitle,
                    kind: .archive
                )
            case .workspace:
                return ReaderAutoSearchLocalResult(
                    id: result.id,
                    title: resultTitle(result),
                    url: presentation?.identityKey,
                    subtitle: presentation?.sourceName,
                    kind: .workspace
                )
            }
        }
    }

    private func cancelWebWork(clearCompleted: Bool) {
        webTask?.cancel()
        webTask = nil
        // The model invalidates the sequence itself, so a task still reading
        // provider keys cannot dispatch after the user cancelled.
        model.cancelWebSearch(clearCompleted: clearCompleted)
    }

    /// The rail briefly hides the search pane when the reader opens the
    /// overview tab. Stop an in-flight request but keep a finished result list
    /// so coming back does not require another ticket.
    private func pauseWebWork() {
        cancelWebWork(clearCompleted: false)
    }

    private func pauseAutoSearch() {
        autoSearch.cancel(preserveResults: true)
    }

    private func pruneKeyboardSelection(in rows: ReaderSearchRows? = nil) {
        guard let selectedID else { return }
        if !QuickSearchRouting.usesLegacySurfaces {
            let current = rows ?? currentRows()
            guard current.row(id: selectedID) == nil else { return }
        } else {
            guard !navigableIDs.contains(selectedID) else { return }
        }
        self.selectedID = nil
        keyboardSelectionActive = false
        if focusedRowID == selectedID { focusedRowID = nil }
    }

    private func preserveWebWorkAcrossClose() {
        cancelWebWork(clearCompleted: false)
    }

    private func cancelWebSearchFromUI() {
        cancelWebWork(clearCompleted: false)
    }

    private func openArchivedSource(_ url: URL) {
        guard let allowedURL = ReaderNavigationPolicy.allowedURL(url.absoluteString) else { return }
        onOpenSource(allowedURL)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Formatting

    static func allowedReaderURL(for result: QuickSearchResult) -> URL? {
        switch result {
        case .news(let item):
            return ReaderNavigationPolicy.allowedURL(item.readerURL ?? item.url)
        case .readerHistory(let entry):
            return ReaderNavigationPolicy.allowedURL(entry.url)
        case .archive, .workspace:
            return nil
        }
    }

    static func allowedReaderURL(for hit: SearchHit) -> URL? {
        ReaderNavigationPolicy.allowedURL(hit.url)
    }

    private static func webRowID(_ candidate: QuickSearchWebCandidate) -> String {
        "web:" + candidate.id
    }

    private static func formatDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    private func dateLabel(for presentation: QuickSearchResultPresentation?) -> String? {
        guard let presentation, let date = presentation.publishedAt else { return nil }
        return Self.dateLabel(date, kind: presentation.dateKind, language: language)
    }

    /// One date line with the fact it represents. The publication date, the
    /// local visit time, the archive time and the report generation time never
    /// share an unlabelled format.
    static func dateLabel(
        _ date: Date,
        kind: QuickSearchDateKind?,
        language: AppLanguage
    ) -> String {
        let formatted = formatDate(date)
        let key: String
        switch kind {
        case .published: key = "reader.quickSearch.date.published"
        case .visited: key = "reader.quickSearch.date.visited"
        case .archived: key = "reader.quickSearch.date.archived"
        case .generated: key = "reader.quickSearch.date.generated"
        case nil: return formatted
        }
        return L10n.string(key, language: language, formatted)
    }

    private static func recencyLabel(_ recency: SearchRecency, language: AppLanguage) -> String {
        switch recency {
        case .day:
            return L10n.string("research.method.recency.24h", language: language)
        case .week:
            return L10n.string("research.method.recency.7d", language: language)
        case .month:
            return L10n.string("research.method.recency.30d", language: language)
        case .quarter:
            return L10n.string("research.method.recency.90d", language: language)
        case .year:
            return L10n.string("research.method.recency.1y", language: language)
        case .all:
            return L10n.string("research.method.recency.all", language: language)
        }
    }

    /// The same window in the reader's words: "近 30 天" / "Last 30 days".
    private static func recencyWindowLabel(_ recency: SearchRecency, language: AppLanguage) -> String {
        if recency == .all {
            return L10n.string("reader.quickSearch.webWindowAny", language: language)
        }
        return L10n.string("reader.quickSearch.webWindowPrefix", language: language)
            + " " + recencyLabel(recency, language: language)
    }

    private static func widerRecency(after recency: SearchRecency) -> SearchRecency? {
        switch recency {
        case .day: return .week
        case .week: return .month
        case .month: return .quarter
        case .quarter: return .year
        case .year: return .all
        case .all: return nil
        }
    }

    /// Highlights every query segment that occurs verbatim in the text. CJK
    /// compounds and model names stay readable because the original string is
    /// never normalized for display, only for matching.
    static func highlighted(_ text: String, query: String) -> Text {
        let query = QuickSearchText.makeQuery(query)
        var needleSet = Set<String>()
        for term in query.terms {
            needleSet.insert(term.text)
            if term.isCJKOnly {
                // A CJK compound may match through its bigrams in a longer
                // sentence; highlight those pieces when the whole term is not
                // present verbatim.
                term.cjkBigrams.forEach { needleSet.insert($0) }
            }
        }
        var needles = Array(needleSet.filter { !$0.isEmpty })
        needles.sort { $0.count > $1.count }
        guard !needles.isEmpty else { return Text(text) }

        let string = text as NSString
        guard string.length > 0 else { return Text(text) }
        var ranges: [NSRange] = []

        for needle in needles {
            var search = NSRange(location: 0, length: string.length)
            while search.length > 0 {
                let found = string.range(
                    of: needle,
                    options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                    range: search
                )
                guard found.location != NSNotFound, found.length > 0 else { break }
                if !ranges.contains(where: { NSIntersectionRange($0, found).length > 0 }) {
                    ranges.append(found)
                }
                let next = found.upperBound
                guard next < string.length else { break }
                search = NSRange(location: next, length: string.length - next)
            }
        }

        guard !ranges.isEmpty else { return Text(text) }
        ranges.sort { $0.location < $1.location }
        var output = Text("")
        var cursor = 0
        for range in ranges {
            if range.location > cursor {
                output = output + Text(string.substring(with: NSRange(
                    location: cursor,
                    length: range.location - cursor
                )))
            }
            output = output + Text(string.substring(with: range)).bold().foregroundStyle(Color.accentColor)
            cursor = range.upperBound
        }
        if cursor < string.length {
            output = output + Text(string.substring(from: cursor))
        }
        return output
    }
}

// MARK: - Search input helpers

private struct PendingConsent: Equatable {
    let query: String
    let inputRevision: Int
    let sessionRevision: Int
    let queryIdentity: String
}

private enum ArchiveReplayOrigin: Equatable {
    case archiveBrowser
    case row(String)
}

private struct ReaderSearchRowFrame: Equatable, Sendable {
    let minY: CGFloat
    let maxY: CGFloat
}

private struct ReaderSearchScrollMetrics: Equatable, Sendable {
    let y: CGFloat
    let maxY: CGFloat
    let viewportHeight: CGFloat
}

/// View-owned scroll geometry. It is intentionally not observable: geometry
/// callbacks update it on the main thread without invalidating the row body
/// on every scroll tick.
private final class ReaderSearchScrollTracker {
    var displayedIDs: [String] = []
    var currentY: CGFloat = 0
    var maxY: CGFloat = 0
    var viewportHeight: CGFloat = 0
    private(set) var isDragging = false
    private(set) var userMovedSinceCapture = false
    private var frames: [String: ReaderSearchRowFrame] = [:]

    func updateFrame(id: String, minY: CGFloat, maxY: CGFloat) {
        frames[id] = ReaderSearchRowFrame(minY: minY, maxY: maxY)
    }

    func updateScroll(y: CGFloat, maxY: CGFloat, viewportHeight: CGFloat, oldY: CGFloat, hasPendingAnchor: Bool) {
        if hasPendingAnchor, isDragging, abs(y - currentY) > 0.5 {
            userMovedSinceCapture = true
        }
        currentY = y
        self.maxY = maxY
        self.viewportHeight = viewportHeight
    }

    func setDragging(_ dragging: Bool, hasPendingAnchor: Bool) {
        isDragging = dragging
        if dragging, hasPendingAnchor {
            userMovedSinceCapture = true
        }
    }

    func beginPendingAnchor() {
        userMovedSinceCapture = false
    }

    func captureAnchor(visibleIDs: [String], viewportHeight: CGFloat) -> ReaderSearchReadingAnchor? {
        for id in visibleIDs {
            guard let frame = frames[id] else { continue }
            if frame.maxY > 0 {
                return ReaderSearchReadingAnchor(id: id, offset: frame.minY)
            }
        }
        if let first = visibleIDs.first, let frame = frames[first] {
            return ReaderSearchReadingAnchor(id: first, offset: frame.minY)
        }
        return nil
    }

    func offset(for id: String) -> CGFloat? {
        frames[id]?.minY
    }

    func isRowVisible(_ id: String, viewportHeight: CGFloat) -> Bool {
        guard let frame = frames[id] else { return false }
        let height = viewportHeight > 0 ? viewportHeight : self.viewportHeight
        return frame.maxY > 0 && frame.minY < height
    }
}

// MARK: - Native search field

@MainActor
private final class SearchFieldReference {
    weak var field: NSSearchField?

    var hasMarkedText: Bool {
        (field?.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }
}

/// A native search field so ↑/↓, Return, ⌘↩ and Escape are real key commands,
/// not text-field guesses. IME composition consumes its own keys first, so a
/// Chinese candidate commit never opens a result.
private struct QuickSearchInput: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let help: String
    let focusRequest: Int
    let isFocused: Bool
    let onSubmit: () -> Void
    let onWebSubmit: () -> Void
    let onMoveSelection: (Int) -> Void
    let onEscape: () -> Void
    let onCompositionChange: (Bool) -> Void
    let onFocusChange: (Bool) -> Void
    let reference: SearchFieldReference

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> QuickSearchField {
        let field = QuickSearchField()
        field.installCustomCell()
        reference.field = field
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilityHelp(help)
        field.toolTip = help
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        // The outer SwiftUI shell draws the focus ring around the whole field.
        field.focusRingType = .none
        field.isBordered = false
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.font = .systemFont(ofSize: 14, weight: .regular)
        field.controlSize = .regular
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchAction(_:))
        field.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onWebSubmit()
        }
        field.onAbortEditing = { [weak coordinator = context.coordinator, weak field] in
            coordinator?.willAbortEditing(field)
        }
        return field
    }

    func updateNSView(_ nsView: QuickSearchField, context: Context) {
        context.coordinator.parent = self
        nsView.placeholderString = placeholder
        nsView.setAccessibilityLabel(accessibilityLabel)
        nsView.setAccessibilityHelp(help)
        nsView.toolTip = help
        nsView.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onWebSubmit()
        }
        context.coordinator.observeWindowIfNeeded(nsView.window)
        // Never overwrite marked text: the field editor owns the composition
        // until the input method commits it.
        if (nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           nsView.stringValue != text {
            nsView.stringValue = text
        }
        if isFocused, context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            context.coordinator.lastIsFocused = true
            if let window = nsView.window {
                if window.firstResponder !== nsView.currentEditor() {
                    window.makeFirstResponder(nsView)
                }
            } else {
                // The view is being built before the rail has a window. Focus
                // when it attaches instead of losing the one-shot request.
                nsView.wantsFocus = true
            }
        } else if !isFocused {
            // Release the field editor only when this view actually owned
            // focus. Resigning on every update fights the user's click: a
            // click focuses the field, SwiftUI re-renders, and the next
            // update would immediately take focus away again.
            let wasFocused = context.coordinator.lastIsFocused
            context.coordinator.lastIsFocused = false
            nsView.wantsFocus = false
            if wasFocused {
                if let editor = nsView.currentEditor(),
                   nsView.window?.firstResponder === editor {
                    nsView.window?.makeFirstResponder(nil)
                }
            }
        } else {
            context.coordinator.lastIsFocused = true
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: QuickSearchInput
        var lastFocusRequest = -1
        /// Whether the field editor currently belongs to this field. Focus is
        /// released only on a real true→false transition, never on every
        /// re-render.
        var lastIsFocused = false
        private var lastComposing = false
        private var didAbortEditing = false
        private var reportedEditorFocus = false
        private weak var observedField: NSSearchField?
        private weak var observedEditor: NSTextView?
        private weak var observedWindow: NSWindow?

        init(parent: QuickSearchInput) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            didAbortEditing = false
            observeCompositionEnd(in: field)
            reportComposition(in: field)
            reportFocus(true)
        }

        func willAbortEditing(_ field: QuickSearchField?) {
            didAbortEditing = true
            if let field { reportComposition(in: field) }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            guard !didAbortEditing else { return }
            observeCompositionEnd(in: field)
            reportComposition(in: field)
            // An active input method owns the field's marked text. Keep the
            // draft in the field and leave the search model untouched until
            // the composition is committed or discarded.
            guard !isComposing(in: field) else { return }
            syncText(from: field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            if didAbortEditing {
                // Abort discards the edited/composed text; restore the last
                // committed binding instead of publishing the discarded pinyin.
                field.stringValue = parent.text
                finishComposition()
                reportFocus(false)
                return
            }
            // A field editor that ends while an IME composition was active
            // discards the uncommitted romanization. The editor may already
            // report no marked text by the time this notification arrives, so
            // use the tracked composition state rather than the live editor.
            if !lastComposing, !isComposing(in: field) {
                syncText(from: field)
            }
            // Ending editing discards any in-flight composition; the view must
            // not stay stuck in the composing state after the editor is gone.
            finishComposition()
            reportFocus(false)
        }

        private func finishComposition() {
            guard lastComposing else { return }
            lastComposing = false
            let callback = parent.onCompositionChange
            DispatchQueue.main.async { callback(false) }
        }

        /// Covers the search field's own cancel button, which changes the
        /// string outside the normal text-change notification path.
        @objc func searchAction(_ sender: NSSearchField) {
            guard !didAbortEditing else { return }
            // `sendsSearchStringImmediately` fires this action on every
            // keystroke. While the input method is composing, `stringValue`
            // holds the romanization, so syncing it here would publish
            // "pingguo" as the query and make SwiftUI re-render in the middle
            // of the composition. The committed text arrives through
            // `controlTextDidChange` or `editorTextDidChange`.
            reportComposition(in: sender)
            guard !isComposing(in: sender) else { return }
            syncText(from: sender)
        }

        private func isComposing(in field: NSSearchField) -> Bool {
            (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        }

        /// Reports only boolean transitions. SwiftUI never sees the uncommitted
        /// romanization, only that an IME owns the editor right now.
        private func reportComposition(in field: NSSearchField) {
            let composing = isComposing(in: field)
            guard composing != lastComposing else { return }
            lastComposing = composing
            let callback = parent.onCompositionChange
            DispatchQueue.main.async { callback(composing) }
        }

        private func reportFocus(_ focused: Bool) {
            guard focused != reportedEditorFocus else { return }
            reportedEditorFocus = focused
            let callback = parent.onFocusChange
            DispatchQueue.main.async { callback(focused) }
        }

        func observeWindowIfNeeded(_ window: NSWindow?) {
            guard observedWindow !== window else { return }
            if let old = observedWindow {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSWindow.didResignKeyNotification,
                    object: old
                )
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSWindow.didBecomeKeyNotification,
                    object: old
                )
            }
            observedWindow = window
            guard let window else {
                if reportedEditorFocus { reportFocus(false) }
                return
            }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidResignKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidBecomeKey(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
        }

        @objc private func windowDidResignKey(_ notification: Notification) {
            reportFocus(false)
        }

        @objc private func windowDidBecomeKey(_ notification: Notification) {
            guard let window = observedWindow,
                  let field = observedField,
                  let editor = field.currentEditor(),
                  window.firstResponder === editor
            else { return }
            reportFocus(true)
        }

        /// A candidate pick or a discarded composition can end without another
        /// `controlTextDidChange`. Watch the field editor so the committed text
        /// is still handed to the model exactly once.
        private func observeCompositionEnd(in field: NSSearchField) {
            guard let editor = field.currentEditor() as? NSTextView else { return }
            guard observedEditor !== editor else { return }
            if let old = observedEditor {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSText.didChangeNotification,
                    object: old
                )
            }
            observedField = field
            observedEditor = editor
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(editorTextDidChange(_:)),
                name: NSText.didChangeNotification,
                object: editor
            )
        }

        @objc private func editorTextDidChange(_ notification: Notification) {
            guard !didAbortEditing,
                  let editor = notification.object as? NSTextView,
                  let field = observedField,
                  field.currentEditor() === editor
            else { return }
            reportComposition(in: field)
            guard !editor.hasMarkedText() else { return }
            syncText(from: field)
        }

        private func syncText(from field: NSSearchField) {
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            // Arrows, Return and Escape during composition belong to the input
            // method: they choose a candidate, not a search result.
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveSelection(-1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveSelection(1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                    parent.onWebSubmit()
                } else {
                    parent.onSubmit()
                }
                return true
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onWebSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

/// Explicit, mutually exclusive native regions inside the borderless search
/// field: magnifier on the left, editable/placeholder text in the middle and
/// the AppKit clear button on the right. The same rects feed drawing, title,
/// field-editor placement and the public `*Bounds` properties, so there is no
/// second inset and no overlap at the first character or cursor.
enum QuickSearchFieldLayout {
    static let leadingInset: CGFloat = 8
    static let trailingInset: CGFloat = 8
    static let iconSide: CGFloat = 16
    static let clearSide: CGFloat = 16
    static let iconTextGap: CGFloat = 6
    static let textClearGap: CGFloat = 6

    struct Rects {
        let icon: NSRect
        let text: NSRect
        let clear: NSRect
    }

    static func rects(forBounds bounds: NSRect) -> Rects {
        let width = max(0, bounds.width)
        let height = max(0, bounds.height)
        let leading = min(leadingInset, width)
        let trailing = min(trailingInset, width)
        let icon = min(iconSide, max(0, height), max(0, width - leading))
        let clear = min(clearSide, max(0, height), max(0, width - trailing))
        let iconRect = NSRect(
            x: bounds.minX + leading,
            y: bounds.midY - icon / 2,
            width: icon,
            height: icon
        )
        let clearRect = NSRect(
            x: bounds.maxX - trailing - clear,
            y: bounds.midY - clear / 2,
            width: clear,
            height: clear
        )
        let textMinX = min(bounds.maxX, iconRect.maxX + iconTextGap)
        let textMaxX = max(textMinX, clearRect.minX - textClearGap)
        let textRect = NSRect(
            x: textMinX,
            y: bounds.minY,
            width: max(0, textMaxX - textMinX),
            height: height
        )
        return Rects(icon: iconRect, text: textRect, clear: clearRect)
    }

    /// AppKit's field-editor focus clip expands the editor frame by a small
    /// fixed margin (about 2.5pt horizontally). Keep the editor rect inset
    /// from the same text lane so the visible clip stays between icon and
    /// clear button instead of reaching into either control.
    static let editorFocusInset: CGFloat = 3

    static func editorRect(forBounds bounds: NSRect) -> NSRect {
        let text = rects(forBounds: bounds).text
        let dx = min(editorFocusInset, text.width / 2)
        return text.insetBy(dx: dx, dy: 0)
    }
}

/// The three search rectangles drive drawing, hit testing and the public
/// `*Bounds` properties. AppKit's actual field-editor placement passes the
/// control's full bounds to the cell's select/edit hooks rather than
/// consulting `searchTextRect`, so those hooks also place the editor from the
/// same full-bounds layout exactly once.
private final class QuickSearchFieldCell: NSSearchFieldCell {
    override func searchButtonRect(forBounds rect: NSRect) -> NSRect {
        QuickSearchFieldLayout.rects(forBounds: rect).icon
    }

    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        QuickSearchFieldLayout.rects(forBounds: rect).text
    }

    override func cancelButtonRect(forBounds rect: NSRect) -> NSRect {
        QuickSearchFieldLayout.rects(forBounds: rect).clear
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(
            withFrame: QuickSearchFieldLayout.editorRect(forBounds: controlView.bounds),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        super.edit(
            withFrame: QuickSearchFieldLayout.editorRect(forBounds: controlView.bounds),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            event: event
        )
    }
}

private final class QuickSearchField: NSSearchField {
    var onCommandReturn: (() -> Void)?
    var onAbortEditing: (() -> Void)?
    var wantsFocus = false

    func installCustomCell() {
        guard !(cell is QuickSearchFieldCell) else { return }
        let custom = QuickSearchFieldCell(textCell: stringValue)
        custom.isEditable = true
        custom.isSelectable = true
        custom.isScrollable = true
        custom.wraps = false
        custom.usesSingleLineMode = true
        custom.isBordered = false
        custom.drawsBackground = false
        custom.focusRingType = .none
        cell = custom
    }

    /// The borderless field is laid out as the exact frame SwiftUI assigns.
    /// AppKit's default search-field alignment inset would otherwise expand the
    /// view 2pt past each edge of the rail's 16pt inset.
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    /// NSSearchField's public bounds properties do not consult a custom cell on
    /// every OS release, so return the same single source of truth explicitly.
    override var searchTextBounds: NSRect {
        QuickSearchFieldLayout.rects(forBounds: bounds).text
    }

    override var searchButtonBounds: NSRect {
        QuickSearchFieldLayout.rects(forBounds: bounds).icon
    }

    override var cancelButtonBounds: NSRect {
        QuickSearchFieldLayout.rects(forBounds: bounds).clear
    }

    /// Clicking the magnifier only focuses the field. It must never submit or
    /// steal the field editor from an active composition.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard searchButtonBounds.contains(point) else {
            super.mouseDown(with: event)
            return
        }
        guard let window else { return }
        if let editor = currentEditor() {
            window.makeFirstResponder(editor)
        } else {
            window.makeFirstResponder(self)
        }
    }

    override func abortEditing() -> Bool {
        onAbortEditing?()
        return super.abortEditing()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard wantsFocus, let window else { return }
        wantsFocus = false
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            if window.firstResponder !== self.currentEditor() {
                window.makeFirstResponder(self)
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if event.type == .keyDown,
           isReturn,
           (currentEditor() as? NSTextView)?.hasMarkedText() != true,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
            onCommandReturn?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Submit arrow

/// The single accent control beside the native search field. It is deliberately
/// not focusable: clicking it must never take the field editor away from typing
/// or an active Chinese composition. The visual circle is 24pt inside a 30pt
/// hit frame; the arrow and stop icons share one fixed frame so they never shift.
private struct QuickSearchSubmitArrow: View {
    let isBusy: Bool
    let isEnabled: Bool
    let language: AppLanguage
    let helpText: String
    let action: () -> Void

    @Environment(\.newsBarTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var hovered = false

    private var retro: Bool { theme == .retroEditorial }
    private var increasedContrast: Bool { colorSchemeContrast == .increased }
    private var active: Bool { isEnabled || isBusy }

    private var backgroundFill: Color {
        if !active {
            return retro
                ? RetroEditorialTokens.ink.opacity(0.08)
                : Color(nsColor: .quaternaryLabelColor).opacity(0.45)
        }
        if increasedContrast && !retro { return Color(nsColor: .labelColor) }
        return retro ? RetroEditorialTokens.brick : Color(nsColor: .controlAccentColor)
    }

    private var foregroundColor: Color {
        if !active {
            return retro
                ? RetroEditorialTokens.fadedInk
                : Color(nsColor: .secondaryLabelColor)
        }
        if retro { return RetroEditorialTokens.raisedPaper }
        if increasedContrast && !retro { return Color(nsColor: .controlBackgroundColor) }
        guard let nsColor = NSColor.controlAccentColor.usingColorSpace(.sRGB) else {
            return Color.white
        }
        let luminance = 0.2126 * linear(nsColor.redComponent)
            + 0.7152 * linear(nsColor.greenComponent)
            + 0.0722 * linear(nsColor.blueComponent)
        // Light system accents (yellow, orange) need dark ink for contrast;
        // darker accents keep white. This avoids an all-white arrow regardless
        // of the user's accent color.
        return luminance > 0.52 ? Color.black.opacity(0.86) : Color.white
    }

    private func linear(_ component: CGFloat) -> CGFloat {
        let value = Double(component)
        let linearValue = value <= 0.03928
            ? value / 12.92
            : pow((value + 0.055) / 1.055, 2.4)
        return CGFloat(linearValue)
    }

    private var circleShape: EditorialSurfaceShape {
        EditorialSurfaceShape(
            cornerRadius: retro ? 1 : ReaderSearchMetrics.submitVisualDiameter / 2,
            isRetro: retro
        )
    }

    private var iconName: String { isBusy ? "stop.fill" : "arrow.right" }

    var body: some View {
        Button(action: action) {
            ZStack {
                circleShape
                    .fill(backgroundFill)
                    .frame(
                        width: ReaderSearchMetrics.submitVisualDiameter,
                        height: ReaderSearchMetrics.submitVisualDiameter
                    )
                    .overlay {
                        if increasedContrast, active {
                            circleShape.strokeBorder(
                                retro ? RetroEditorialTokens.raisedPaper : Color.black.opacity(0.45),
                                lineWidth: 1
                            )
                            .frame(
                                width: ReaderSearchMetrics.submitVisualDiameter,
                                height: ReaderSearchMetrics.submitVisualDiameter
                            )
                        }
                    }
                Image(systemName: iconName)
                    .font(.system(size: isBusy ? 12 : 13, weight: .medium))
                    .foregroundStyle(foregroundColor)
                    .frame(
                        width: ReaderSearchMetrics.submitVisualDiameter,
                        height: ReaderSearchMetrics.submitVisualDiameter
                    )
            }
            .frame(
                width: ReaderSearchMetrics.submitHitSize,
                height: ReaderSearchMetrics.submitHitSize
            )
            .contentShape(Rectangle())
            .brightness(active && hovered ? -0.05 : 0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled)
        .onHover { hovering in
            hovered = hovering
        }
        .animation(reduceMotion ? nil : DashboardMotion.micro, value: hovered)
        .accessibilityLabel(helpText)
        .help(helpText)
    }
}

// MARK: - Row presentation

private struct QuickSearchRowContent: View {
    let title: Text
    let snippet: Text?
    let source: String
    let dateText: String?
    let isSelected: Bool
    let isHovered: Bool
    let duplicateCount: Int

    @Environment(\.newsBarTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var retro: Bool { theme == .retroEditorial }
    private var rowShape: EditorialSurfaceShape {
        EditorialSurfaceShape(cornerRadius: 8, isRetro: retro)
    }
    private var rowFill: Color {
        if retro {
            if isSelected { return RetroEditorialTokens.brick.opacity(0.16) }
            if isHovered { return RetroEditorialTokens.ink.opacity(0.06) }
            return .clear
        }
        if isSelected { return Color.accentColor.opacity(0.18) }
        return Color(nsColor: .quaternaryLabelColor).opacity(isHovered ? 0.16 : 0.08)
    }
    private var rowBorder: Color {
        guard isSelected else { return .clear }
        return retro
            ? RetroEditorialTokens.rule.opacity(0.55)
            : Color.accentColor.opacity(0.45)
    }
    private var meta: String {
        [source, dateText].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            title
                .font(.callout.weight(.semibold))
                .fontDesign(retro ? .serif : .default)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            if let snippet {
                snippet
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }

            if !meta.isEmpty || duplicateCount > 0 {
                HStack(spacing: 4) {
                    if !meta.isEmpty {
                        Text(meta)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    if duplicateCount > 0 {
                        // The interactive menu is overlaid by the parent; this
                        // reserves room so the meta line never sits under it.
                        Spacer().frame(width: 58)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .background(rowFill, in: rowShape)
        .overlay {
            rowShape
                .strokeBorder(rowBorder, lineWidth: 1)
        }
        .animation(reduceMotion ? nil : DashboardMotion.micro, value: isHovered)
        .animation(reduceMotion ? nil : DashboardMotion.micro, value: isSelected)
    }
}
