import AppKit
import SwiftUI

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
private enum QuickSearchRouting {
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

private struct QuickSearchBadge: Identifiable {
    let text: String
    let tone: QuickSearchBadgeTone

    var id: String { text }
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
    var onOpenWorkspaceResult: (WorkspaceSearchResult) -> Void = { _ in }
    /// Escape at the outermost layer closes the rail. The rail passes its own
    /// close action; the default keeps the standalone preview harmless.
    var onCloseSurface: () -> Void = {}

    @State private var webGateway = ManualSearchGateway()
    @State private var workspaceSearch = WorkspaceSearchService()
    private var researchReadingEnabled: Bool { settings.researchReadingEnabled }
    @FocusState private var queryFocused: Bool

    // Filters and the filtered/merged rows live on the model so they are
    // computed once per change rather than on every body pass.
    @State private var showAllPrimary = false
    @State private var showPartial = false
    @State private var showResearchDisclosure = false
    @State private var selectedID: String?
    @State private var hoveredID: String?
    @State private var focusRequest = 0
    @State private var aiExpanded = false
    @State private var archiveOpen = false
    @State private var archiveQuery = ""
    @FocusState private var archiveFilterFocused: Bool
    @State private var pendingArchiveDeletion: AISearchArchiveEntry?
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
    @Environment(\.newsBarTheme) private var theme

    private var isRetro: Bool { theme == .retroEditorial }

    private static let primaryPreviewLimit = 5

