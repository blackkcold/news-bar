import Foundation

/// One-shot, stable-ID projection of the reader search list.
///
/// Web candidates come first in service order, followed by unmerged local
/// results. Only navigable news/history/web rows sharing the same canonical
/// article URL form one row; archives, workspace actions and research rows are
/// restored to their own sections by their own stable IDs. Views should render
/// and navigate from this value instead of re-merging arrays in `body`.
struct ReaderSearchRows: Sendable {
    static let collapsedLimit = 5

    struct Row: Identifiable, Sendable {
        enum Payload: Sendable {
            case web(QuickSearchWebCandidate, local: QuickSearchRowEntry?)
            case local(QuickSearchRowEntry)
            case research(WorkspaceSearchResult)
        }

        let id: String
        let payload: Payload

        /// True when the row has an action the reader can actually perform.
        /// A visible row with an unsafe/missing URL may still be shown but is
        /// never part of keyboard navigation.
        var isNavigable: Bool {
            switch payload {
            case .web(let candidate, _):
                return ReaderSearchRowIdentity.isAllowed(candidate.hit.url)
            case .local(let entry):
                return ReaderSearchRowIdentity.hasAction(entry.result)
            case .research:
                return true
            }
        }
    }

    let primary: [Row]
    let research: [Row]
    let partial: [Row]
    /// Rows actually displayed, in reading order: visible primary rows,
    /// then research (when open), then partial matches (when open). Section
    /// headers are not rows.
    let visible: [Row]
    /// Visible rows that have an action, in the same order as `visible`.
    let navigableIDs: [String]
    /// Primary rows hidden by the five-row collapsed preview:
    /// `max(0, primary.count - 5)`.
    let moreCount: Int

    /// The current visible, actionable row for a stable ID. Hidden, stale or
    /// disabled rows return nil, so a late key or click cannot open a neighbor.
    func row(id: String) -> Row? {
        guard let row = visible.first(where: { $0.id == id }) else { return nil }
        return row.isNavigable ? row : nil
    }

    /// Any currently visible row, including a disabled row without an action.
    func visibleRow(id: String) -> Row? {
        visible.first(where: { $0.id == id })
    }

    /// Number of primary rows currently displayed before research/partial rows.
    var visiblePrimaryCount: Int {
        let primaryIDs = Set(primary.map(\.id))
        return visible.prefix { primaryIDs.contains($0.id) }.count
    }

    /// Next navigable target for an arrow-key move. When the current ID is no
    /// longer navigable it falls back to the first/last available row; the
    /// caller must still recompute the projection before activating anything.
    func selectionTarget(from currentID: String?, delta: Int) -> String? {
        let ids = navigableIDs
        guard !ids.isEmpty else { return nil }
        guard let currentID, let index = ids.firstIndex(of: currentID) else {
            return delta < 0 ? ids[ids.count - 1] : ids[0]
        }
        let next = min(max(index + delta, 0), ids.count - 1)
        return ids[next]
    }

    /// True when moving down from the last visible navigable primary row
    /// should first expand the primary section so hidden primary rows become
    /// the next keyboard targets, before any already-open secondary section.
    func shouldExpandPrimaryForMove(from currentID: String?, delta: Int) -> Bool {
        guard delta > 0, moreCount > 0, let currentID else { return false }
        let primaryIDs = Set(primary.map(\.id))
        let visiblePrefixCount = visible.prefix { primaryIDs.contains($0.id) }.count
        guard visiblePrefixCount < primary.count else { return false }
        let visiblePrimary = visible.prefix(visiblePrefixCount)
        guard let currentIndex = visiblePrimary.firstIndex(where: { $0.id == currentID }) else {
            return false
        }
        if visiblePrimary.dropFirst(currentIndex + 1).contains(where: \.isNavigable) {
            return false
        }
        return primary.dropFirst(visiblePrefixCount).contains(where: \.isNavigable)
    }

    /// True when an anchor or selected row would be hidden by the collapsed
    /// primary preview and the caller must expand before resolving it.
    func requiresPrimaryExpansion(toKeep ids: [String?], expanded: Bool) -> Bool {
        guard !expanded, primary.count > Self.collapsedLimit else { return false }
        let hidden = Set(primary.dropFirst(Self.collapsedLimit).map(\.id))
        return ids.compactMap { $0 }.contains { hidden.contains($0) }
    }

