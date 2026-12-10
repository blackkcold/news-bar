import Foundation

struct QueryOutcome: Equatable, Sendable {
    let query: EvidenceQuery
    let hitCount: Int
    let failed: Bool
}

struct EvidencePageCandidate: Equatable, Sendable {
    let hit: SearchHit
    let discoveredBy: EvidenceQuery.Role
}

struct RetrievalResult: Equatable, Sendable {
    var candidates: [EvidencePageCandidate] = []
    var outcomes: [QueryOutcome] = []
    var foundCount: Int = 0
    var uniqueCount: Int = 0
    var attemptsUsed: Int = 0
    /// True only when every query failed. A successful query with zero hits is
    /// "no results", not "search unavailable".
    var searchUnavailable: Bool = false
    var failureDetail: String?

    static let empty = RetrievalResult()
}

/// Runs a `EvidenceQueryPlan` against the search router under one shared attempt
/// budget. The ticket is supplied by the run, not created per query: three
/// variants must not each receive a fresh six-attempt allowance.
enum EvidenceRetriever {
    typealias SearchHandler = @Sendable (
        _ query: SearchQuery,
        _ ticket: SearchAttemptTicket
    ) async throws -> [SearchHit]

    /// Per-query ceilings. Three queries × two attempts fills the run's
    /// six-attempt ticket exactly.
    static let maxAttemptsPerQuery = 2
    static let maxProviderAttemptsPerQuery = 2

    static func retrieve(
        plan: EvidenceQueryPlan,
        search: SearchHandler,
        ticket: SearchAttemptTicket,
        candidateCap: Int,
        language: AppLanguage
    ) async -> RetrievalResult {
        var result = RetrievalResult()
        let startUsed = ticket.used
        let cap = max(1, candidateCap)
        var scores: [String: Int] = [:]
        var onTopicByURL: [String: Bool] = [:]
        var pool: [String: EvidencePageCandidate] = [:]
        let topic = plan.queries.first(where: { $0.role == .original })?.text
            ?? plan.queries.first?.text

        for query in plan.queries {
            if Task.isCancelled { break }
            do {
                let hits = try await search(
                    SearchQuery(
                        text: query.text,
                        recency: query.recency,
                        language: language.bcp47,
                        maxResults: cap
                    ),
                    ticket
                )
                result.outcomes.append(
                    QueryOutcome(query: query, hitCount: hits.count, failed: false)
                )
                result.foundCount += hits.count

                for hit in hits {
                    let key = hit.canonicalURL
                    // Lower is better. Source tier and topic coverage are added
                    // to the existing provider-rank + role contract; the router
                    // and its failover order are untouched.
                    let score = EvidenceCandidateRanker.score(
                        hit: hit,
                        roleBonus: query.role.rankBonus,
                        topic: topic
                    )
                    if let current = scores[key], current <= score { continue }
                    scores[key] = score
                    onTopicByURL[key] = EvidenceCandidateRanker.isOnTopic(
                        hit: hit,
                        topic: topic
                    )
                    pool[key] = EvidencePageCandidate(hit: hit, discoveredBy: query.role)
                }
            } catch is CancellationError {
                break
            } catch {
                result.outcomes.append(
                    QueryOutcome(query: query, hitCount: 0, failed: true)
                )
                if result.failureDetail == nil {
                    result.failureDetail = error.localizedDescription
                }
            }
        }

        result.uniqueCount = pool.count
        let ordered = pool.values.sorted { lhs, rhs in
            let leftURL = lhs.hit.canonicalURL
            let rightURL = rhs.hit.canonicalURL
            // A page that shares the topic is a better reading candidate than
            // an off-topic page with a stronger domain. Tier only decides
            // inside each group, through `EvidenceCandidateRanker.score`.
            let leftOnTopic = onTopicByURL[leftURL] ?? false
            let rightOnTopic = onTopicByURL[rightURL] ?? false
            if leftOnTopic != rightOnTopic { return leftOnTopic }
            let left = scores[leftURL] ?? 0
            let right = scores[rightURL] ?? 0
            if left != right { return left < right }
            return leftURL < rightURL
        }
        // A single prolific domain must not fill every reading slot. The
        // overflow stays available after the first pass, so this is ordering,
        // not dropping. `diverse` is a generic two-pass domain cap shared with
        // the reader's web-link ordering — it carries no ranking policy; the
        // evidence score itself lives in `EvidenceCandidateRanker`.
        let diversified = QuickSearchRanker.diverse(
            ordered,
            maxPerDomain: 2,
            domain: { $0.hit.domain }
        )
        result.candidates = Array(diversified.prefix(cap))
        result.attemptsUsed = max(0, ticket.used - startUsed)
        result.searchUnavailable = !result.outcomes.isEmpty
            && result.outcomes.allSatisfy(\.failed)
        return result
    }
}
