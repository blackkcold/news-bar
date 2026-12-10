import Foundation

/// Which page a research pass is allowed to read next.
///
/// This policy belongs to the evidence pipeline, not to the reader's
/// quick-search ranking. Both order web hits with some of the same ingredients
/// (source tier, provider rank, query role, topic coverage), but the reader
/// ranker orders a presentation list while this decides reading slots for a
/// report. Keeping the evidence side here lets the reader ranker change without
/// silently changing which sources a report reads.
///
/// The shared, genuinely generic helpers stay where they are:
/// `QuickSearchRanker.diverse` is a domain-cap ordering pass used by both.
enum EvidenceCandidateRanker {
    /// Lower is better. Retains the provider-rank + role-bonus contract the
    /// retriever already had and adds tier/relevance without changing the
    /// router or its failover order.
    ///
    /// Relevance can outweigh a tier difference: a full tier penalty is 16
    /// points and relevance contributes up to 60. An on-topic lower-tier page
    /// is therefore not buried under an off-topic or barely-related official
    /// page. `EvidenceRetriever` additionally sorts on-topic candidates ahead
    /// of off-topic ones.
    static func score(
        hit: SearchHit,
        roleBonus: Int,
        topic: String?
    ) -> Int {
        let base = min(max(1, hit.providerRank), 99) + roleBonus
        let tierPenalty = SourceTierCatalog.info(for: hit.url).tier.rawValue * 4
        let combined = hit.title + " " + hit.snippet
        let relevance: Double
        if let topic, !topic.isEmpty {
            relevance = TopicFingerprint.coverage(of: topic, in: combined)
        } else {
            relevance = 0
        }
        let relevanceBonus = Int((relevance * 60).rounded())
        return base + tierPenalty - relevanceBonus
    }

    /// Binary topical admission used by the retrieval ordering. A page with
    /// fewer than two shared topic tokens is off-topic; tier must not put it
    /// ahead of a page that actually answers the question.
    static func isOnTopic(hit: SearchHit, topic: String?) -> Bool {
        guard let topic, !topic.isEmpty else { return false }
        return TopicFingerprint.isOnTopic(hit.title + " " + hit.snippet, topic: topic)
    }
}
