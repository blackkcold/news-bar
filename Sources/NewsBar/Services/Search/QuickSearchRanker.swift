import Foundation
import NewsBarCore

/// `QuickSearchText` now lives in `NewsBarCore` so the pure matcher can be
/// shared without app models. The internal alias keeps existing app call
/// sites (`QuickSearchModel`, `QuickSearchContent`, `WorkspaceSearchIndex`)
/// source-compatible without adding an import to each concurrent file.
typealias QuickSearchText = NewsBarCore.QuickSearchText

/// `QuickSearchMatchQuality` now lives in `NewsBarCore` so scoring can use it
/// without importing app models. The internal alias keeps every existing app
/// reference (`QuickSearchMatch`, workspace metadata, presentation) source
/// compatible.
typealias QuickSearchMatchQuality = NewsBarCore.QuickSearchMatchQuality

struct QuickSearchMatch: Sendable, Equatable {
    let quality: QuickSearchMatchQuality
    let score: Double
    let snippet: String
    let matchedTermCount: Int
    let termCount: Int

    var coverage: Double {
        termCount == 0 ? 0 : Double(matchedTermCount) / Double(termCount)
    }
}

enum QuickSearchRanker {
    // MARK: - Local matching

    /// Scores one candidate. Returns `nil` when the query does not match at
    /// all. `title` should be the preferred display title; pass translated
    /// titles, original titles and subject aliases in `aliases` so a full
    /// entity hit is recognized.
    ///
    /// Scoring is pure and lives in `NewsBarCore`; this facade only materializes
    /// the hit-centred snippet into the app-facing `QuickSearchMatch`. Ranking
    /// values and tiers are unchanged.
    static func match(
        query: QuickSearchText.Query,
        title: String,
        aliases: [String] = [],
        body: String = "",
        url: String? = nil
    ) -> QuickSearchMatch? {
        guard let scored = QuickSearchScoring.score(
            query: query,
            document: QuickSearchText.PreparedDocument(
                title: title,
                aliases: aliases,
                body: body,
                url: url
            )
        ) else { return nil }

        let snippetSource = body.isEmpty ? title : body
        return QuickSearchMatch(
            quality: scored.quality,
            score: scored.score,
            snippet: QuickSearchText.snippet(in: snippetSource, for: query),
            matchedTermCount: scored.matchedTermCount,
            termCount: scored.termCount
        )
    }

    /// Whether every query signature is present. Exposed for the UI's
    /// "why did this not match" diagnostics and for tests.
    static func signaturesMatch(_ query: QuickSearchText.Query, in text: String) -> Bool {
        QuickSearchScoring.signaturesMatch(query, in: text)
    }

    // MARK: - Web / AI candidates

    /// Orders explicit web hits with the same ideas the research pipeline uses:
    /// relevance first, then freshness, an explicit first-party page and an
    /// independent source, with a per-domain diversity cap at the end. This is a
    /// presentation ordering only; `SearchRouter` failover is untouched.
    ///
    /// Cross-domain reprints are detected with title + snippet (or an existing
    /// `inlineContent`) only. No page is fetched and no text is stored. The
    /// rules are deliberately conservative: if the visible evidence is not
    /// enough, the hit stays a normal web link instead of being called an
    /// independent copy.
    static func rankWebHits(
        _ hits: [SearchHit],
        query: String,
        existingCanonicalURLs: Set<String> = [],
        maxPerDomain: Int = 2,
        now: Date = Date(),
        admission: QuickSearchWebAdmission = .manual
    ) -> [QuickSearchWebCandidate] {
        guard !hits.isEmpty else { return [] }

        // One prepared topic for every hit. Relevance is a set intersection, so
        // normalizing the query once removes that work from the per-hit loop.
        let topic = TopicFingerprint.prepare(query)
        var seenCanonical: Set<String> = []
        var index = WebIndex()
        var candidates: [QuickSearchWebCandidate] = []

        for hit in hits {
            let canonical = hit.canonicalURL
            guard !canonical.isEmpty, seenCanonical.insert(canonical).inserted else { continue }

            candidates.append(index.candidate(hit, topic: topic, localURLs: existingCanonicalURLs,
                                              admission: admission))
        }
        return orderedWebCandidates(candidates, maxPerDomain: maxPerDomain, now: now)
    }

    struct WebIndex: Sendable {
        private var originals: [WebFingerprint] = []
        private(set) var coveredSides: Set<String> = []

