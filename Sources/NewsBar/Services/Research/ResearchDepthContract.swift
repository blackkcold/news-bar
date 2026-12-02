import Foundation

/// What "more than the original article" means, in countable terms.
///
/// The comparison is against the pushed page (the seed), not against a word
/// count: an article can be long and still add nothing the reader did not
/// already have. The contract counts material the seed did not carry, from more
/// than one publisher, spread over the reader's questions.
///
/// This is measured, not enforced, for now. The engine already refuses to invent
/// coverage; turning these thresholds into a hard gate before they have been
/// calibrated on real runs would put a limitation on most reports. The one-line
/// switch to enforce will be added only after a week of real numbers.
struct ResearchDepthContract: Sendable, Equatable {
    struct Thresholds: Sendable, Equatable {
        let nonSeedQuotes: Int
        let factBearingQuotes: Int
        let nonSeedDomains: Int
        let coveredAngles: Int
        let mandatoryAngles: Int

        /// Floors, not targets. Each is set at or just under what this machine's
        /// reports already reach, so the contract answers "did this run cross
        /// the bar?" rather than "did it beat the median?".
        ///
        /// Measured on 82 reports: non-seed verified quotes median 3 (standard)
        /// and 5 (deep); quotes carrying an ASCII figure median 2 and 4;
        /// non-seed domains median 2 and 5.
        static func forDepth(_ depth: ResearchDepth) -> Thresholds {
            switch depth {
            case .quick:
                return Thresholds(
                    nonSeedQuotes: 2,
                    factBearingQuotes: 1,
                    nonSeedDomains: 1,
                    coveredAngles: 1,
                    mandatoryAngles: 1
                )
            case .standard:
                return Thresholds(
                    nonSeedQuotes: 3,
                    factBearingQuotes: 2,
                    nonSeedDomains: 2,
                    coveredAngles: 2,
                    mandatoryAngles: 1
                )
            case .deep:
                return Thresholds(
                    nonSeedQuotes: 5,
                    factBearingQuotes: 3,
                    nonSeedDomains: 3,
                    coveredAngles: 3,
                    mandatoryAngles: 2
                )
            }
        }
    }

    var thresholds: Thresholds
    var nonSeedQuotes = 0
    /// Verified, de-duplicated quotes including the seed page. Diagnostics uses
    /// this to separate "the pass extracted nothing" from "it extracted only
    /// material the reader already had".
    var verifiedQuotes = 0
    var factBearingQuotes = 0
    var nonSeedDomains = 0
    var coveredAngles = 0
    var mandatoryAnglesCovered = 0
    /// Stable machine keys, not reader-facing text. Diagnostics groups by these;
    /// a future hard gate would map them to localized limitation strings.
    var unmet: [String] = []

    var isMet: Bool { unmet.isEmpty }

    /// The axes the reader named: a comparison with last time, a comparison
    /// with elsewhere, and the shape of the outcome. `cause` and `next` are
    /// valuable but not mandatory — a story can be complete without them.
    static let mandatoryAnglePriority: [ResearchAngle] = [.time, .compare, .structure]

    static func mandatoryAngles(for topicKind: ResearchTopicKind) -> Set<ResearchAngle> {
        Set(mandatoryAnglePriority.filter { topicKind.supports($0) })
    }

    static func evaluate(
        candidates: [EvidenceCandidate],
        documents: [String: ResearchDocument],
        seedURL: String?,
        depth: ResearchDepth,
        topicKind: ResearchTopicKind
    ) -> ResearchDepthContract {
        let thresholds = Thresholds.forDepth(depth)
        let seedCanonical = seedURL.map { ContentIdentity.canonicalURL($0) } ?? ""

        var seen: Set<EvidenceIdentity.Key> = []
        var quotes: [(domain: String, quote: String)] = []
        var verifiedCount = 0
        for candidate in candidates {
            guard let key = EvidenceIdentity.key(for: candidate) else { continue }
            guard seen.insert(key).inserted else { continue }
            guard let document = documents[key.canonicalURL], document.isFullText else { continue }
            guard QuoteVerifier.verified(quote: candidate.quote, in: document.text) else { continue }
            verifiedCount += 1
            // The pushed page is the thing the report must add to. A quote from
            // it is verified, but it is not an extension.
            guard key.canonicalURL != seedCanonical else { continue }
            quotes.append((SourceTierCatalog.info(for: candidate.url).domain, candidate.quote))
        }

        let coverage = ResearchAngleCoverage.evaluate(
            // The contract measures what the report adds to the pushed page.
            // Facts extracted from the seed already answer the reader's
            // questions, so they must not count as covered axes: otherwise a
            // run can pass the angle requirement without a single non-seed
            // page addressing it. The gap round keeps its own evaluation over
            // all candidates, because a fact the seed already supplies is not a
            // gap worth searching for.
            seedCanonical.isEmpty
                ? candidates
                : candidates.filter {
                    ContentIdentity.canonicalURL($0.url) != seedCanonical
                },
            documents: documents
        )
        let mandatory = mandatoryAngles(for: topicKind)
        let coveredMandatory = mandatory.intersection(coverage.covered).count

        var contract = ResearchDepthContract(thresholds: thresholds)
        contract.verifiedQuotes = verifiedCount
        contract.nonSeedQuotes = quotes.count
        contract.factBearingQuotes = quotes.filter {
            ResearchPipeline.hasFactSignal($0.quote)
        }.count
        contract.nonSeedDomains = Set(quotes.map(\.domain)).count
        contract.coveredAngles = coverage.covered.count
        contract.mandatoryAnglesCovered = coveredMandatory

        if contract.nonSeedQuotes < thresholds.nonSeedQuotes {
            contract.unmet.append("nonSeedQuotes")
        }
        if contract.factBearingQuotes < thresholds.factBearingQuotes {
            contract.unmet.append("factBearingQuotes")
        }
        if contract.nonSeedDomains < thresholds.nonSeedDomains {
            contract.unmet.append("nonSeedDomains")
        }
        if contract.coveredAngles < thresholds.coveredAngles {
            contract.unmet.append("coveredAngles")
        }
        // A political topic has no competitor set and no market share to rank,
        // so the achievable number of mandatory axes is smaller than the
        // business threshold.
        if contract.mandatoryAnglesCovered < min(thresholds.mandatoryAngles, mandatory.count) {
            contract.unmet.append("mandatoryAngles")
        }
        return contract
    }
}
