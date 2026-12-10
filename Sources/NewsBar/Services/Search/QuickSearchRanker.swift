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
            title: title,
            aliases: aliases,
            body: body,
            url: url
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
    /// source tier, topic coverage and a per-domain diversity cap. This is a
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
        maxPerDomain: Int = 2
    ) -> [QuickSearchWebCandidate] {
        guard !hits.isEmpty else { return [] }

        var seenCanonical: Set<String> = []
        var originals: [WebFingerprint] = []
        var candidates: [QuickSearchWebCandidate] = []

        for hit in hits {
            let canonical = hit.canonicalURL
            guard !canonical.isEmpty, seenCanonical.insert(canonical).inserted else { continue }

            let fingerprint = WebFingerprint(
                canonicalURL: canonical,
                host: hit.domain,
                title: hit.title,
                normalizedTitle: EvidenceDeduplicator.normalizedTitle(hit.title),
                content: comparisonText(for: hit)
            )
            let duplicateOf = originals.first {
                isWebReprint(fingerprint, of: $0)
            }?.canonicalURL
            if duplicateOf == nil {
                originals.append(fingerprint)
            }

            let combined = hit.title + " " + hit.snippet
            let relevance = TopicFingerprint.coverage(of: query, in: combined)
            let onTopic = TopicFingerprint.isOnTopic(combined, topic: query)
            let tier = SourceTierCatalog.info(for: hit.url).tier
            let alreadyLocal = existingCanonicalURLs.contains(canonical)

            candidates.append(QuickSearchWebCandidate(
                hit: hit,
                relevance: relevance,
                isOnTopic: onTopic,
                tier: tier,
                // A reprint is not an increment. "External new" means a URL
                // the local list does not have and that is not already a
                // duplicate of another web hit.
                isExternalNew: !alreadyLocal && duplicateOf == nil,
                duplicateOf: duplicateOf
            ))
        }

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

            if lhs.tier != rhs.tier { return lhs.tier.rawValue < rhs.tier.rawValue }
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

    /// Relevance is a share of query tokens (0…1). Fixed 0.05 buckets let a
    /// clear relevance gap outrank site tier; inside a bucket, tier is the
    /// next key. A bucket is a pure function of one value, so comparing two
    /// candidates never forms the A > B > C > A cycle a dynamic epsilon can.
    private static let webRelevanceBucketCount = 20.0

    private static func webRelevanceValue(_ relevance: Double) -> Double {
        guard relevance.isFinite else { return 0 }
        return min(1, max(0, relevance))
    }

    private static func webRelevanceBucket(_ relevance: Double) -> Int {
        Int((webRelevanceValue(relevance) * webRelevanceBucketCount).rounded(.down))
    }

    private struct WebFingerprint {
        let canonicalURL: String
        let host: String
        let title: String
        let normalizedTitle: String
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
        let exactTitle = !candidate.normalizedTitle.isEmpty
            && candidate.normalizedTitle == original.normalizedTitle
        let sameHost = !candidate.host.isEmpty && candidate.host == original.host
        let titleSimilarity = TopicFingerprint.similarity(
            candidate.title,
            original.title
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