    var body: some View {
        Group {
            if QuickSearchRouting.usesLegacySurfaces {
                legacyBody
            } else {
                unifiedBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .onAppear { activateIfNeeded() }
        .onChange(of: isActive) { _, active in
            if active {
                activateIfNeeded()
            } else {
                queryFocused = false
                archiveFilterFocused = false
                pauseWebWork()
            }
        }
        .onChange(of: model.query) { _, newValue in
            model.workspaceResults = []
            model.workspaceSubjectTitles = [:]
            model.workspaceActiveResearchRuns = []
            workspaceMetadata = [:]
            workspacePartialResults = []
            workspaceTruncated = false
            refreshLocalResults()
            handleQueryChange(newValue)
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
            if let selectedID, !navigableIDs.contains(selectedID) {
                self.selectedID = nil
            }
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
        .onDisappear {
            // Closing the rail stops an in-flight request so a hidden surface
            // never spends a ticket, but the completed answer stays on the
            // tab's model for the next open.
            preserveWebWorkAcrossClose()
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
        VStack(alignment: .leading, spacing: 8) {
            searchBar
            resultsHeader
            resultsList
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
        .background(webShortcutButton)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            QuickSearchInput(
                text: $model.query,
                placeholder: L10n.string("reader.quickSearch.placeholder", language: language),
                accessibilityLabel: L10n.string("reader.quickSearch.query", language: language),
                help: L10n.string("reader.quickSearch.keyboardHint", language: language),
                focusRequest: focusRequest,
                isFocused: isActive && isResultsLayer,
                onSubmit: activateSelected,
                onWebSubmit: submitWebSearch,
                onMoveSelection: moveSelection,
                onEscape: handleEscape
            )
            .frame(minWidth: 0, maxWidth: .infinity)

            Button(action: submitWebSearch) {
                if model.isSearching || model.webStartPending {
                    ProgressView().controlSize(.mini).frame(width: 22, height: 22)
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "globe")
                        Text(webActionTitle)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .frame(minHeight: 24)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.isSearching || model.webStartPending || trimmedQuery.isEmpty)
            .accessibilityLabel(webActionTitle)
            .help(L10n.string("reader.quickSearch.webAction.help", language: language))

            if settings.aiSearchEnabled {
                Button(action: expandAI) {
                    HStack(spacing: 2) {
                        Image(systemName: "sparkles")
                        Text("AI")
                            .font(.caption2.weight(.semibold))
                    }
                    .frame(minWidth: 28, minHeight: 24)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(L10n.string("reader.quickSearch.aiExpand", language: language))
                .help(L10n.string("reader.quickSearch.aiExpand.help", language: language))
            }

            Menu {
                Button(L10n.string("reader.quickSearch.openArchive", language: language)) {
                    openArchive()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
            .accessibilityLabel(L10n.string("reader.quickSearch.moreActions", language: language))
            .help(L10n.string("reader.quickSearch.moreActions", language: language))
        }
    }

    @ViewBuilder
    private var resultsHeader: some View {
        if trimmedQuery.isEmpty {
            Text(L10n.string("reader.quickSearch.localFirstHint", language: language))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if hasVisibleLocalMatches || hasActiveLocalFilter {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(countSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if model.hasPartialMatches {
                        Text(L10n.string(
                            "reader.quickSearch.partialCount",
                            language: language,
                            model.localCoverage.partialMatchCount
                        ))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    }

                    if model.isLocalTruncated {
                        Image(systemName: "info.circle")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(L10n.string("reader.quickSearch.truncated", language: language))
                            .accessibilityLabel(L10n.string("reader.quickSearch.truncated", language: language))
                    }

                    Spacer(minLength: 0)
                    filterMenu
                }
                if hasActiveLocalFilter {
                    scopeSummary
                }
            }
        }
    }

    /// What is actually on screen, not the size of the model's arrays. With a
    /// filter applied the total stays visible so the narrowing is honest.
    private var countSummary: String {
        let visible = model.localSnapshot.visibleCount
        if hasActiveLocalFilter {
            return L10n.string(
                "reader.quickSearch.showingFiltered",
                language: language,
                visible,
                model.localSnapshot.matchingCount
            )
        }
        return L10n.string("reader.quickSearch.resultCount", language: language, visible)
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
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(scopeSummaryText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(scopeSummaryText)
                .accessibilityLabel(
                    L10n.string("reader.quickSearch.scope.title", language: language)
                        + ": " + scopeSummaryText
                )
            Spacer(minLength: 0)
            Button {
                resetFilters()
                requestFieldFocus()
            } label: {
                Text(L10n.string("reader.quickSearch.filter.reset", language: language))
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.string("reader.quickSearch.filter.reset", language: language))
        }
        .padding(.leading, 2)
    }

    private var resultsList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if trimmedQuery.isEmpty {
                        idleState
                    } else {
                        localSections
                        webSection
                        if showsNoResultsAtAll {
                            unifiedEmptyState(
                                title: L10n.string("reader.quickSearch.emptyTitle", language: language),
                                message: hasActiveLocalFilter
                                    ? L10n.string("reader.quickSearch.filter.empty", language: language)
                                    : L10n.string("reader.quickSearch.emptyHint", language: language),
                                systemImage: "doc.text.magnifyingglass"
                            )
                            if hasActiveLocalFilter {
                                Button(L10n.string("reader.quickSearch.filter.reset", language: language)) {
                                    resetFilters()
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(
                maxWidth: .infinity,
                minHeight: fillsAvailableHeight ? nil : 160,
                maxHeight: fillsAvailableHeight ? .infinity : 470
            )
            .onChange(of: selectedID) { _, newValue in
                guard let newValue else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var localSections: some View {
        if !mergedPrimaryRows.isEmpty {
            sectionHeader(
                L10n.string("reader.quickSearch.section.best", language: language),
                count: mergedPrimaryRows.count
            )
            ForEach(displayedPrimaryRows) { entry in
                localRow(entry)
            }
            if mergedPrimaryRows.count > Self.primaryPreviewLimit {
                showMoreButton(
                    expanded: showAllPrimary,
                    hiddenCount: mergedPrimaryRows.count - Self.primaryPreviewLimit
                ) {
                    showAllPrimary.toggle()
                }
            }
        }

        if !researchPrimaryResults.isEmpty {
            researchDisclosure
        }

        if !mergedPartialRows.isEmpty {
            partialHeader
            if showPartial || mergedPrimaryRows.isEmpty {
                ForEach(mergedPartialRows) { entry in
                    localRow(entry)
                }
            }
        }

        if !researchReadingEnabled,
           model.workspaceResults.contains(where: \.isResearchMatch) {
            // The filter is silent otherwise: research rows simply vanish and
            // the list looks complete. Say why they are missing.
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
            || (mergedPrimaryRows.isEmpty && mergedPartialRows.isEmpty)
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
        if mergedPrimaryRows.isEmpty {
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
        showPartial || mergedPrimaryRows.isEmpty
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Text("\(title) · \(count)")
                .font(.system(size: 9, weight: .bold))
                .tracking(0.4)
                .foregroundStyle(.secondary)
            Rectangle()
                .fill(isRetro
                      ? RetroEditorialTokens.rule.opacity(0.55)
                      : Color(nsColor: .separatorColor).opacity(0.35))
                .frame(height: 1)
        }
        .padding(.top, 2)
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
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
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
            message: L10n.string("reader.quickSearch.keyboardHint", language: language),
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

    private var mergedPartialRows: [QuickSearchRowEntry] {
        model.localSnapshot.partialRows
    }

    private var displayedPrimaryRows: [QuickSearchRowEntry] {
        guard !showAllPrimary else { return mergedPrimaryRows }
        return Array(mergedPrimaryRows.prefix(Self.primaryPreviewLimit))
    }

    private var hasVisibleLocalMatches: Bool {
        model.localSnapshot.hasVisibleMatches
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
        !hasVisibleLocalMatches
            && !model.isSearching
            && !model.webStartPending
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

        return ZStack(alignment: .bottomTrailing) {
            Button {
                selectedID = rowID
                activate(result)
            } label: {
                QuickSearchRowContent(
                    icon: sourceIcon(presentation?.source),
                    title: Self.highlighted(resultTitle(result), query: model.query),
                    snippet: snippetText(presentation?.snippet),
                    source: presentation?.sourceName ?? "",
                    dateText: dateLabel(for: presentation),
                    readState: presentation?.readState ?? .unknown,
                    badges: rowBadges(for: presentation),
                    isSelected: isSelected,
                    isHovered: hoveredID == rowID,
                    duplicateCount: entry.duplicates.count,
                    language: language
                )
            }
            .buttonStyle(.plain)
            .disabled(!isActionable)
            .accessibilityLabel(accessibilityLabel(for: result, presentation: presentation))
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

    private func rowBadges(for presentation: QuickSearchResultPresentation?) -> [QuickSearchBadge] {
        guard let presentation else { return [] }
        var badges: [QuickSearchBadge] = []
        if presentation.quality == .titleExact {
            badges.append(QuickSearchBadge(
                text: L10n.string("reader.quickSearch.badge.titleExact", language: language),
                tone: .accent
            ))
        } else if presentation.quality == .partial {
            badges.append(QuickSearchBadge(
                text: L10n.string("reader.quickSearch.badge.partial", language: language),
                tone: .warning
            ))
        }
        return badges
    }

    private func snippetText(_ snippet: String?) -> Text? {
        guard let snippet, !snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return Self.highlighted(snippet, query: model.query)
    }

    private func accessibilityLabel(
        for result: QuickSearchResult,
        presentation: QuickSearchResultPresentation?
    ) -> String {
        var parts = [resultTitle(result)]
        if let snippet = presentation?.snippet, !snippet.isEmpty {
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
    private func rowContextMenu(_ entry: QuickSearchRowEntry) -> some View {
        let result = entry.result
        Button(L10n.string("reader.quickSearch.open", language: language)) {
            activate(result)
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
                    activate(duplicate)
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

    private func activate(_ result: QuickSearchResult) {
        switch result {
        case .archive(let entry):
            archiveOpen = true
            selectedArchiveEntry = entry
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
                .foregroundStyle(hasActiveLocalFilter ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(L10n.string("reader.quickSearch.filter.label", language: language))
        .help(L10n.string("reader.quickSearch.filter.label", language: language))
    }

    private func filterButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            requestFieldFocus()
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

    private func sourceIcon(_ source: QuickSearchResultSource?) -> String {
        switch source {
        case .news: return "newspaper"
        case .readerHistory: return "clock.arrow.circlepath"
        case .archive: return "text.bubble"
        case .workspace: return "flask"
        case nil: return "doc.text"
        }
    }

    // MARK: - Web section

    @ViewBuilder
    private var webSection: some View {
        if model.isSearching || model.webStartPending || model.hasWebOutcome(for: trimmedQuery) {
            VStack(alignment: .leading, spacing: 6) {
                webHeader
                webBody
            }
            .padding(.top, 6)
        }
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
                            onConfigureAI()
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
        var badges: [QuickSearchBadge] = []
        if candidate.duplicateOf != nil {
            badges.append(QuickSearchBadge(
                text: L10n.string("reader.quickSearch.web.duplicate", language: language),
                tone: .secondary
            ))
        } else if candidate.isExternalNew {
            badges.append(QuickSearchBadge(
                text: L10n.string("reader.quickSearch.web.new", language: language),
                tone: .accent
            ))
        } else {
            badges.append(QuickSearchBadge(
                text: L10n.string("reader.quickSearch.web.existing", language: language),
                tone: .secondary
            ))
        }
        if !candidate.isOnTopic {
            badges.append(QuickSearchBadge(
                text: L10n.string("reader.quickSearch.web.weak", language: language),
                tone: .warning
            ))
        }

        return Button {
            selectedID = rowID
            guard let destination else { return }
            onOpenResult(destination)
        } label: {
            QuickSearchRowContent(
                icon: "globe",
                title: Self.highlighted(hit.title, query: model.query),
                snippet: hit.snippet.isEmpty ? nil : Self.highlighted(hit.snippet, query: model.query),
                source: hit.domain,
                dateText: hit.publishedAt.map {
                    Self.dateLabel($0, kind: .published, language: language)
                },
                readState: .unknown,
                badges: badges,
                isSelected: isSelected,
                isHovered: hoveredID == rowID,
                duplicateCount: 0,
                language: language
            )
        }
        .buttonStyle(.plain)
        .disabled(destination == nil)
        .accessibilityLabel([hit.title, hit.snippet, hit.domain]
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
                onSelect: { selectedArchiveEntry = $0 },
                onCopy: { copy(AISearchArchiveView.restoredAnswer(for: $0).plainText(language)) },
                onOpenSource: openArchivedSource,
                onRemove: { pendingArchiveDeletion = $0 },
                maxHeight: archiveMaxHeight
            )
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .topLeading)
    }

    private func openArchive() {
        aiExpanded = false
        archiveOpen = true
        archiveQuery = ""
        selectedID = nil
        DispatchQueue.main.async { archiveFilterFocused = true }
    }

    private func closeArchive() {
        archiveOpen = false
        selectedArchiveEntry = nil
        archiveFilterFocused = false
        requestFieldFocus()
    }

    private func archiveReplay(_ entry: AISearchArchiveEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    selectedArchiveEntry = nil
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

    private var navigableIDs: [String] {
        var ids = model.localSnapshot.navigableIDs
        ids.append(contentsOf: newWebCandidates.map(Self.webRowID))
        ids.append(contentsOf: relatedWebCandidates.map(Self.webRowID))
        return ids
    }

    private func moveSelection(_ delta: Int) {
        let ids = navigableIDs
        guard !ids.isEmpty else { return }
        let nextIndex: Int
        if let selectedID, let current = ids.firstIndex(of: selectedID) {
            nextIndex = min(max(current + delta, 0), ids.count - 1)
        } else {
            nextIndex = delta > 0 ? 0 : ids.count - 1
        }
        selectedID = ids[nextIndex]
        ensureSelectionExpanded(ids[nextIndex])
    }

    private func ensureSelectionExpanded(_ id: String) {
        if mergedPrimaryRows.contains(where: { $0.id == id }) {
            let index = mergedPrimaryRows.firstIndex { $0.id == id } ?? 0
            if index >= Self.primaryPreviewLimit { showAllPrimary = true }
        } else if mergedPartialRows.contains(where: { $0.id == id }) {
            if mergedPrimaryRows.isEmpty == false { showPartial = true }
        }
    }

    private func activateSelected() {
        guard let selectedID else {
            // Return with nothing selected arms the first visible row instead
            // of opening a result the filters may have hidden.
            moveSelection(1)
            return
        }
        guard navigableIDs.contains(selectedID) else { return }
        if let result = (model.localResults + model.localPartialResults).first(where: { $0.id == selectedID }) {
            activate(result)
            return
        }
        if let candidate = currentWebCandidates.first(where: { Self.webRowID($0) == selectedID }),
           let url = Self.allowedReaderURL(for: candidate.hit) {
            onOpenResult(url)
        }
    }

    private func handleEscape() {
        if selectedArchiveEntry != nil {
            selectedArchiveEntry = nil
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
        if selectedID != nil {
            selectedID = nil
            return
        }
        if !trimmedQuery.isEmpty {
            cancelWebWork(clearCompleted: true)
            model.query = ""
            showAllPrimary = false
            showPartial = false
            showResearchDisclosure = false
            model.resetFilters()
            return
        }
        onCloseSurface()
    }

    private func handleQueryChange(_ newValue: String) {
        let normalized = QuickSearchText.normalized(newValue)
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
        if let selectedID, !navigableIDs.contains(selectedID) {
            self.selectedID = nil
        }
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
    /// guard in `submitWebSearch` makes a double delivery harmless.
    private var webShortcutButton: some View {
        Button("") { submitWebSearch() }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            .disabled(!isActive || model.isSearching || model.webStartPending || trimmedQuery.isEmpty)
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
                onSelect: { selectedArchiveEntry = $0 },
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
            output = output + Text(string.substring(with: range)).bold().foregroundColor(.accentColor)
            cursor = range.upperBound
        }
        if cursor < string.length {
            output = output + Text(string.substring(from: cursor))
        }
        return output
    }
}

// MARK: - Native search field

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

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> QuickSearchField {
        let field = QuickSearchField()
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilityHelp(help)
        field.toolTip = help
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.focusRingType = .exterior
        field.font = .systemFont(ofSize: 13)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchAction(_:))
        field.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onWebSubmit()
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
        // Never overwrite marked text: the field editor owns the composition
        // until the input method commits it.
        if (nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           nsView.stringValue != text {
            nsView.stringValue = text
        }
        if isFocused, context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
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
            nsView.wantsFocus = false
            if let editor = nsView.currentEditor(),
               nsView.window?.firstResponder === editor {
                nsView.window?.makeFirstResponder(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: QuickSearchInput
        var lastFocusRequest = -1
        private weak var observedField: NSSearchField?
        private weak var observedEditor: NSTextView?

        init(parent: QuickSearchInput) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            observeCompositionEnd(in: field)
            // An active input method owns the field's marked text. Keep the
            // draft in the field and leave the search model untouched until
            // the composition is committed or discarded.
            guard !isComposing(in: field) else { return }
            syncText(from: field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            syncText(from: field)
        }

        /// Covers the search field's own cancel button, which changes the
        /// string outside the normal text-change notification path.
        @objc func searchAction(_ sender: NSSearchField) {
            syncText(from: sender)
        }

        private func isComposing(in field: NSSearchField) -> Bool {
            (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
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
            guard let editor = notification.object as? NSTextView,
                  !editor.hasMarkedText(),
                  let field = observedField else { return }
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

private final class QuickSearchField: NSSearchField {
    var onCommandReturn: (() -> Void)?
    var wantsFocus = false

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

// MARK: - Row presentation

private struct QuickSearchRowContent: View {
    let icon: String
    let title: Text
    let snippet: Text?
    let source: String
    let dateText: String?
    let readState: QuickSearchReadState
    let badges: [QuickSearchBadge]
    let isSelected: Bool
    let isHovered: Bool
    let duplicateCount: Int
    let language: AppLanguage

    @Environment(\.newsBarTheme) private var theme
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

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 13)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                title
                    .font(.callout.weight(.medium))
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

                HStack(spacing: 4) {
                    if !source.isEmpty {
                        Text(source)
                            .lineLimit(1)
                    }
                    if let dateText {
                        if !source.isEmpty { Text("·") }
                        Text(dateText)
                            .lineLimit(1)
                    }
                    if readState != .unknown {
                        if !source.isEmpty || dateText != nil { Text("·") }
                        if readState == .unread {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 4, height: 4)
                                .accessibilityHidden(true)
                        }
                        Text(L10n.string(
                            readState == .read
                                ? "reader.quickSearch.read"
                                : "reader.quickSearch.unread",
                            language: language
                        ))
                        .lineLimit(1)
                    }
                    ForEach(badges) { badge in
                        Text(badge.text)
                            .lineLimit(1)
                            .foregroundStyle(badge.tone == .warning
                                             ? Color.orange
                                             : (badge.tone == .accent ? Color.accentColor : Color.secondary))
                    }
                    Spacer(minLength: 0)
                    if duplicateCount > 0 {
                        // The interactive menu is overlaid by the parent; this
                        // reserves room so the meta line never sits under it.
                        Spacer().frame(width: 62)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        .background(rowFill, in: rowShape)
        .overlay {
            rowShape
                .strokeBorder(rowBorder, lineWidth: 1)
        }
    }
}
