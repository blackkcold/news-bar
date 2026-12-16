import Foundation
import NewsBarCore
import Observation

enum QuickSearchMode: String, CaseIterable, Identifiable, Sendable {
    case local
    case web

    var id: String { rawValue }
}

enum QuickSearchResult: Identifiable, Sendable {
    case news(NewsItem)
    case readerHistory(ReaderHistoryEntry)
    case archive(AISearchArchiveEntry)
    case workspace(WorkspaceSearchResult)

    var id: String {
        switch self {
        case .news(let item): return "news:\(item.id)"
        case .readerHistory(let entry): return "history:\(entry.id.uuidString)"
        case .archive(let entry): return "archive:\(entry.id.uuidString)"
        case .workspace(let result): return "workspace:\(result.id)"
        }
    }
}

private enum QuickSearchLimits {
    static let news = 30
    static let history = 30
    static let archive = 30
    static let workspace = 8
    static let partial = 20

    static func limit(for source: QuickSearchResultSource) -> Int {
        switch source {
        case .news: return news
        case .readerHistory: return history
        case .archive: return archive
        case .workspace: return workspace
        }
    }
}

/// Local-first quick search for the reader rail.
///
/// The visible list is ordered by match quality, not by source: an exact title
/// or alias hit first, then a title phrase, then all query terms, then a body
/// phrase. Rows that only match part of the query are kept in
/// `localPartialResults` for a separate section. Every row has display metadata
/// in `localPresentations` (hit excerpt, real source, real date, read state,
/// identity/duplicate relationship).
///
/// Web search is only ever started by `searchWeb`, i.e. an explicit user
/// action. It keeps the original one-ticket, eight-result, six-attempt
/// gateway contract.
@MainActor
@Observable
final class QuickSearchModel {
    var query = ""
    var mode: QuickSearchMode = .local
    private(set) var localResults: [QuickSearchResult] = []
    private(set) var localPartialResults: [QuickSearchResult] = []
    var workspaceResults: [WorkspaceSearchResult] = []
    var workspaceSubjectTitles: [String: String] = [:]
    var workspaceActiveResearchRuns: [WorkspaceSearchRunSnapshot] = []
    private(set) var webHits: [SearchHit] = []
    private(set) var isSearching = false
    private(set) var error: String?

    private(set) var localCoverage = QuickSearchCoverage()
    private(set) var localPresentations: [String: QuickSearchResultPresentation] = [:]
    /// The query the current `localResults` snapshot really belongs to. A large
    /// corpus is scored off the main actor, so while typing the previous rows
    /// may still be in memory; the view must not present them as the new query.
    private(set) var publishedLocalQuery = ""
    /// True only while an off-main build for a *new* query is running. A
    /// same-query refresh keeps its rows visible instead of blinking.
    private(set) var isLocalBuildPending = false
    private(set) var webCandidates: [QuickSearchWebCandidate] = []
    private(set) var webCoverage = QuickSearchWebCoverage()
    /// Original fetch time from the router. A cache hit keeps its old value.
    private(set) var webFetchedAt: Date?
    /// User-selected window for an explicit web search. Changing it never adds
    /// a request by itself; the next explicit search uses it.
    var webRecency: SearchRecency = .month

    private var webGeneration = 0
    /// A local search build that is currently running off the main actor. Only
    /// the newest one may publish; the others are cancelled and dropped by the
    /// generation guard.
    @ObservationIgnored private var localBuildTask: Task<Void, Never>?
    /// Bumped for every local search build. A build may only publish its rows
    /// while this value and the query token are still current, so a stale
    /// corpus or an older query can never overwrite a newer snapshot.
    private var localCorpusGeneration = 0


    private struct Candidate: Sendable {
        let result: QuickSearchResult
        let match: QuickSearchMatch
        let presentation: QuickSearchResultPresentation
        /// Text the published row's excerpt comes from. `nil` means this row
        /// never shows a snippet. Materialised only for rows that survive the
        /// source caps, not for every match.
        let snippetSource: String?
    }

    /// Everything the pure local build needs. Every field is a value type and
    /// `Sendable`, so a large corpus can be scored on a detached task without
    /// capturing the observable model.
    private struct LocalSearchInputs: Sendable {
        let query: String
        let parsed: QuickSearchText.Query
        let newsItems: [NewsItem]
        let readingHistory: [ReaderHistoryEntry]
        let archiveEntries: [AISearchArchiveEntry]
        let workspaceResults: [WorkspaceSearchResult]
        let workspaceMetadata: [String: WorkspaceSearchResultMetadata]
        let workspacePartialResults: [WorkspaceSearchResult]
        let workspaceTruncated: Bool
    }

    private struct LocalSearchBuild: Sendable {
        let results: [QuickSearchResult]
        let partialResults: [QuickSearchResult]
        let presentations: [String: QuickSearchResultPresentation]
        let coverage: QuickSearchCoverage
    }

