import Foundation

/// The four local sources a reader search can show. A partial match is never
/// mixed into the primary list; see `QuickSearchCoverage.partialMatchCount`.
enum QuickSearchResultSource: String, Sendable, CaseIterable {
    case news
    case readerHistory
    case archive
    case workspace

    /// Stable tie-break order: feed result, then history, then archive, then
    /// the research workspace.
    var displayOrder: Int {
        switch self {
        case .news: return 0
        case .readerHistory: return 1
        case .archive: return 2
        case .workspace: return 3
        }
    }
}

/// What a row's date actually means. The same formatted date is not allowed to
/// stand in for different facts: a publisher date, a local visit time, the
/// moment an answer was archived and the moment a report was generated are
/// four different statements and each is labelled as its own.
enum QuickSearchDateKind: String, Sendable, Equatable {
    case published
    case visited
    case archived
    case generated
}

/// Three honest read states. `unknown` is a real answer, not a missing one:
/// an AI archive replay or a web hit has no local read state and must not be
/// rendered as unread just because the boolean is absent.
enum QuickSearchReadState: Sendable, Equatable {
    case read
    case unread
    case unknown

    init(isRead: Bool?) {
        switch isRead {
        case true: self = .read
        case false: self = .unread
        case nil: self = .unknown
        }
    }
}

/// The active local filters. They live with the presentation snapshot so the
/// filtered, sorted and duplicate-merged rows are computed once per change
/// instead of once per `body` evaluation.
enum QuickSearchSourceFilter: Hashable, Sendable {
    case all
    case source(QuickSearchResultSource)
}

enum QuickSearchReadFilter: Hashable, Sendable {
    case all
    case unread
    case read
}

enum QuickSearchSort: Hashable, Sendable {
    case relevance
    case newest
}

enum QuickSearchDateFilter: Hashable, Sendable {
    case all
    case day
    case week
    case month
    case year

    var daysBack: Int? {
        switch self {
        case .all: return nil
        case .day: return 1
        case .week: return 7
        case .month: return 30
        case .year: return 365
        }
    }

    /// The cutoff is supplied by the snapshot rebuild, so one body pass never
    /// mixes two different "now" values.
    func cutoff(now: Date) -> Date? {
        guard let daysBack else { return nil }
        return now.addingTimeInterval(-Double(daysBack) * 24 * 60 * 60)
    }
}

/// One visible local row. Rows that share an identity are merged onto the first
/// row but keep their own action in its menu.
struct QuickSearchRowEntry: Identifiable, Sendable {
    let result: QuickSearchResult
    var duplicates: [QuickSearchResult]
    /// Stable row/action ID. Local snapshot rows default to their action ID;
    /// the projected list normalizes allowed article rows to the canonical
    /// article ID while merged web rows keep their original local action ID.
    let id: String

    init(
        result: QuickSearchResult,
        duplicates: [QuickSearchResult],
        id: String? = nil
    ) {
        self.result = result
        self.duplicates = duplicates
        self.id = id ?? result.id
    }
}

/// The single filtered/sorted/merged view of the local results. Rebuilt only
/// when results or filters change; the view reads this instead of re-filtering
/// and re-merging arrays on every body pass.
struct QuickSearchPresentationSnapshot: Sendable {
    var primaryRows: [QuickSearchRowEntry] = []
    var partialRows: [QuickSearchRowEntry] = []
    var researchResults: [WorkspaceSearchResult] = []
    /// Rows visible after filters, before the duplicate merge.
    var visibleCount = 0
    /// Rows the local match produced, before filters.
    var matchingCount = 0
    var navigableIDs: [String] = []
    var sourceCounts: [QuickSearchResultSource: Int] = [:]
    var hasKnownDates = false
    var hasKnownReadState = false

    /// Rows the list actually shows as primary results. Research rows are
    /// split out of `primaryRows`, so they are added back for the header count.
    var visiblePrimaryCount: Int {
        primaryRows.count + researchResults.count
    }

    var visiblePartialCount: Int {
        partialRows.count
    }

    var hasVisibleMatches: Bool {
        !primaryRows.isEmpty || !partialRows.isEmpty || !researchResults.isEmpty
    }
}

/// Display metadata for a `QuickSearchResult`, kept outside the result enum so
/// existing UI pattern matches keep compiling. The UI can ask the model for
/// this by result id and gain the excerpt, source, date, read state and
/// duplicate relationship without changing the enum.
struct QuickSearchResultPresentation: Sendable, Equatable {
    let resultID: String
    let source: QuickSearchResultSource
    /// Short hit-centred excerpt. Never the raw page text. Filled in after the
    /// source caps for rows that publish, so matching does not build snippets
    /// for every candidate.
    var snippet: String
    let sourceName: String
    let host: String
    /// Publisher date where the source really has one. A fetch time is not a
    /// publication date and is never substituted.
    let publishedAt: Date?
    /// Which fact `publishedAt` holds. `nil` only when the row has no date at
    /// all.
    let dateKind: QuickSearchDateKind?
    /// `nil` means this source has no read state (for example an AI archive
    /// replay). Never invent `false`.
    let isRead: Bool?
    let quality: QuickSearchMatchQuality
    /// Canonical URL or another true identity. Equal keys mean the same
    /// underlying item even when the actions differ.
    let identityKey: String?
    /// Results that are the same identity as an earlier row are kept (their
    /// action is still useful) but point at the earlier result id.
    var duplicateOfID: String?