        mutating func candidate(
            _ hit: SearchHit, topic: TopicFingerprint.Prepared, localURLs: Set<String>,
            admission: QuickSearchWebAdmission
        ) -> QuickSearchWebCandidate {
            let canonical = hit.canonicalURL
            let text = hit.title + " " + hit.snippet
            let onTopic: Bool
            let relevance: Double
            var sides: Set<String> = []
            switch admission {
            case .manual:
                let combined = TopicFingerprint.prepare(text)
                onTopic = TopicFingerprint.isSearchRelevant(combined, topic: topic)
                relevance = TopicFingerprint.searchCoverage(of: topic, in: combined)
            case .automatic(let policy):
                let (match, coverage) = policy.evaluateCandidate(
                    title: hit.title, snippet: hit.snippet, coveredSides: &sides
                )
                onTopic = match == .relevant
                relevance = coverage
            }
            var content = QuickSearchRanker.comparisonText(for: hit)
            // A title echoed with only a short label adds no independent text.
            if case .automatic = admission, content.hasPrefix(hit.title),
               content.count <= hit.title.count + 4 { content = "" }
            let fingerprint = WebFingerprint(
                canonicalURL: canonical,
                host: hit.domain,
                preparedTitle: TopicFingerprint.prepare(hit.title),
                content: content
            )
            let duplicateOf = originals.first {
                QuickSearchRanker.isWebReprint(fingerprint, of: $0)
            }?.canonicalURL
            if duplicateOf == nil {
                switch admission {
                case .automatic where !onTopic: break
                default:
                    originals.append(fingerprint)
                    coveredSides.formUnion(sides)
                }
            }

            let tier = SourceTierCatalog.info(for: hit.url).tier
            let alreadyLocal = localURLs.contains(canonical)

            return QuickSearchWebCandidate(
                hit: hit,
                relevance: relevance,
                isOnTopic: onTopic,
                tier: tier,
                // A reprint is not an increment. "External new" means a URL
                // the local list does not have and that is not already a
                // duplicate of another web hit.
                isExternalNew: !alreadyLocal && duplicateOf == nil,
                duplicateOf: duplicateOf
            )
        }
    }

    static func orderedWebCandidates(
        _ rows: [QuickSearchWebCandidate], maxPerDomain: Int, now: Date
    ) -> [QuickSearchWebCandidate] {
        var candidates = rows
        candidates.sort { lhs, rhs in
            if lhs.isOnTopic != rhs.isOnTopic { return lhs.isOnTopic }

            // Fixed relevance buckets keep the "near tie" semantics without a
            // dynamic epsilon. Every key below is compared in one direction
            // only, so the ordering is transitive and safe for `sort`.
            let lhsRelevance = webRelevanceValue(lhs.relevance)
            let rhsRelevance = webRelevanceValue(rhs.relevance)
            let lhsBucket = webRelevanceBucket(lhsRelevance)
            let rhsBucket = webRelevanceBucket(rhsRelevance)
            if lhsBucket != rhsBucket { return lhsBucket > rhsBucket }

            // Freshness only decides between equally relevant hits, and only in
            // coarse buckets: an hour's difference must not beat a whole
            // relevance step. An undated hit sorts below a dated one.
            let lhsFreshness = freshnessBucket(lhs.hit.publishedAt, now: now)
            let rhsFreshness = freshnessBucket(rhs.hit.publishedAt, now: now)
            if lhsFreshness != rhsFreshness { return lhsFreshness > rhsFreshness }

            // An explicitly first-party page (company, ministry, wire, primary
            // research house) before a retelling, at equal relevance and age.
            if lhs.tier != rhs.tier { return lhs.tier.rawValue < rhs.tier.rawValue }

            // Independent source: a document that is new to this list before an
            // existing local row or a detected reprint.
            if lhs.isExternalNew != rhs.isExternalNew { return lhs.isExternalNew }
            if (lhs.duplicateOf == nil) != (rhs.duplicateOf == nil) {
                return lhs.duplicateOf == nil
            }

            if lhsRelevance != rhsRelevance { return lhsRelevance > rhsRelevance }

            let lhsProvider = SearchProviderID.failoverOrder.firstIndex(of: lhs.hit.provider) ?? 99
            let rhsProvider = SearchProviderID.failoverOrder.firstIndex(of: rhs.hit.provider) ?? 99
            if lhsProvider != rhsProvider { return lhsProvider < rhsProvider }
            if lhs.hit.providerRank != rhs.hit.providerRank {
                return lhs.hit.providerRank < rhs.hit.providerRank
            }
            return lhs.hit.canonicalURL < rhs.hit.canonicalURL
        }

        return diverse(candidates, maxPerDomain: maxPerDomain) { $0.hit.domain }
    }

    static func admitAutomaticCandidates(
        _ candidates: [QuickSearchWebCandidate]
    ) -> [QuickSearchWebCandidate] {
        candidates.filter { $0.isOnTopic && $0.duplicateOf == nil }
    }

