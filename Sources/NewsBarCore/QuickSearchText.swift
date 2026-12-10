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
///   because the article mentions both products.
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
    }

    package struct Query: Sendable, Equatable {
        package let raw: String
        /// Folded text with single spaces between segments.
        package let normalized: String
        /// `normalized` with every space removed. Model names are compared here
        /// so "Fold 6" and "Fold6" are the same product.
        package let compact: String
        package let terms: [Term]
        /// Adjacent alpha/CJK + digit pairs. Every signature must occur in the
        /// document as a token or adjacent-token window, which prevents a
        /// 15-series article from answering a 16-series query.
        package let modelSignatures: [String]

        package var isEmpty: Bool { normalized.isEmpty }
        package var hasModelSignature: Bool { !modelSignatures.isEmpty }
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
            modelSignatures: modelSignatures(in: normalized)
        )
    }

    // MARK: - Terms

    static func terms(in normalized: String) -> [Term] {
        normalized
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }
            .map { segment in
                let scalars = Array(segment.unicodeScalars)
                let isCJKOnly = !scalars.isEmpty && scalars.allSatisfy(isCJK)
                return Term(
                    text: segment,
                    compact: compact(segment),
                    isCJKOnly: isCJKOnly,
                    cjkBigrams: isCJKOnly ? bigrams(segment) : []
                )
            }
    }

    static func bigrams(_ value: String) -> [String] {
        let characters = Array(value)
        guard characters.count > 1 else { return characters.map(String.init) }
        return (0..<(characters.count - 1)).map { String(characters[$0...($0 + 1)]) }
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
        let tokens = normalized.split(separator: " ").map { compact(String($0)) }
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

    private static let stopWords: Set<String> = [
        "和", "与", "的", "及", "或", "在", "是", "了", "吗", "呢", "个", "款",
        "and", "or", "of", "the", "for", "with", "to", "in", "on", "at",
    ]

    // MARK: - Matching primitives

    /// Whether one query segment is present. CJK segments allow a two-bigram
    /// majority so an unsegmented compound still finds a longer sentence.
    package static func termIsSatisfied(_ term: Term, in normalized: String) -> Bool {
        if normalized.contains(term.text) { return true }
        if term.isCJKOnly {
            let grams = term.cjkBigrams
            guard !grams.isEmpty else { return false }
            if grams.count == 1 {
                return normalized.contains(grams[0])
            }
            let matched = grams.filter { normalized.contains($0) }.count
            let required = max(2, Int((Double(grams.count) * 0.66).rounded(.up)))
            return matched >= required
        }
        // "Fold6" in the query must also find "Fold 6" in a title.
        return compact(normalized).contains(term.compact)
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

        var needles: [String] = []
        if !query.raw.isEmpty { needles.append(query.raw) }
        needles.append(contentsOf: query.terms.map(\.text))
        for term in query.terms where term.isCJKOnly {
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