    init(
        resultID: String,
        source: QuickSearchResultSource,
        snippet: String,
        sourceName: String,
        host: String,
        publishedAt: Date?,
        dateKind: QuickSearchDateKind? = nil,
        isRead: Bool?,
        quality: QuickSearchMatchQuality,
        identityKey: String?,
        duplicateOfID: String? = nil
    ) {
        self.resultID = resultID
        self.source = source
        self.snippet = snippet
        self.sourceName = sourceName
        self.host = host
        self.publishedAt = publishedAt
        self.dateKind = publishedAt == nil ? nil : dateKind
        self.isRead = isRead
        self.quality = quality
        self.identityKey = identityKey
        self.duplicateOfID = duplicateOfID
    }

    var readState: QuickSearchReadState { QuickSearchReadState(isRead: isRead) }

    /// Returns a copy with the excerpt filled in. Used after the source caps so
    /// matching never builds display text for rows it will not show.
    func withSnippet(_ value: String) -> QuickSearchResultPresentation {
        var copy = self
        copy.snippet = value
        return copy
    }
}

/// The one action that can still help after an explicit web search failed.
/// Missing credentials are a settings problem; a timeout is a retry problem;
/// a spent budget is neither, and offering "Retry" there would be dishonest.
enum QuickSearchWebFailureGuidance: Sendable, Equatable {
    case settings
    case budget
    case retry
    case none

    static func forFailures(_ failures: [SearchProviderFailure]) -> QuickSearchWebFailureGuidance {
        guard !failures.isEmpty else { return .retry }
        var needsSettings = false
        var budgetStop = false
        for failure in failures {
            switch failure.reason {
            case .disabled, .missingKey, .authRejected, .forbidden:
                needsSettings = true
            case .budgetExhausted, .automaticDailyCap, .attemptLimit:
                budgetStop = true
            default:
                break
            }
        }
        if needsSettings { return .settings }
        if budgetStop { return .budget }
        return .retry
    }
}

/// How much of the local corpus produced the visible list.
struct QuickSearchCoverage: Sendable, Equatable {
    var totalBySource: [QuickSearchResultSource: Int] = [:]
    var shownBySource: [QuickSearchResultSource: Int] = [:]
    /// True when a per-source display cap hid matched rows.
    var truncated = false
    /// True when the persistent workspace index itself stopped at its cap.
    /// Separate from the local per-source cap so the reader is told which
    /// corpus was truncated.
    var workspaceTruncated = false
    /// Rows that only match part of the query. They belong in a separate
    /// section, not in the primary list.
    var partialMatchCount = 0
    var isEmpty: Bool {
        shownBySource.values.allSatisfy { $0 == 0 }
    }
}

/// What the surface should render right now. Derived from the real coverage
/// values, not from a guess: `partial` means the list is usable but capped or
/// a separate partial section exists; `failed` means the explicit web call
/// threw and produced no usable hit.
enum QuickSearchLoadState: Sendable, Equatable {
    case idle
    case searching
    case results
    case partial
    case empty
    case failed
}

/// One ranked web hit. `webHits` keeps the old `[SearchHit]` property for
/// existing callers; this adds the ordering and duplicate-forwarding facts the
/// unified result list needs.
struct QuickSearchWebCandidate: Identifiable, Sendable, Equatable {
    let hit: SearchHit
    /// Asymmetric topic coverage (0…1): how much of the query is in the hit.
    let relevance: Double
    let isOnTopic: Bool
    let tier: SourceTier
    /// Not present in the local news, history, archive or workspace rows.
    let isExternalNew: Bool
    /// Same canonical URL or same host + normalized title as an earlier hit.
    /// The row is kept so the reader can still open it.
    let duplicateOf: String?

    var id: String { hit.canonicalURL }
}

/// Real metadata from the search router. Nothing here is inferred beyond
/// `isPartial`, whose rule is documented in `QuickSearchModel.searchWeb`.
struct QuickSearchWebCoverage: Sendable, Equatable {
    var providers: [SearchProviderID] = []
    var attempts = 0
    var failovers = 0
    var failures: [SearchProviderFailure] = []
    /// The router preserves the original fetch time on a cache hit, so this
    /// value is the age of the result rather than the moment of this click.
    var fetchedAt: Date?
    /// True only when the HTTP budget (or the daily cap) stopped the search
    /// while usable hits were already available. A normal provider failover
    /// that produced a complete answer is not partial.
    var isPartial = false
    /// A provider failed and a later provider still answered. This is a
    /// complete success, not a partial one.
    var failoverCompleted = false
    var hitCount = 0
    var externalNewCount = 0

    /// The router returns `attempts == 0` when it served a fresh cache entry;
    /// no other path produces hits without consuming the ticket. This is
    /// derived, not a second source of truth.
    var servedFromCache: Bool { attempts == 0 && hitCount > 0 }

    static let idle = QuickSearchWebCoverage()
}
