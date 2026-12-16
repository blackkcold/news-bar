import Foundation

/// Query text handling for the reader's quick search.
///
/// The reader searches Chinese titles, mixed Chinese/Latin model names and
/// Latin headlines with one box, so a plain `contains` is not enough:
///
/// - width, case, diacritics and punctuation are folded before matching;
/// - a CJK run is compared by its bigrams, so "华为手机" still finds
///   "华为发布新手机" without a dictionary;
/// - a digit-bearing token (a model number) is a hard signature. "iPhone 16"
///   must not match "iPhone 15", and "Fold6" must not match "Fold5" merely
///   because the article mentions both products;
/// - a Latin word must appear as a whole token. Substring matching let "work"
///   answer "network" and "ai" answer "said", which is the main source of
///   mixed-script false recall in a bilingual query.
///
/// This type has no storage and no I/O. It is shared by the in-memory reader
/// results and the persistent workspace index so both rank the same way.
///
/// Pure text normalization and matching live in `NewsBarCore`; the app module
/// keeps only narrow internal aliases, so presentation and ranking types stay
/// on the app side.
package enum QuickSearchText {
    package struct Term: Sendable, Equatable {
        /// Normalized segment, spaces removed only in `compact`.
        package let text: String
        package let compact: String
        package let isCJKOnly: Bool
        package let cjkBigrams: [String]
        /// Any CJK scalar. A mixed CJK/Latin segment is matched by its literal
        /// text only: bigrams would cut across scripts.
        package let hasCJK: Bool
        package let hasDigit: Bool
        /// Every scalar is a Latin letter (no digits, no CJK). Only this shape
        /// gets word-boundary matching, which is what stops "work" from
        /// answering "network" while "Fold6" still answers "Fold 6".
        package let isLatinWord: Bool
        /// An article, preposition or particle such as "at" or "的".
        ///
        /// It stays in `text` so a phrase like "Apple at Work" is compared
        /// verbatim, but it is not a requirement of its own; see
        /// `Query.requirements`. A stop word that carries the whole query
        /// (the user typed only "at") is still required.
        package let isStopWord: Bool

        package init(text: String) {
            let scalars = Array(text.unicodeScalars)
            let cjkOnly = !scalars.isEmpty && scalars.allSatisfy(QuickSearchText.isCJK)
            self.text = text
            self.compact = QuickSearchText.compact(text)
            self.isCJKOnly = cjkOnly
            self.cjkBigrams = cjkOnly ? QuickSearchText.bigrams(text) : []
            self.hasCJK = scalars.contains(where: QuickSearchText.isCJK)
            self.hasDigit = scalars.contains { CharacterSet.decimalDigits.contains($0) }
            self.isLatinWord = !scalars.isEmpty && scalars.allSatisfy { scalar in
                CharacterSet.letters.contains(scalar) && !QuickSearchText.isCJK(scalar)
            }
            self.isStopWord = QuickSearchText.stopWords.contains(text)
        }
    }

    package struct Query: Sendable, Equatable {
        package let raw: String
        /// Folded text with single spaces between segments.
        package let normalized: String
        /// `normalized` with every space removed. Model names are compared here
        /// so "Fold 6" and "Fold6" are the same product.
        package let compact: String
        /// Every query segment, including stop words. Phrase comparison, the
        /// excerpt and highlighting all use this list unchanged.
        package let terms: [Term]
        /// One entry per thing the query actually asks for: a single term, or a
        /// pair of terms that name the same entity in two scripts. Indices point
        /// into `terms`.
        package let requirements: [[Int]]
        /// Adjacent alpha/CJK + digit pairs. Every signature must occur in the
        /// document as a token or adjacent-token window, which prevents a
        /// 15-series article from answering a 16-series query.
        package let modelSignatures: [String]

        package var isEmpty: Bool { normalized.isEmpty }
        package var hasModelSignature: Bool { !modelSignatures.isEmpty }
        package var requirementCount: Int { requirements.count }
    }

    // MARK: - Normalization

    package static func normalized(_ value: String) -> String {
        let folded = value
            .folding(
                options: [.widthInsensitive, .caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()

        var output = ""
        var pendingSpace = false
        for scalar in folded.unicodeScalars {
            if isWhitespace(scalar) {
                if !output.isEmpty { pendingSpace = true }
                continue
            }
            guard isCJK(scalar) || CharacterSet.alphanumerics.contains(scalar) else {
                // Punctuation and symbols separate words; they never join two
                // tokens into one accidental compound.
                if !output.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace, !output.isEmpty {
                output.append(" ")
            }
            pendingSpace = false
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    package static func compact(_ normalized: String) -> String {
        normalized.replacingOccurrences(of: " ", with: "")
    }

    package static func makeQuery(_ raw: String) -> Query {
        let normalized = normalized(raw)
        let compact = compact(normalized)
        let terms = terms(in: normalized)
        return Query(
            raw: raw.trimmingCharacters(in: .whitespacesAndNewlines),
            normalized: normalized,
            compact: compact,
            terms: terms,
            requirements: requirements(in: terms),
            modelSignatures: modelSignatures(in: normalized)
        )
    }

    // MARK: - Terms

    static func terms(in normalized: String) -> [Term] {
        normalized
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }
            .map(Term.init(text:))
    }

    /// Word tokens of already-normalized text. Punctuation became a space in
    /// `normalized`, so a plain split is a token split.
    package static func tokens(in normalized: String) -> [String] {
        normalized.split(separator: " ").map(String.init)
    }

    static func bigrams(_ value: String) -> [String] {
        let characters = Array(value)
        guard characters.count > 1 else { return characters.map(String.init) }
        return (0..<(characters.count - 1)).map { String(characters[$0...($0 + 1)]) }
    }

    /// Collapses the query into the things it asks for.
    ///
    /// A stop word is not a requirement when anything else is present, so
    /// "Apple at Work" asks for two things, not three, and the "at" inside the
    /// phrase cannot make an unrelated page look half-matched.
    ///
    /// A bilingual query that opens with both scripts for one name
    /// ("苹果 Apple at Work 活动") is the explicit clue that the two spellings
    /// are the same entity. The leading pair becomes one requirement, so an
    /// English page may satisfy it by "Apple" while a Chinese page may satisfy
    /// it by "苹果". This is deliberately narrow: it needs at least three
    /// requirements (a name plus a topic), so "iPhone 销量" is still two plain
    /// requirements and a page that only says "销量" cannot match it. No
    /// cross-language dictionary is involved.
    static func requirements(in terms: [Term]) -> [[Int]] {
        guard !terms.isEmpty else { return [] }

        let contentIndices = terms.indices.filter { !terms[$0].isStopWord }
        guard !contentIndices.isEmpty else {
            return terms.indices.map { [$0] }
        }

        var groups: [[Int]] = []
        var position = 0
        if contentIndices.count >= 3, contentIndices[0] + 1 == contentIndices[1] {
            let first = terms[contentIndices[0]]
            let second = terms[contentIndices[1]]
            if (first.isCJKOnly && second.isLatinWord)
                || (first.isLatinWord && second.isCJKOnly) {
                groups.append([contentIndices[0], contentIndices[1]])
                position = 2
            }
        }
        while position < contentIndices.count {
            groups.append([contentIndices[position]])
            position += 1
        }
        return groups
    }

    /// A model number is any token containing a digit. A pure number is joined
    /// to its neighbouring word ("iPhone 16", "Fold 6", "小米 15") so the
    /// product identity stays whole; the bare number is then not required on
    /// its own. "16" never matches "16e"/"16GB" because a pure numeric
    /// signature must be a whole token.
    static func modelSignatures(in normalized: String) -> [String] {
        let tokens = normalized.split(separator: " ").map(String.init)
        guard tokens.contains(where: { token in
            token.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        }) else { return [] }

        var signatures: [String] = []
        func add(_ value: String) {
            let key = compact(value)
            guard key.count >= 2, !signatures.contains(key) else { return }
            signatures.append(key)
        }

        for (index, token) in tokens.enumerated() {
            let hasDigit = token.unicodeScalars.contains {
                CharacterSet.decimalDigits.contains($0)
            }
            guard hasDigit, !isUnitToken(token) else { continue }
            // "5G", "4K", "3D", "1080P" are technologies or resolutions, not
            // product identities. Treating them as signatures made "5G 手机"
            // require the literal adjacency "5G手机" and miss "5G手机市场".
            if isDigitLeadingTechnology(token) { continue }

            let isPureDigits = token.unicodeScalars.allSatisfy {
                CharacterSet.decimalDigits.contains($0)
            }
            // A long bare number is a year, a price or a capacity, not a
            // product identity. Only a Latin model word ("PC 2545") may join
            // it; "2026 手机" must not require the literal "2026手机".
            if isPureDigits, token.count > 2 {
                if index > 0, isLatinToken(tokens[index - 1]), isJoinable(tokens[index - 1]) {
                    add(tokens[index - 1] + token)
                } else if index + 1 < tokens.count,
                          isLatinToken(tokens[index + 1]),
                          isJoinable(tokens[index + 1]) {
                    add(token + tokens[index + 1])
                }
                continue
            }
            let previous = index > 0 && isJoinable(tokens[index - 1])
                ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count && isJoinable(tokens[index + 1])
                ? tokens[index + 1] : nil
            let before = signatures.count
            if let previous { add(previous + token) }
            if let next { add(token + next) }
            if !isPureDigits || signatures.count == before {
                add(token)
            }
        }
        return signatures
    }

    /// Token-aware signature matching. Substring matching alone would let
    /// "16" match "16e"/"16GB"; a token or adjacent-token window is required.
    package static func containsSignature(_ signature: String, in normalized: String) -> Bool {
        containsSignature(signature, tokens: tokens(in: normalized))
    }

    /// Same rule as `containsSignature(_:in:)`, with the document's tokens
    /// already split. Scoring uses this so one document is tokenized once
    /// instead of once per query signature.
    package static func containsSignature(_ signature: String, tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return false }

        for token in tokens {
            if token == signature { return true }
            if token.hasSuffix(signature), !isPureDigits(signature) {
                return true
            }
            if token.hasPrefix(signature) {
                let remainder = String(token.dropFirst(signature.count))
                if productSuffixes.contains(where: { remainder.hasPrefix($0) }) {
                    return true
                }
            }
        }

        guard tokens.count >= 2 else { return false }
        for size in 2...min(3, tokens.count) {
            for start in 0...(tokens.count - size) {
                let joined = tokens[start..<(start + size)].joined()
                if joined == signature { return true }
                guard !isPureDigits(signature) else { continue }
                // The query may omit a brand prefix ("15 Ultra" vs
                // "小米15Ultra") or add a known variant suffix ("16 Pro" vs
                // "iPhone16ProMax").
                if joined.hasSuffix(signature) { return true }
                if joined.hasPrefix(signature) {
                    let remainder = String(joined.dropFirst(signature.count))
                    if productSuffixes.contains(where: { remainder.hasPrefix($0) }) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isPureDigits(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            CharacterSet.decimalDigits.contains($0)
        }
    }

    private static let productSuffixes: [String] = [
        "pro", "max", "plus", "ultra", "mini", "air", "lite", "note",
        "edge", "fold", "flip", "se", "fe", "turbo",
    ]

    private static func isJoinable(_ token: String) -> Bool {
        guard token.count >= 2 else { return false }
        // Two bare numbers do not form a product name ("iPhone 16 128" must
        // not require the literal "16128").
        guard !isPureDigits(token) else { return false }
        return !stopWords.contains(token) && !isUnitToken(token)
    }

    private static func isLatinToken(_ token: String) -> Bool {
        token.unicodeScalars.contains { CharacterSet.letters.contains($0) && !isCJK($0) }
    }

    /// Storage, screen and battery figures describe a variant, not a product
    /// identity. "16 128GB" must still find an article that says "iPhone 16"
    /// in the title and "128 GB" in the body.
    private static func isUnitToken(_ token: String) -> Bool {
        let units = ["gb", "tb", "mb", "mm", "cm", "mah", "wh", "hz", "inch", "寸", "英寸", "kw", "mp"]
        let hasDigit = token.unicodeScalars.contains {
            CharacterSet.decimalDigits.contains($0)
        }
        return units.contains { unit in
            token == unit || (hasDigit && token.hasSuffix(unit))
        }
    }

    /// A digit-leading alphanumeric token describes a generation, network or
    /// resolution ("5g", "4k", "1080p"), not a model. Letter-leading tokens
    /// such as "A15", "P70" and "X100" remain product signatures.
    private static func isDigitLeadingTechnology(_ token: String) -> Bool {
        guard let first = token.unicodeScalars.first,
              CharacterSet.decimalDigits.contains(first) else { return false }
        return token.unicodeScalars.contains { CharacterSet.letters.contains($0) }
            || token.unicodeScalars.contains(where: isCJK)
    }

    /// Function words that never carry a topic by themselves. The list is
    /// small and closed on purpose: removing "work", "apple" or "new" would
    /// silently drop real query terms.
    private static let stopWords: Set<String> = [
        "和", "与", "的", "及", "或", "在", "是", "了", "吗", "呢", "个", "款",
        "and", "or", "of", "the", "for", "with", "to", "in", "on", "at",
        "a", "an", "by", "from", "as", "is", "are", "was", "were", "be",
        "it", "its", "this", "that", "vs", "versus", "via", "about",
    ]

    // MARK: - Matching primitives

    /// Whether one query segment is present. CJK segments allow a two-bigram
    /// majority so an unsegmented compound still finds a longer sentence.
    ///
    /// Latin words are matched against whole tokens. A Latin term with digits
    /// stays on the compact path so "fold6" still finds "fold 6"; a pure
    /// letter term additionally accepts a digit-suffixed token ("fold" finds
    /// "fold6") but never a substring ("work" does not find "network").
    package static func termIsSatisfied(_ term: Term, in normalized: String) -> Bool {
        evaluate(
            term,
            normalized: normalized,
            compactText: compact(normalized),
            tokens: tokens(in: normalized)
        )
    }

    static func evaluate(
        _ term: Term,
        normalized: String,
        compactText: String,
        tokens: [String]
    ) -> Bool {
        if term.hasCJK {
            if normalized.contains(term.text) { return true }
            guard term.isCJKOnly else { return false }
            let grams = term.cjkBigrams
            guard !grams.isEmpty else { return false }
            if grams.count == 1 {
                return normalized.contains(grams[0])
            }
            let matched = grams.filter { normalized.contains($0) }.count
            let required = max(2, Int((Double(grams.count) * 0.66).rounded(.up)))
            return matched >= required
        }
        if term.hasDigit {
            // Model spellings join across a space ("fold6" ↔ "fold 6") and a
            // product may add a variant suffix, so the compact form is kept.
            return compactText.contains(term.compact)
        }
        for token in tokens {
            if token == term.text { return true }
            // "fold" answers "fold6": the join is a model spelling, not a
            // substring coincidence.
            if token.hasPrefix(term.text) {
                let remainder = token.dropFirst(term.text.count)
                if !remainder.isEmpty, remainder.allSatisfy({
                    $0.isNumber
                }) {
                    return true
                }
            }
        }
        return false
    }

    /// Exact token-sequence phrase presence. " ai " does not occur in
    /// " said the model ", while " apple at work " does occur in
    /// " apple at work 活动 ". CJK compounds are unchanged: they rely on the
    /// bigram rule above.
    package static func containsPhrase(_ phrase: String, in normalized: String) -> Bool {
        guard !phrase.isEmpty, !normalized.isEmpty else { return false }
        return (" " + normalized + " ").contains(" " + phrase + " ")
    }

    /// A document prepared once for one query: normalized title variants,
    /// compact forms and split tokens. Scoring reuses these across every term
    /// and signature instead of re-normalizing and re-compacting per check.
    ///
    /// It is `Sendable` and holds no references to app models, so the pure
    /// scoring loop can run off the main actor unchanged.
    package struct PreparedDocument: Sendable, Equatable {
        package let titleVariants: [String]
        package let titleNormalized: String
        package let titleCompact: String
        package let titleTokens: [String]
        package let bodyNormalized: String
        package let bodyCompact: String
        package let bodyTokens: [String]

        package init(title: String, aliases: [String] = [], body: String = "", url: String? = nil) {
            let variants = ([title] + aliases)
                .map(QuickSearchText.normalized)
                .filter { !$0.isEmpty }
            let titleText = variants.joined(separator: " ")
            let bodySource = [body, url ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let bodyText = QuickSearchText.normalized(bodySource)

            self.titleVariants = variants
            self.titleNormalized = titleText
            self.titleCompact = QuickSearchText.compact(titleText)
            self.titleTokens = QuickSearchText.tokens(in: titleText)
            self.bodyNormalized = bodyText
            self.bodyCompact = QuickSearchText.compact(bodyText)
            self.bodyTokens = QuickSearchText.tokens(in: bodyText)
        }

        package func termIsSatisfied(_ term: Term, inTitle: Bool) -> Bool {
            guard inTitle else {
                return QuickSearchText.evaluate(
                    term,
                    normalized: bodyNormalized,
                    compactText: bodyCompact,
                    tokens: bodyTokens
                )
            }
            return QuickSearchText.evaluate(
                term,
                normalized: titleNormalized,
                compactText: titleCompact,
                tokens: titleTokens
            )
        }
    }

    /// Hit-centred short excerpt. The full page is never stored; callers pass
    /// the already-indexed snippet.
    package static func snippet(
        in text: String,
        for query: Query,
        limit: Int = 160
    ) -> String {
        let cleaned = text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }

        // A lone "at" would center the excerpt on the first preposition in the
        // page. When content terms exist, they choose the excerpt.
        let contentTerms = query.terms.filter { !$0.isStopWord }
        let needleTerms = contentTerms.isEmpty ? query.terms : contentTerms

        var needles: [String] = []
        if !query.raw.isEmpty { needles.append(query.raw) }
        needles.append(contentsOf: needleTerms.map(\.text))
        for term in needleTerms where term.isCJKOnly {
            needles.append(contentsOf: term.cjkBigrams)
        }
        needles = needles
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        var matchRange: Range<String.Index>?
        for needle in needles {
            if let range = cleaned.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            ) {
                matchRange = range
                break
            }
        }

        let characters = Array(cleaned)
        guard characters.count > limit else { return cleaned }

        let matchOffset: Int
        if let matchRange {
            matchOffset = cleaned.distance(from: cleaned.startIndex, to: matchRange.lowerBound)
        } else {
            matchOffset = 0
        }
        let start = max(0, min(characters.count - limit, matchOffset - limit / 4))
        let end = min(characters.count, start + limit)
        var excerpt = String(characters[start..<end])
        if start > 0 { excerpt = "…" + excerpt }
        if end < characters.count { excerpt += "…" }
        return excerpt
    }

    // MARK: - Scalar helpers

    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF,   // Hiragana / Katakana
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xAC00...0xD7AF:   // Hangul
            return true
        default:
            return false
        }
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar)
    }
}
