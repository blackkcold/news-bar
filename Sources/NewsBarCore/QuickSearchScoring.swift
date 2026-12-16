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
///
/// Counting is per *requirement*, not per raw segment: a stop word inside a
/// phrase does not count, and a bilingual name written in both scripts counts
/// once. See `QuickSearchText.requirements(in:)`.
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
        score(
            query: query,
            document: QuickSearchText.PreparedDocument(
                title: title,
                aliases: aliases,
                body: body,
                url: url
            )
        )
    }

    /// Scores an already-normalized candidate. The caller may prepare the
    /// document once and reuse it, or prepare it off the main actor; nothing
    /// here touches shared state.
    package static func score(
        query: QuickSearchText.Query,
        document: QuickSearchText.PreparedDocument
    ) -> QuickSearchScore? {
        guard !query.isEmpty else { return nil }

        // Hard model gate. A query with a model number must carry its product
        // signature; "iPhone 16" never answers a 15-only article merely because
        // both mention 16 GB or a related product. Matching is token-aware so
        // "16e" is not read as "16".
        if query.hasModelSignature {
            guard query.modelSignatures.allSatisfy({ signature in
                QuickSearchText.containsSignature(signature, tokens: document.titleTokens)
                    || QuickSearchText.containsSignature(signature, tokens: document.bodyTokens)
            }) else {
                return nil
            }
        }

        let requirementCount = query.requirementCount
        func isSatisfied(_ requirement: [Int], inTitle: Bool) -> Bool {
            requirement.contains { document.termIsSatisfied(query.terms[$0], inTitle: inTitle) }
        }

        // One pass per requirement. The title is asked once, and the body is
        // asked only for a requirement the title did not already satisfy —
        // exactly the two counts the tier rules need, without evaluating every
        // title requirement twice (the earlier two-filter form did) or probing
        // a body that a title hit already covers.
        var titleMatchedCount = 0
        var matchedCount = 0
        for requirement in query.requirements {
            if isSatisfied(requirement, inTitle: true) {
                titleMatchedCount += 1
                matchedCount += 1
            } else if isSatisfied(requirement, inTitle: false) {
                matchedCount += 1
            }
        }
        let coverage = requirementCount == 0
            ? 0
            : Double(matchedCount) / Double(requirementCount)

        // Tiers are decided in order and each phrase probe is pure, so a probe
        // runs only for a candidate that still needs it: an exact title never
        // pays for title or body phrase search. Results are unchanged.
        let quality: QuickSearchMatchQuality
        let baseScore: Double
        if document.titleVariants.contains(query.normalized) {
            quality = .titleExact
            baseScore = 1_000
        } else if QuickSearchScoring.titlePhrase(query, in: document) {
            quality = .titlePhrase
            baseScore = 800
        } else if requirementCount > 0, titleMatchedCount == requirementCount {
            // "Whole words" means every requirement appears in the title.
            quality = .allTerms
            baseScore = 700
        } else if QuickSearchScoring.bodyPhrase(query, in: document)
                    || (requirementCount > 0 && matchedCount == requirementCount) {
            // A body that carries all requirements (or the full phrase) is a
            // strong body hit and ranks one tier lower.
            quality = .bodyPhrase
            baseScore = 500
        } else if requirementCount > 0, coverage >= 0.5 {
            quality = .partial
            baseScore = 100
        } else {
            return nil
        }

        let score = baseScore
            + coverage * 100
            + Double(titleMatchedCount) * 15
            + (query.hasModelSignature ? 25 : 0)

        return QuickSearchScore(
            quality: quality,
            score: score,
            matchedTermCount: matchedCount,
            termCount: requirementCount
        )
    }

    /// Phrase presence with token boundaries, plus the compact form for a
    /// multi-segment query ("Fold 6" ↔ "Fold6", "apple at work" ↔ "AppleAtWork")
    /// or a single model spelling ("fold6" ↔ "Fold 6"). A lone non-model Latin
    /// token is never compared by substring: "ai" must not be a title phrase
    /// because the title says "said".
    private static func allowsCompactPhrase(_ query: QuickSearchText.Query) -> Bool {
        query.requirementCount >= 2 || query.hasModelSignature
    }

    private static func titlePhrase(
        _ query: QuickSearchText.Query,
        in document: QuickSearchText.PreparedDocument
    ) -> Bool {
        guard !document.titleNormalized.isEmpty else { return false }
        if QuickSearchText.containsPhrase(query.normalized, in: document.titleNormalized) {
            return true
        }
        guard allowsCompactPhrase(query) else { return false }
        return document.titleCompact.contains(query.compact)
    }

    private static func bodyPhrase(
        _ query: QuickSearchText.Query,
        in document: QuickSearchText.PreparedDocument
    ) -> Bool {
        guard !document.bodyNormalized.isEmpty else { return false }
        if QuickSearchText.containsPhrase(query.normalized, in: document.bodyNormalized) {
            return true
        }
        guard allowsCompactPhrase(query) else { return false }
        return document.bodyCompact.contains(query.compact)
    }

    /// Whether every query signature is present. Exposed for the UI's
    /// "why did this not match" diagnostics and for tests.
    package static func signaturesMatch(_ query: QuickSearchText.Query, in text: String) -> Bool {
        guard query.hasModelSignature else { return true }
        let normalized = QuickSearchText.normalized(text)
        let tokens = QuickSearchText.tokens(in: normalized)
        return query.modelSignatures.allSatisfy {
            QuickSearchText.containsSignature($0, tokens: tokens)
        }
    }
}