    /// A corpus this large is scored off the main actor. Below it the build is
    /// already a few milliseconds and stays synchronous, which keeps the first
    /// paint and the small-corpus tests byte-identical.
    private static let offMainDocumentThreshold = 160

    // MARK: - Local

    func searchLocal(
        query: String,
        newsItems: [NewsItem],
        readingHistory: [ReaderHistoryEntry],
        archiveEntries: [AISearchArchiveEntry],
        workspaceResults: [WorkspaceSearchResult] = [],
        workspaceSubjectTitles: [String: String] = [:],
        workspaceActiveResearchRuns: [WorkspaceSearchRunSnapshot] = [],
        allWorkspaceResults: [WorkspaceSearchResult]? = nil,
        workspaceMetadata: [String: WorkspaceSearchResultMetadata] = [:],
        workspacePartialResults: [WorkspaceSearchResult] = [],
        workspaceTruncated: Bool = false
    ) {
        self.query = query
        self.workspaceResults = allWorkspaceResults ?? workspaceResults
        self.workspaceSubjectTitles = workspaceSubjectTitles
        self.workspaceActiveResearchRuns = workspaceActiveResearchRuns
        mode = .local
        // A local refresh must not erase a web failure for the same query; the
        // failure is cleared when the query changes or a new web search starts.

        localCorpusGeneration &+= 1
        let generation = localCorpusGeneration
        localBuildTask?.cancel()
        localBuildTask = nil

        // `makeQuery` normalizes the raw text itself, so its result supplies
        // the query token as well; folding the same input twice per keystroke
        // (a full width/case/diacritic pass) is avoided.
        let parsed = QuickSearchText.makeQuery(query)
        let queryToken = parsed.normalized
        guard !parsed.isEmpty else {
            resetLocalResults()
            return
        }
        // Only a different query hides the current snapshot. A corpus refresh
        // for the same query keeps its rows while the new build runs.
        if QuickSearchText.normalized(publishedLocalQuery) != queryToken {
            isLocalBuildPending = true
        }

        let inputs = LocalSearchInputs(
            query: query,
            parsed: parsed,
            newsItems: newsItems,
            readingHistory: readingHistory,
            archiveEntries: archiveEntries,
            workspaceResults: workspaceResults,
            workspaceMetadata: workspaceMetadata,
            workspacePartialResults: workspacePartialResults,
            workspaceTruncated: workspaceTruncated
        )

        let documentCount = newsItems.count + readingHistory.count + archiveEntries.count
        guard documentCount >= Self.offMainDocumentThreshold else {
            guard let build = Self.buildLocalSearch(inputs, shouldStop: { false }) else { return }
            publishLocalBuild(build, generation: generation, queryToken: queryToken)
            return
        }

        // A large corpus is scored off the main actor so typing never waits for
        // thousands of normalizations. `publishLocalBuild` re-checks the
        // generation and the query token, so an overtaken build publishes
        // nothing. The cancellation handler cancels the detached work itself,
        // not just the waiting task, so a superseded keystroke stops the loop
        // between candidates instead of finishing a corpus nobody will see.
        localBuildTask = Task { [weak self] in
            // A build that was already superseded before it reached the main
            // actor must not start a detached worker at all.
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                Self.buildLocalSearch(inputs, shouldStop: { Task.isCancelled })
            }
            let build = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard let self, !Task.isCancelled, let build else { return }
            self.publishLocalBuild(build, generation: generation, queryToken: queryToken)
        }
    }

    private func publishLocalBuild(
        _ build: LocalSearchBuild,
        generation: Int,
        queryToken: String
    ) {
        // Query + corpus generation guard. An overtaken build publishes nothing
        // and leaves the newer rows in place.
        guard generation == localCorpusGeneration,
              QuickSearchText.normalized(query) == queryToken else { return }
        localBuildTask = nil
        localResults = build.results
        localPartialResults = build.partialResults
        localPresentations = build.presentations
        localCoverage = build.coverage
        publishedLocalQuery = query
        isLocalBuildPending = false
        rebuildPresentation()
    }

    /// Pure, nonisolated build. It reads no model state and touches no UI: the
    /// caller publishes the returned snapshot only if it is still current.
    private nonisolated static func buildLocalSearch(
        _ inputs: LocalSearchInputs,
        shouldStop: () -> Bool
    ) -> LocalSearchBuild? {
        let parsed = inputs.parsed
        // Read state for a feed row needs history's canonical URLs. It is built
        // only when there is a news row to mark, and entry by entry so a
        // superseded build stops here instead of parsing the whole history
        // table before the first check.
        var readURLs: Set<String> = []
        if !inputs.newsItems.isEmpty {
            readURLs.reserveCapacity(inputs.readingHistory.count)
            for entry in inputs.readingHistory {
                if shouldStop() { return nil }
                readURLs.insert(ContentIdentity.canonicalURL(entry.canonicalURL))
            }
        }
        var newsCandidates: [Candidate] = []
        var historyCandidates: [Candidate] = []
        var archiveCandidates: [Candidate] = []
        var workspaceCandidates: [Candidate] = []

        for item in inputs.newsItems {
            if shouldStop() { return nil }
            let destination = item.readerURL ?? item.url
            let excerpt = item.excerpt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let bodyText = [
                excerpt,
                item.source.displayName,
                item.url,
            ].filter { !$0.isEmpty }.joined(separator: "\n")
            let document = QuickSearchText.PreparedDocument(
                title: item.displayTitle,
                aliases: [item.title, item.translatedTitle ?? ""].filter { !$0.isEmpty },
                body: bodyText,
                url: destination
            )
            guard let score = QuickSearchScoring.score(query: parsed, document: document) else { continue }
            let match = Self.match(
                quality: score.quality,
                score: score.score,
                matchedTerms: score.matchedTermCount,
                termCount: score.termCount
            )

            // Canonicalization is a URL parse; a row that does not match never
            // needs it on the typing path.
            let canonical = ContentIdentity.canonicalURL(destination)
            let isRead: Bool? = canonical.isEmpty ? nil : readURLs.contains(canonical)
            newsCandidates.append(Candidate(
                result: .news(item),
                match: match,
                presentation: QuickSearchResultPresentation(
                    resultID: QuickSearchResult.news(item).id,
                    source: .news,
                    // The excerpt is materialised only if this row publishes.
                    snippet: "",
                    sourceName: item.source.displayName,
                    host: URL(string: destination)?.host ?? "",
                    // Publisher metadata only. `timestamp` is a fetch time and
                    // is deliberately not used here.
                    publishedAt: item.publishedAt,
                    dateKind: item.publishedAt == nil ? nil : .published,
                    isRead: isRead,
                    quality: match.quality,
                    identityKey: canonical.isEmpty ? nil : canonical,
                    duplicateOfID: nil
                ),
                snippetSource: excerpt.isEmpty ? nil : bodyText
            ))
        }

        for entry in inputs.readingHistory {
            if shouldStop() { return nil }
            let document = QuickSearchText.PreparedDocument(title: entry.title, body: "", url: entry.url)
            guard let score = QuickSearchScoring.score(query: parsed, document: document) else { continue }
            let match = Self.match(
                quality: score.quality,
                score: score.score,
                matchedTerms: score.matchedTermCount,
                termCount: score.termCount
            )
            // Parsed only for a history row that survives the score.
            let canonical = ContentIdentity.canonicalURL(entry.canonicalURL.isEmpty ? entry.url : entry.canonicalURL)
            historyCandidates.append(Candidate(
                result: .readerHistory(entry),
                match: match,
                presentation: QuickSearchResultPresentation(
                    resultID: QuickSearchResult.readerHistory(entry).id,
                    source: .readerHistory,
                    snippet: "",
                    sourceName: entry.host,
                    host: entry.host,
                    // A history row has no publisher date. Show the last visit
                    // time and say so, rather than an empty or invented date.
                    publishedAt: entry.lastOpenedAt,
                    dateKind: .visited,
                    isRead: true,
                    quality: match.quality,
                    identityKey: canonical.isEmpty ? nil : canonical,
                    duplicateOfID: nil
                ),
                snippetSource: nil
            ))
        }

        for entry in inputs.archiveEntries {
            if shouldStop() { return nil }
            var bodyParts = [entry.answer.oneLine]
            // Only a reader-web answer stores its Q&A body in the archive.
            // Selection lookups may quote a private page, so their body is not
            // searched; their query/title remain searchable as before.
            if entry.origin == .readerSearch {
                bodyParts.append(contentsOf: entry.answer.blocks.flatMap { block in
                    [block.heading, block.body].compactMap { $0 }
                })
                bodyParts.append(contentsOf: entry.answer.sources.map(\.title))
            }
            let body = bodyParts.filter { !$0.isEmpty }.joined(separator: "\n")
            let document = QuickSearchText.PreparedDocument(
                title: entry.query,
                aliases: [entry.pageTitle ?? ""].filter { !$0.isEmpty },
                body: body,
                url: entry.pageURL
            )
            guard let score = QuickSearchScoring.score(query: parsed, document: document) else { continue }
            let match = Self.match(
                quality: score.quality,
                score: score.score,
                matchedTerms: score.matchedTermCount,
                termCount: score.termCount
            )

            let canonical = entry.pageURL.map(ContentIdentity.canonicalURL) ?? ""
            archiveCandidates.append(Candidate(
                result: .archive(entry),
                match: match,
                presentation: QuickSearchResultPresentation(
                    resultID: QuickSearchResult.archive(entry).id,
                    source: .archive,
                    snippet: "",
                    sourceName: entry.answer.providerName,
                    host: entry.pageURL.flatMap { URL(string: $0)?.host } ?? "",
                    publishedAt: entry.createdAt,
                    dateKind: .archived,
                    isRead: nil,
                    quality: match.quality,
                    identityKey: canonical.isEmpty ? nil : canonical,
                    duplicateOfID: nil
                ),
                snippetSource: body.isEmpty ? nil : body
            ))
        }

        for result in inputs.workspaceResults {
            let metadata = inputs.workspaceMetadata[result.id]
            let quality = metadata?.quality ?? .allTerms
            let snippet = metadata?.snippet ?? Self.workspaceSnippet(result)
            let identity = metadata?.identityKey ?? Self.workspaceIdentity(result)
            let match = QuickSearchMatch(
                quality: quality,
                score: Double(quality.rawValue) * 100,
                snippet: snippet,
                matchedTermCount: 0,
                termCount: 0
            )
            workspaceCandidates.append(Candidate(
                result: .workspace(result),
                match: match,
                presentation: QuickSearchResultPresentation(
                    resultID: QuickSearchResult.workspace(result).id,
                    source: .workspace,
                    snippet: snippet,
                    sourceName: metadata?.sourceName ?? Self.workspaceSourceName(result),
                    host: metadata?.sourceName ?? "",
                    publishedAt: metadata?.publishedAt ?? Self.workspaceDate(result),
                    dateKind: .generated,
                    isRead: metadata?.isRead,
                    quality: quality,
                    identityKey: identity,
                    duplicateOfID: nil
                ),
                snippetSource: nil
            ))
        }

        for result in inputs.workspacePartialResults {
            let metadata = inputs.workspaceMetadata[result.id]
            let snippet = metadata?.snippet ?? Self.workspaceSnippet(result)
            let match = QuickSearchMatch(
                quality: .partial,
                score: 100,
                snippet: snippet,
                matchedTermCount: 0,
                termCount: 0
            )
            workspaceCandidates.append(Candidate(
                result: .workspace(result),
                match: match,
                presentation: QuickSearchResultPresentation(
                    resultID: QuickSearchResult.workspace(result).id,
                    source: .workspace,
                    snippet: snippet,
                    sourceName: metadata?.sourceName ?? Self.workspaceSourceName(result),
                    host: metadata?.sourceName ?? "",
                    publishedAt: metadata?.publishedAt ?? Self.workspaceDate(result),
                    dateKind: .generated,
                    isRead: metadata?.isRead,
                    quality: .partial,
                    identityKey: metadata?.identityKey ?? Self.workspaceIdentity(result),
                    duplicateOfID: nil
                ),
                snippetSource: nil
            ))
        }

        newsCandidates.sort(by: Self.rankOrder)
        historyCandidates.sort(by: Self.rankOrder)

        // A news item and its history entry are one identity. The feed row
        // stays (it has the title, source and publication date) and inherits
        // the read state from history. History itself is not shown twice.
        var seenCanonical: Set<String> = []
        newsCandidates = newsCandidates.filter { candidate in
            guard let key = candidate.presentation.identityKey, !key.isEmpty else { return true }
            return seenCanonical.insert(key).inserted
        }
        historyCandidates = historyCandidates.filter { candidate in
            guard let key = candidate.presentation.identityKey, !key.isEmpty else { return true }
            return seenCanonical.insert(key).inserted
        }

        let allPrimary = newsCandidates + historyCandidates + archiveCandidates + workspaceCandidates
        let sorted = allPrimary
            .filter { !$0.match.quality.isPartial }
            .sorted(by: Self.rankOrder)

        var primary: [Candidate] = []
        var shown: [QuickSearchResultSource: Int] = [:]
        var truncated = false
        var seenResultIDs: Set<String> = []
        var identityOwner: [String: String] = [:]

        for candidate in sorted {
            let id = candidate.result.id
            guard seenResultIDs.insert(id).inserted else { continue }
            let limit = QuickSearchLimits.limit(for: candidate.presentation.source)
            let count = shown[candidate.presentation.source, default: 0]
            if count >= limit {
                truncated = true
                continue
            }

            var presentation = candidate.presentation
            if let source = candidate.snippetSource {
                presentation = presentation.withSnippet(
                    QuickSearchText.snippet(in: source, for: parsed)
                )
            }
            if let identity = presentation.identityKey, !identity.isEmpty {
                if let owner = identityOwner[identity] {
                    presentation.duplicateOfID = owner
                } else {
                    identityOwner[identity] = id
                }
            }
            primary.append(Candidate(
                result: candidate.result,
                match: candidate.match,
                presentation: presentation,
                snippetSource: candidate.snippetSource
            ))
            shown[candidate.presentation.source] = count + 1
        }

        let partialSorted = allPrimary
            .filter { $0.match.quality.isPartial }
            .sorted(by: Self.rankOrder)
        var partial: [QuickSearchResult] = []
        var partialPresentations: [String: QuickSearchResultPresentation] = [:]
        for candidate in partialSorted {
            guard partial.count < QuickSearchLimits.partial else { break }
            let id = candidate.result.id
            guard seenResultIDs.contains(id) == false else { continue }
            partial.append(candidate.result)
            if let source = candidate.snippetSource {
                partialPresentations[id] = candidate.presentation.withSnippet(
                    QuickSearchText.snippet(in: source, for: parsed)
                )
            } else {
                partialPresentations[id] = candidate.presentation
            }
        }

        return LocalSearchBuild(
            results: primary.map(\.result),
            partialResults: partial,
            presentations: Dictionary(
                uniqueKeysWithValues: primary.map { ($0.result.id, $0.presentation) }
                    + partialPresentations.map { ($0.key, $0.value) }
            ),
            coverage: QuickSearchCoverage(
                totalBySource: [
                    .news: newsCandidates.count,
                    .readerHistory: historyCandidates.count,
                    .archive: archiveCandidates.count,
                    .workspace: workspaceCandidates.count,
                ],
                shownBySource: shown,
                truncated: truncated,
                workspaceTruncated: inputs.workspaceTruncated,
                partialMatchCount: partialSorted.count
            )
        )
    }

    private func resetLocalResults() {
        localBuildTask?.cancel()
        localBuildTask = nil
        localResults = []
        localPartialResults = []
        localPresentations = [:]
        localCoverage = QuickSearchCoverage()
        publishedLocalQuery = query
        isLocalBuildPending = false
        rebuildPresentation()
    }

    /// True when the rows and counts on screen were built for the query
    /// currently in the field. The view gates rows, counts and keyboard
    /// navigation on this so an older query's snapshot is never presented as
    /// the newest query while a large corpus is still being scored.
    var localSnapshotIsCurrent: Bool {
        QuickSearchText.normalized(publishedLocalQuery) == QuickSearchText.normalized(query)
    }

    // MARK: - Presentation snapshot

    /// Active local filters. The model owns them so the snapshot (filter →
    /// research split → duplicate merge → sort) is rebuilt exactly once per
    /// change instead of several times per `body` evaluation.
    private(set) var sourceFilter: QuickSearchSourceFilter = .all
    private(set) var readFilter: QuickSearchReadFilter = .all
    private(set) var dateFilter: QuickSearchDateFilter = .all
    private(set) var sort: QuickSearchSort = .relevance
    private(set) var localSnapshot = QuickSearchPresentationSnapshot()
    /// Bumped on every snapshot rebuild; the view validates a keyboard
    /// selection against this instead of recomputing rows.
    private(set) var presentationRevision = 0

    var hasActiveFilters: Bool {
        sourceFilter != .all || readFilter != .all || dateFilter != .all || sort != .relevance
    }

    func setSourceFilter(_ filter: QuickSearchSourceFilter) {
        guard sourceFilter != filter else { return }
        sourceFilter = filter
        rebuildPresentation()
    }

    func setReadFilter(_ filter: QuickSearchReadFilter) {
        guard readFilter != filter else { return }
        readFilter = filter
        rebuildPresentation()
    }

    func setDateFilter(_ filter: QuickSearchDateFilter) {
        guard dateFilter != filter else { return }
        dateFilter = filter
        rebuildPresentation()
    }

    func setSort(_ value: QuickSearchSort) {
        guard sort != value else { return }
        sort = value
        rebuildPresentation()
    }

    func resetFilters() {
        guard hasActiveFilters else { return }
        sourceFilter = .all
        readFilter = .all
        dateFilter = .all
        sort = .relevance
        rebuildPresentation()
    }

    /// The one place that turns scored results into visible rows. Called by the
    /// local search and by every filter setter; nothing else filters or merges.
    private func rebuildPresentation(now: Date = Date()) {
        let allResults = localResults + localPartialResults
        // One pass over the whole result list: source counts, and whether any
        // row carries a date or a read state. The previous form walked the same
        // list twice more with two early-exiting `contains` probes.
        var counts: [QuickSearchResultSource: Int] = [:]
        var knownDates = false
        var knownReadStates = false
        for result in allResults {
            guard let item = presentation(for: result) else { continue }
            counts[item.source, default: 0] += 1
            if item.publishedAt != nil { knownDates = true }
            if item.isRead != nil { knownReadStates = true }
        }

        var effectiveDate = dateFilter
        if effectiveDate != .all, !knownDates {
            // A query with no dates must not leave an invisible date filter
            // hiding every row.
            effectiveDate = .all
            dateFilter = .all
        }
        let cutoff = effectiveDate.cutoff(now: now)

        let filteredPrimary = localResults.filter { matchesFilters($0, cutoff: cutoff) }
        let filteredPartial = localPartialResults.filter { matchesFilters($0, cutoff: cutoff) }
        let research = filteredPrimary.compactMap(Self.researchResult)
        let primaryBase = filteredPrimary.filter { Self.researchResult($0) == nil }

        let primaryRows = sortRows(merge(primaryBase))
        let partialRows = sortRows(merge(filteredPartial))

        localSnapshot = QuickSearchPresentationSnapshot(
            primaryRows: primaryRows,
            partialRows: partialRows,
            researchResults: research,
            visibleCount: filteredPrimary.count + filteredPartial.count,
            matchingCount: allResults.count,
            navigableIDs: primaryRows.map(\.id) + partialRows.map(\.id),
            sourceCounts: counts,
            hasKnownDates: knownDates,
            hasKnownReadState: knownReadStates
        )
        presentationRevision &+= 1
    }

    private func matchesFilters(_ result: QuickSearchResult, cutoff: Date?) -> Bool {
        let item = presentation(for: result)

        if case let .source(source) = sourceFilter, item?.source != source {
            return false
        }

        switch readFilter {
        case .all:
            break
        case .read:
            guard item?.isRead == true else { return false }
        case .unread:
            guard item?.isRead == false else { return false }
        }

        if let cutoff {
            guard let date = item?.publishedAt, date >= cutoff else { return false }
        }
        return true
    }

    /// Sorting happens after duplicate merging so a duplicate can never appear
    /// as its own row above its owner just because it has a newer date.
    private func sortRows(_ rows: [QuickSearchRowEntry]) -> [QuickSearchRowEntry] {
        guard sort == .newest else { return rows }
        return rows.sorted { left, right in
            let leftDate = presentation(for: left.result)?.publishedAt ?? .distantPast
            let rightDate = presentation(for: right.result)?.publishedAt ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            return left.id < right.id
        }
    }

    private func merge(_ results: [QuickSearchResult]) -> [QuickSearchRowEntry] {
        var ownerIndex: [String: Int] = [:]
        var rows: [QuickSearchRowEntry] = []

        for result in results {
            let ownerID = duplicateOwnerID(for: result)
            // The owner index already answers both questions the old condition
            // asked (does this list contain the owner, and where is it): every
            // result seen so far was inserted, and a visible owner was either
            // appended or claimed by its first visible duplicate.
            if let ownerID, let index = ownerIndex[ownerID] {
                rows[index].duplicates.append(result)
                ownerIndex[result.id] = index
                continue
            }

            rows.append(QuickSearchRowEntry(result: result, duplicates: []))
            let index = rows.count - 1
            ownerIndex[result.id] = index
            // The owner can be filtered out while its duplicate still matches.
            // The first visible duplicate then becomes the row's action owner.
            if let ownerID, ownerIndex[ownerID] == nil {
                ownerIndex[ownerID] = index
            }
        }
        return rows
    }

    private static func researchResult(_ result: QuickSearchResult) -> WorkspaceSearchResult? {
        guard case let .workspace(workspace) = result, workspace.isResearchMatch else {
            return nil
        }
        return workspace
    }


    /// Bridges the Core no-snippet score to the app's display match. The
    /// excerpt is filled in later, only for rows that actually publish.
    private nonisolated static func match(
        quality: QuickSearchMatchQuality,
        score: Double,
        matchedTerms: Int,
        termCount: Int
    ) -> QuickSearchMatch {
        QuickSearchMatch(
            quality: quality,
            score: score,
            snippet: "",
            matchedTermCount: matchedTerms,
            termCount: termCount
        )
    }

    private nonisolated static func rankOrder(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        if lhs.match.quality != rhs.match.quality {
            return lhs.match.quality > rhs.match.quality
        }
        if lhs.match.score != rhs.match.score {
            return lhs.match.score > rhs.match.score
        }
        if lhs.presentation.source.displayOrder != rhs.presentation.source.displayOrder {
            return lhs.presentation.source.displayOrder < rhs.presentation.source.displayOrder
        }
        let leftDate = lhs.presentation.publishedAt ?? .distantPast
        let rightDate = rhs.presentation.publishedAt ?? .distantPast
        if leftDate != rightDate { return leftDate > rightDate }
        return lhs.result.id < rhs.result.id
    }

    /// Display metadata for a visible local row.
    func presentation(for result: QuickSearchResult) -> QuickSearchResultPresentation? {
        localPresentations[result.id]
    }

    /// True when the per-source cap hid at least one matched row.
    var isLocalTruncated: Bool { localCoverage.truncated }

    var hasPartialMatches: Bool { !localPartialResults.isEmpty }

    var localState: QuickSearchLoadState {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, localResults.isEmpty, localPartialResults.isEmpty {
            return .idle
        }
        if localResults.isEmpty {
            return localPartialResults.isEmpty ? .empty : .partial
        }
        return localCoverage.truncated || localCoverage.workspaceTruncated || localCoverage.partialMatchCount > 0
            ? .partial
            : .results
    }

    /// Rows that share this row's identity but kept their own action.
    func duplicates(of result: QuickSearchResult) -> [QuickSearchResult] {
        localResults.filter { localPresentations[$0.id]?.duplicateOfID == result.id }
    }

    func duplicateOwnerID(for result: QuickSearchResult) -> String? {
        localPresentations[result.id]?.duplicateOfID
    }

    var externalNewWebCandidates: [QuickSearchWebCandidate] {
        webCandidates.filter(\.isExternalNew)
    }

    // MARK: - Web

    func searchWeb(
        query: String,
        language: AppLanguage,
        enabledProviders: Set<SearchProviderID>,
        keys: [SearchProviderID: String],
        gateway: ManualSearchGateway,
        recency: SearchRecency? = nil
    ) async {
        // Re-entrance guard: a second click while the first dispatch is in
        // flight must not spend another ticket.
        guard !isSearching else { return }

        self.query = query
        mode = .web
        error = nil
        webHits = []
        webCandidates = []
        webCoverage = .idle
        webFetchedAt = nil

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        webGeneration += 1
        let generation = webGeneration
        let queryToken = QuickSearchText.normalized(trimmed)
        let window = recency ?? webRecency

        isSearching = true
        defer {
            // A cancelled search may already have been replaced by a newer
            // one; only the current generation owns the flag.
            if generation == webGeneration { isSearching = false }
        }

        let existing = Set(localPresentations.values.compactMap(\.identityKey))

        do {
            let batch = try await gateway.search(
                text: query,
                language: language,
                enabledProviders: enabledProviders,
                keys: keys,
                recency: window
            )
            // The user may have edited the query or cancelled the surface
            // while the request was in flight. A late answer must not replace
            // the current one.
            guard generation == webGeneration,
                  !Task.isCancelled,
                  QuickSearchText.normalized(self.query) == queryToken
            else { return }

            let ranked = QuickSearchRanker.rankWebHits(
                batch.hits,
                query: query,
                existingCanonicalURLs: existing
            )
            webCandidates = ranked
            webHits = ranked.map(\.hit)
            webFetchedAt = batch.fetchedAt
            webCoverage = Self.coverage(from: batch, hits: ranked)
        } catch is CancellationError {
            // Cancellation is not a provider failure and can be retried.
        } catch {
            guard generation == webGeneration else { return }
            self.error = error.localizedDescription
            if let unavailable = error as? SearchUnavailableError {
                webCoverage.failures = unavailable.failures
                webCoverage.attempts = 0
            }
        }
    }

    /// Suppresses a late answer after the rail is closed or the text changed.
    /// The in-flight task is also cancelled by the caller's task handle.
    func cancelWebSearch(clearCompleted: Bool = true) {
        let wasActive = isSearching || webStartPending
        webSubmitSeq &+= 1
        webGeneration += 1
        isSearching = false
        webStartPending = false
        webActiveQuery = nil
        if clearCompleted {
            webWasCancelled = false
            clearCompletedWebAnswer()
        } else if wasActive {
            webWasCancelled = true
        }
    }

    // MARK: - Tab-scoped web lifecycle
    //
    // The visible rail is recreated whenever it closes. The completed answer,
    // the query it belongs to and the window it was fetched with live here, on
    // the tab's model, so re-opening the rail shows them again without a
    // second dispatch. A sequence number keeps an older in-flight task from
    // overwriting a newer one.

    struct WebSearchTicket: Equatable, Sendable {
        let sequence: Int
        let query: String
        let recency: SearchRecency
    }

    private(set) var webCompletedQuery: String?
    private(set) var webCompletedRecency: SearchRecency?
    /// The query an explicit web action was last started for. Kept after a
    /// failure or cancel so the surface can explain *that* attempt instead of
    /// showing a failure from an older query.
    private(set) var webAttemptedQuery: String?
    private(set) var webActiveQuery: String?
    private(set) var webStartPending = false
    private(set) var webResultsCurrent = false
    private(set) var webWasCancelled = false
    private var webSubmitSeq = 0

    func beginWebSearch(query: String, recency: SearchRecency) -> WebSearchTicket {
        webSubmitSeq &+= 1
        let ticket = WebSearchTicket(sequence: webSubmitSeq, query: query, recency: recency)
        webAttemptedQuery = query
        webActiveQuery = query
        webStartPending = true
        webWasCancelled = false
        webResultsCurrent = false
        webCompletedQuery = nil
        webCompletedRecency = nil
        return ticket
    }

    func isCurrentWebTicket(_ ticket: WebSearchTicket) -> Bool {
        ticket.sequence == webSubmitSeq
    }

    func abandonWebSearch(_ ticket: WebSearchTicket) {
        guard isCurrentWebTicket(ticket) else { return }
        webStartPending = false
        webActiveQuery = nil
    }

    /// Called once the request has settled. Only a current, uncancelled ticket
    /// whose query is still in the field becomes the visible answer.
    func completeWebSearch(_ ticket: WebSearchTicket, cancelled: Bool) {
        guard isCurrentWebTicket(ticket) else { return }
        webStartPending = false
        webActiveQuery = nil
        guard !cancelled, error == nil else { return }
        guard QuickSearchText.normalized(ticket.query) == QuickSearchText.normalized(query) else { return }
        webCompletedQuery = ticket.query
        webCompletedRecency = ticket.recency
        webResultsCurrent = true
    }

    func hasCompletedWebAnswer(for query: String) -> Bool {
        guard let webCompletedQuery, webResultsCurrent, !isSearching, !webStartPending else {
            return false
        }
        return QuickSearchText.normalized(webCompletedQuery) == QuickSearchText.normalized(query)
    }

    /// Whether the surface should show this query's web outcome at all: a
    /// completed answer, a failure or a cancel that belongs to the text in the
    /// field. An older query's failure must not appear under a new query.
    func hasWebOutcome(for query: String) -> Bool {
        guard !isSearching, !webStartPending else { return false }
        if hasCompletedWebAnswer(for: query) { return true }
        guard let webAttemptedQuery,
              QuickSearchText.normalized(webAttemptedQuery) == QuickSearchText.normalized(query)
        else { return false }
        return error != nil || webWasCancelled
    }

    /// A query edit hides the previous answer; re-typing the old query does
    /// not resurrect a list that was fetched for another search.
    func clearCompletedWebAnswer() {
        webCompletedQuery = nil
        webCompletedRecency = nil
        webAttemptedQuery = nil
        webResultsCurrent = false
        webWasCancelled = false
        error = nil
    }

    var webState: QuickSearchLoadState {
        if isSearching { return .searching }
        if webHits.isEmpty {
            if error != nil { return .failed }
            return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .idle
                : .empty
        }
        return webCoverage.isPartial ? .partial : .results
    }

    private static func coverage(
        from batch: SearchBatch,
        hits: [QuickSearchWebCandidate]
    ) -> QuickSearchWebCoverage {
        var coverage = QuickSearchWebCoverage()
        coverage.providers = batch.providers
        coverage.attempts = batch.attempts
        coverage.failovers = batch.failovers
        coverage.failures = batch.failures
        coverage.fetchedAt = batch.fetchedAt
        coverage.hitCount = hits.count
        coverage.externalNewCount = hits.filter(\.isExternalNew).count
        // A failover that ended in a complete provider answer is complete.
        // Partial means the budget itself stopped an otherwise usable search.
        let budgetStop = batch.failures.contains { failure in
            switch failure.reason {
            case .budgetExhausted, .automaticDailyCap, .attemptLimit:
                return true
            default:
                return false
            }
        }
        coverage.isPartial = !hits.isEmpty && budgetStop
        coverage.failoverCompleted = !hits.isEmpty && !batch.failures.isEmpty && !coverage.isPartial
        return coverage
    }

    // MARK: - Presentation fallbacks

    private nonisolated static func workspaceSnippet(_ result: WorkspaceSearchResult) -> String {
        switch result {
        case .subject(_, _, let snippet, _): return snippet
        case .report(_, _, _, let snippet, _): return snippet
        case .evidence(_, _, _, let snippet, _): return snippet
        case .answer(_, _, let snippet, _): return snippet
        }
    }

    private nonisolated static func workspaceSourceName(_ result: WorkspaceSearchResult) -> String {
        switch result {
        case .subject: return ""
        case .report: return "workspace.result.report".localized
        case .evidence(_, _, _, _, let url):
            return SourceTierCatalog.registrableDomain(URL(string: url)?.host ?? "")
        case .answer: return "workspace.result.answer".localized
        }
    }

    private nonisolated static func workspaceDate(_ result: WorkspaceSearchResult) -> Date? {
        switch result {
        case .subject: return nil
        case .report(_, _, _, _, let generatedAt): return generatedAt
        case .evidence(_, _, _, _, _): return nil
        case .answer(_, _, _, let createdAt): return createdAt
        }
    }

    private nonisolated static func workspaceIdentity(_ result: WorkspaceSearchResult) -> String? {
        switch result {
        case .subject: return nil
        case .report(_, let recordID, _, _, _): return "report:\(recordID)"
        case .evidence(_, _, _, _, let url):
            return url.isEmpty ? nil : ContentIdentity.canonicalURL(url)
        case .answer(let id, _, _, _): return "answer:\(id)"
        }
    }
}