    /// Pure composition. Callers pass an empty local snapshot when its build
    /// is stale and an empty web array when the session does not show results.
    static func compose(
        local: QuickSearchPresentationSnapshot,
        web: [QuickSearchWebCandidate],
        expanded: Bool,
        researchOpen: Bool,
        partialOpen: Bool
    ) -> Self {
        var builder = ReaderSearchRowsBuilder(local: local, web: web)
        let built = builder.build()
        let visiblePrimary = expanded
            ? built.primary
            : Array(built.primary.prefix(collapsedLimit))
        let visible = visiblePrimary
            + (researchOpen ? built.research : [])
            + (partialOpen ? built.partial : [])
        return Self(
            primary: built.primary,
            research: built.research,
            partial: built.partial,
            visible: visible,
            navigableIDs: visible.filter(\.isNavigable).map(\.id),
            moreCount: max(0, built.primary.count - collapsedLimit)
        )
    }

    /// Convenience overload that applies the two existing freshness gates in
    /// one place: a stale local snapshot contributes no rows while current web
    /// results still show, and a stale/invalid web session contributes none
    /// while current local rows remain usable.
    static func compose(
        local: QuickSearchPresentationSnapshot,
        localIsCurrent: Bool,
        web: [QuickSearchWebCandidate],
        webIsCurrent: Bool,
        expanded: Bool,
        researchOpen: Bool,
        partialOpen: Bool
    ) -> Self {
        compose(
            local: localIsCurrent ? local : QuickSearchPresentationSnapshot(),
            web: webIsCurrent ? web : [],
            expanded: expanded,
            researchOpen: researchOpen,
            partialOpen: partialOpen
        )
    }
}

// MARK: - Stable identities

private enum ReaderSearchRowIdentity {
    static func isAllowed(_ raw: String) -> Bool {
        ReaderNavigationPolicy.allowedURL(raw) != nil
    }

    static func hasAction(_ result: QuickSearchResult) -> Bool {
        switch result {
        case .news(let item):
            return isAllowed(item.readerURL ?? item.url)
        case .readerHistory(let entry):
            return isAllowed(entry.url)
        case .archive, .workspace:
            return true
        }
    }

    static func articleID(for rawURL: String) -> String? {
        guard isAllowed(rawURL) else { return nil }
        let canonical = ContentIdentity.canonicalURL(rawURL)
        guard !canonical.isEmpty else { return nil }
        return "article:" + canonical
    }

    static func articleID(for result: QuickSearchResult) -> String? {
        switch result {
        case .news(let item):
            return articleID(for: item.readerURL ?? item.url)
        case .readerHistory(let entry):
            return articleID(for: entry.url)
        case .archive, .workspace:
            return nil
        }
    }

    static func articleID(for hit: SearchHit) -> String? {
        articleID(for: hit.url)
    }

    static func webID(for candidate: QuickSearchWebCandidate) -> String {
        if let article = articleID(for: candidate.hit) { return article }
        let canonical = candidate.hit.canonicalURL
        if !canonical.isEmpty { return "web:" + canonical }
        // Empty/unparseable URLs must never merge by a shared "web:" prefix.
        let seed = [
            candidate.hit.url,
            candidate.hit.title,
            candidate.hit.snippet,
            candidate.hit.publishedAt.map { String($0.timeIntervalSince1970) } ?? "",
            candidate.hit.inlineContent ?? "",
            candidate.hit.provider.rawValue,
            String(candidate.hit.providerRank),
            String(candidate.relevance),
            String(candidate.isOnTopic),
            String(candidate.tier.rawValue),
            String(candidate.isExternalNew),
            candidate.duplicateOf ?? "",
        ].joined(separator: "\n")
        return "web:unresolved:" + ContentIdentity.digest(seed)
    }

    static func rowID(for result: QuickSearchResult) -> String {
        if let article = articleID(for: result) { return article }
        return result.id
    }

    static func rowID(for workspace: WorkspaceSearchResult) -> String {
        "workspace:" + workspace.id
    }
}

// MARK: - Builder

private struct ReaderSearchRowsBuilder {
    private enum Layer {
        case primary
        case partial
    }

    private struct LocalBucket {
        var result: QuickSearchResult
        var duplicates: [QuickSearchResult] = []
        private(set) var actionIDs: Set<String>

        init(result: QuickSearchResult) {
            self.result = result
            self.actionIDs = [result.id]
        }

        mutating func append(_ action: QuickSearchResult) {
            guard actionIDs.insert(action.id).inserted else { return }
            duplicates.append(action)
        }

        var entry: QuickSearchRowEntry {
            QuickSearchRowEntry(result: result, duplicates: duplicates)
        }

        func entry(id: String) -> QuickSearchRowEntry {
            QuickSearchRowEntry(result: result, duplicates: duplicates, id: id)
        }
    }

    private struct WebBucket {
        let id: String
        let candidate: QuickSearchWebCandidate
        var local: LocalBucket?
    }

    struct Built {
        let primary: [ReaderSearchRows.Row]
        let research: [ReaderSearchRows.Row]
        let partial: [ReaderSearchRows.Row]
    }

    private let local: QuickSearchPresentationSnapshot
    private let web: [QuickSearchWebCandidate]

