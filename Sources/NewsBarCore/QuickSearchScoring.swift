import Foundation

/// Match tiers. A full title/entity hit always outranks a body hit; a partial
/// hit is a separate section and never displaces a whole match.
package enum QuickSearchMatchQuality: Int, Sendable, Comparable, CaseIterable {
    case partial = 0
    case bodyPhrase = 1
    case allTerms = 2
    case titlePhrase = 3
    case titleExact = 4

    package static func < (lhs: QuickSearchMatchQuality, rhs: QuickSearchMatchQuality) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    package var isPartial: Bool { self == .partial }

    /// Whether every query segment matched. Used only for coverage display.
    package var isWholeMatch: Bool { self != .partial }
}

/// The pure part of a local quick-search hit: tier, score and coverage.
///
/// Snippet materialization stays out of the score so a caller can rank, group
/// or persist a hit without building display text. `QuickSearchRanker.match`
/// composes the two in the app module.
package struct QuickSearchScore: Sendable, Equatable {
    package let quality: QuickSearchMatchQuality
    package let score: Double
    package let matchedTermCount: Int
    package let termCount: Int

    package var coverage: Double {
        termCount == 0 ? 0 : Double(matchedTermCount) / Double(termCount)
    }
}

/// Scores local text against a parsed query with no storage and no I/O.
///
/// The rules are the ones the reader and the workspace index already share:
/// fold width/case/diacritics, require every model signature, then rank exact
/// title, title phrase, all title terms, body phrase/all terms and finally a
/// partial hit.
package enum QuickSearchScoring {
    /// Scores one candidate. Returns `nil` when the query does not match at
    /// all. `title` should be the preferred display title; pass translated
    /// titles, original titles and subject aliases in `aliases` so a full
    /// entity hit is recognized.
    ///
    /// No snippet is built here; the caller materializes the excerpt with
    /// `QuickSearchText.snippet(in:for:)` after a non-nil score.
    package static func score(
        query: QuickSearchText.Query,
        title: String,
        aliases: [String] = [],
        body: String = "",
        url: String? = nil
    ) -> QuickSearchScore? {
        guard !query.isEmpty else { return nil }

        let titleVariants = ([title] + aliases)
            .map(QuickSearchText.normalized)
            .filter { !$0.isEmpty }
        let titleNormalized = titleVariants.joined(separator: " ")
        let bodySource = [body, url ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let bodyNormalized = QuickSearchText.normalized(bodySource)
        let titleCompact = QuickSearchText.compact(titleNormalized)
        let bodyCompact = QuickSearchText.compact(bodyNormalized)

        // Hard model gate. A query with a model number must carry its product
        // signature; "iPhone 16" never answers a 15-only article merely because
        // both mention 16 GB or a related product. Matching is token-aware so
        // "16e" is not read as "16".
        if query.hasModelSignature {
            guard query.modelSignatures.allSatisfy({ signature in
                QuickSearchText.containsSignature(signature, in: titleNormalized)
                    || QuickSearchText.containsSignature(signature, in: bodyNormalized)
            }) else {
                return nil
            }
        }

        let titleMatchedTerms = query.terms.filter {
            QuickSearchText.termIsSatisfied($0, in: titleNormalized)
        }
        let matchedCount = query.terms.filter { term in
            QuickSearchText.termIsSatisfied(term, in: titleNormalized)
                || QuickSearchText.termIsSatisfied(term, in: bodyNormalized)
        }.count
        let termCount = query.terms.count
        let coverage = termCount == 0 ? 0 : Double(matchedCount) / Double(termCount)

        let exactTitle = titleVariants.contains { $0 == query.normalized }
        let titlePhrase = !titleCompact.isEmpty
            && (titleNormalized.contains(query.normalized) || titleCompact.contains(query.compact))
        let bodyPhrase = !bodyNormalized.isEmpty
            && (bodyNormalized.contains(query.normalized) || bodyCompact.contains(query.compact))
        // "Whole words" means every query term appears in the title. A body
        // that carries all terms (or the full phrase) is a strong body hit and
        // ranks one tier lower.
        let titleHasAllTerms = termCount > 0 && titleMatchedTerms.count == termCount
        let bodyHasAllTerms = termCount > 0 && matchedCount == termCount

        let quality: QuickSearchMatchQuality
        let baseScore: Double
        if exactTitle {
            quality = .titleExact
            baseScore = 1_000
        } else if titlePhrase {
            quality = .titlePhrase
            baseScore = 800
        } else if titleHasAllTerms {
            quality = .allTerms
            baseScore = 700
        } else if bodyPhrase || bodyHasAllTerms {
            quality = .bodyPhrase
            baseScore = 500
        } else if termCount > 0, coverage >= 0.5 {
            quality = .partial
            baseScore = 100
        } else {
            return nil
        }

        let titleHits = titleMatchedTerms.count
        let score = baseScore
            + coverage * 100
            + Double(titleHits) * 15
            + (query.hasModelSignature ? 25 : 0)

        return QuickSearchScore(
            quality: quality,
            score: score,
            matchedTermCount: matchedCount,
            termCount: termCount
        )
    }

    /// Whether every query signature is present. Exposed for the UI's
    /// "why did this not match" diagnostics and for tests.
    package static func signaturesMatch(_ query: QuickSearchText.Query, in text: String) -> Bool {
        guard query.hasModelSignature else { return true }
        let normalized = QuickSearchText.normalized(text)
        return query.modelSignatures.allSatisfy {
            QuickSearchText.containsSignature($0, in: normalized)
        }
    }
}