    /// Relevance is a share of the query's content tokens (0…1). Fixed 0.05
    /// buckets let a clear relevance gap outrank freshness and source tier;
    /// inside a bucket those keys decide. A bucket is a pure function of one
    /// value, so comparing two candidates never forms the A > B > C > A cycle a
    /// dynamic epsilon can.
    private static let webRelevanceBucketCount = 20.0

    private static func webRelevanceValue(_ relevance: Double) -> Double {
        guard relevance.isFinite else { return 0 }
        return min(1, max(0, relevance))
    }

    private static func webRelevanceBucket(_ relevance: Double) -> Int {
        Int((webRelevanceValue(relevance) * webRelevanceBucketCount).rounded(.down))
    }

    /// Coarse age buckets: same day, this week, this month, this year, older,
    /// undated. `-1` puts an undated hit after every dated one.
    private static func freshnessBucket(_ date: Date?, now: Date) -> Int {
        guard let date else { return -1 }
        let days = now.timeIntervalSince(date) / 86_400
        switch days {
        case ..<1: return 4
        case ..<7: return 3
        case ..<30: return 2
        case ..<365: return 1
        default: return 0
        }
    }

    private struct WebFingerprint: Sendable {
        let canonicalURL: String
        let host: String
        /// Title normalized and tokenized once for reprint similarity.
        let preparedTitle: TopicFingerprint.Prepared
        /// Snippet, or Tavily's already-fetched `inlineContent`, capped so no
        /// full page is retained.
        let content: String
    }

    private static func comparisonText(for hit: SearchHit) -> String {
        let inline = (hit.inlineContent ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let source = inline.isEmpty ? hit.snippet : inline
        return String(source.prefix(2_000))
    }

    /// Conservative reprint evidence. Every branch is explainable from data
    /// already present on the hit:
    ///
    /// - same registrable domain and exactly the same normalized title;
    /// - same domain and near-identical snippet/body;
    /// - cross-domain exact title plus majority-identical text;
    /// - cross-domain near-identical title plus strongly overlapping text;
    /// - cross-domain near-identical text with at least half the title shared.
    ///
    /// A shared event or a shared timeline is not enough: two different
    /// reports normally differ in both title and body. When text is missing
    /// or only loosely similar the hit stays a normal web link.
    private static func isWebReprint(
        _ candidate: WebFingerprint,
        of original: WebFingerprint
    ) -> Bool {
        let exactTitle = !candidate.preparedTitle.normalized.isEmpty
            && candidate.preparedTitle.normalized == original.preparedTitle.normalized
        let sameHost = !candidate.host.isEmpty && candidate.host == original.host
        let titleSimilarity = TopicFingerprint.similarity(
            candidate.preparedTitle,
            original.preparedTitle
        )
        let contentSimilarity = EvidenceDeduplicator.jaccard(
            candidate.content,
            original.content
        )
        // Short snippets can coincide by boilerplate alone. Only use a
        // content-based branch when both sides have enough text to compare.
        let contentIsComparable = candidate.content.count >= 60
            && original.content.count >= 60
        // The content-only branch is the easiest one to trigger from shared
        // boilerplate, so it needs a real paragraph and half the title shared.
        let contentIsStrong = candidate.content.count >= 120
            && original.content.count >= 120

        if sameHost, exactTitle { return true }
        // Exact title and byte-identical visible text is already convincing,
        // even when the provider snippet is shorter than the comparison floor.
        if exactTitle, !candidate.content.isEmpty, candidate.content == original.content {
            return true
        }
        if sameHost, contentIsComparable, contentSimilarity >= 0.85 { return true }
        if exactTitle, contentIsComparable, contentSimilarity >= 0.60 { return true }
        if contentIsComparable,
           titleSimilarity >= 0.92,
           contentSimilarity >= 0.70 { return true }
        if contentIsStrong,
           contentSimilarity >= 0.90,
           titleSimilarity >= 0.50 { return true }
        return false
    }

    /// Two passes: keep the best `maxPerDomain` rows per domain first, then
    /// append the rest in the same order. Nothing is dropped.
    static func diverse<T>(
        _ items: [T],
        maxPerDomain: Int,
        domain: (T) -> String
    ) -> [T] {
        guard maxPerDomain > 0 else { return items }
        var counts: [String: Int] = [:]
        var primary: [T] = []
        var overflow: [T] = []
        for item in items {
            let key = domain(item)
            let count = counts[key, default: 0]
            if count < maxPerDomain {
                primary.append(item)
                counts[key] = count + 1
            } else {
                overflow.append(item)
            }
        }
        return primary + overflow
    }
}