    private var webBuckets: [WebBucket] = []
    private var webIndexByID: [String: Int] = [:]
    private var seenWebIDs: Set<String> = []
    private var localPrimaryBuckets: [LocalBucket] = []
    private var localPrimaryIndexByID: [String: Int] = [:]
    private var partialBuckets: [LocalBucket] = []
    private var partialIndexByID: [String: Int] = [:]
    private var researchRows: [ReaderSearchRows.Row] = []
    private var seenActionIDs: Set<String> = []

    init(local: QuickSearchPresentationSnapshot, web: [QuickSearchWebCandidate]) {
        self.local = local
        self.web = web
    }

    mutating func build() -> Built {
        // Web rows keep service order; the first occurrence of a canonical key
        // owns the row and later duplicates of that key are dropped.
        for candidate in web {
            let id = ReaderSearchRowIdentity.webID(for: candidate)
            guard seenWebIDs.insert(id).inserted else { continue }
            webIndexByID[id] = webBuckets.count
            webBuckets.append(WebBucket(id: id, candidate: candidate, local: nil))
        }

        // Research rows are never merged with articles or into another layer.
        for workspace in local.researchResults {
            appendResearchIfNeeded(workspace)
        }

        // Walk each old row's primary action first, then its old duplicates in
        // their original order. Old duplicates may mix archive/workspace actions
        // into an article row; those are restored independently below.
        for entry in local.primaryRows {
            process(entry.result, layer: .primary)
            for duplicate in entry.duplicates {
                process(duplicate, layer: .primary)
            }
        }
        for entry in local.partialRows {
            process(entry.result, layer: .partial)
            for duplicate in entry.duplicates {
                process(duplicate, layer: .partial)
            }
        }

        let primary = webBuckets.map { bucket in
            ReaderSearchRows.Row(
                id: bucket.id,
                payload: .web(bucket.candidate, local: bucket.local?.entry)
            )
        } + localPrimaryBuckets.map { bucket in
            let id = ReaderSearchRowIdentity.rowID(for: bucket.result)
            return ReaderSearchRows.Row(
                id: id,
                payload: .local(bucket.entry(id: id))
            )
        }
        let partial = partialBuckets.map { bucket in
            let id = ReaderSearchRowIdentity.rowID(for: bucket.result)
            return ReaderSearchRows.Row(
                id: id,
                payload: .local(bucket.entry(id: id))
            )
        }
        return Built(primary: primary, research: researchRows, partial: partial)
    }

    private mutating func appendResearchIfNeeded(_ workspace: WorkspaceSearchResult) {
        let actionID = QuickSearchResult.workspace(workspace).id
        guard seenActionIDs.insert(actionID).inserted else { return }
        researchRows.append(ReaderSearchRows.Row(
            id: ReaderSearchRowIdentity.rowID(for: workspace),
            payload: .research(workspace)
        ))
    }

    private mutating func process(_ action: QuickSearchResult, layer: Layer) {
        if case .workspace(let workspace) = action, workspace.isResearchMatch {
            appendResearchIfNeeded(workspace)
            return
        }
        guard seenActionIDs.insert(action.id).inserted else { return }

        switch action {
        case .news, .readerHistory:
            if let articleID = ReaderSearchRowIdentity.articleID(for: action) {
                if let webIndex = webIndexByID[articleID] {
                    absorb(action, intoWebAt: webIndex)
                } else if let index = localPrimaryIndexByID[articleID] {
                    localPrimaryBuckets[index].append(action)
                } else if let index = partialIndexByID[articleID] {
                    partialBuckets[index].append(action)
                } else {
                    switch layer {
                    case .primary:
                        localPrimaryIndexByID[articleID] = localPrimaryBuckets.count
                        localPrimaryBuckets.append(LocalBucket(result: action))
                    case .partial:
                        partialIndexByID[articleID] = partialBuckets.count
                        partialBuckets.append(LocalBucket(result: action))
                    }
                }
                return
            }
            // Unsafe/non-navigable URLs keep their own typed ID and never merge.
            appendIndependent(action, layer: layer)
        case .archive, .workspace:
            appendIndependent(action, layer: layer)
        }
    }

    private mutating func absorb(_ action: QuickSearchResult, intoWebAt index: Int) {
        if var bucket = webBuckets[index].local {
            bucket.append(action)
            webBuckets[index].local = bucket
        } else {
            webBuckets[index].local = LocalBucket(result: action)
        }
    }

    private mutating func appendIndependent(_ action: QuickSearchResult, layer: Layer) {
        switch layer {
        case .primary:
            localPrimaryBuckets.append(LocalBucket(result: action))
        case .partial:
            partialBuckets.append(LocalBucket(result: action))
        }
    }
}
