import Foundation

/// Topic identity and near-duplicate detection.
///
/// Exact identity is `SHA256(normalized title)`. Fuzzy merging is deliberately
/// strict: 0.92 Jaccard similarity, a 48-hour window, the same seed domain, and
/// only between automatically-created records. A manual record is never merged
/// implicitly — the user can always delete a wrong duplicate instead.
enum TopicFingerprint {
    static let fuzzyMergeThreshold = 0.92
    static let fuzzyMergeWindow: TimeInterval = 48 * 3600

    /// Removes `#`, punctuation, symbols and emoji; folds width and case;
    /// collapses whitespace. Letters, digits, marks and inner spaces remain.
    static func normalized(_ title: String) -> String {
        let folded = title
            .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()

        var output = ""
        var pendingSpace = false
        for scalar in folded.unicodeScalars {
            if isWhitespace(scalar) {
                if !output.isEmpty { pendingSpace = true }
                continue
            }
            guard isKept(scalar) else { continue }
            if pendingSpace, !output.isEmpty {
                output.append(" ")
            }
            pendingSpace = false
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    static func key(for title: String) -> String {
        ContentIdentity.digest("topic-v1\n" + normalized(title))
    }

    /// CJK bigrams plus Latin/digit word tokens, compared with Jaccard.
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let left = tokens(in: normalized(lhs))
        let right = tokens(in: normalized(rhs))
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let intersection = left.intersection(right).count
        let union = left.union(right).count
        guard union > 0 else { return 0 }
        return Double(intersection) / Double(union)
    }

    /// How much of `topic` is present in `text`, as a share of the *topic's*
    /// own tokens. Asymmetric on purpose: `similarity` answers "are these the
    /// same story", which two long headlines both dilute; this answers "is this
    /// page about the story at all", which a long page should not be punished
    /// for.
    static func coverage(of topic: String, in text: String) -> Double {
        let topicTokens = tokens(in: normalized(topic))
        guard !topicTokens.isEmpty else { return 0 }
        let textTokens = tokens(in: normalized(text))
        guard !textTokens.isEmpty else { return 0 }
        return Double(topicTokens.intersection(textTokens).count) / Double(topicTokens.count)
    }

    /// Whether a page is about `topic` for ordering purposes.
    ///
    /// Two shared tokens, not a coverage share. A share alone was measured and
    /// rejected: one token out of a twelve-token topic already scores 0.083,
    /// above any threshold that still admitted real matches, so a page sharing
    /// only the generic word 央行 was counted as on-topic. Two tokens is what
    /// separates the two populations on this machine:
    ///
    /// - sources that became evidence: median 3 shared tokens, 0.133 coverage;
    /// - sources that were dropped: median 0.5 shared tokens, 0.015 coverage.
    ///
    /// Requiring ≥2 shared tokens splits them at 91.2% precision / 62.4%
    /// recall. Requiring the coverage share instead gave 83.5% precision at the
    /// same recall — it let the single-generic-word pages through.
    ///
    /// A topic with only one token cannot share two, so the floor is the topic's
    /// own token count for very short topics. Otherwise a one-word topic would
    /// match nothing and every page would lose its ordering.
    static func isOnTopic(_ text: String, topic: String) -> Bool {
        let topicTokens = tokens(in: normalized(topic))
        guard !topicTokens.isEmpty else { return false }
        let textTokens = tokens(in: normalized(text))
        guard !textTokens.isEmpty else { return false }
        let shared = topicTokens.intersection(textTokens).count
        return shared >= min(pageRelevanceMinSharedTokens, topicTokens.count)
    }

    /// Shared tokens a page must have before it counts as on-topic. See
    /// `isOnTopic(_:topic:)` for how the number was measured.
    static let pageRelevanceMinSharedTokens = 2

    /// Fuzzy duplicate policy for automatically-created records only.
    static func shouldFuzzyMerge(
        title: String,
        seedURL: String?,
        source: NewsSource,
        origin: ResearchOrigin,
        with existing: ResearchRecord,
        now: Date = Date()
    ) -> Bool {
        guard origin.isAutomatic, existing.origin.isAutomatic else { return false }
        guard abs(now.timeIntervalSince(existing.lastSeenAt)) <= fuzzyMergeWindow else { return false }

        let candidateDomain = domain(for: seedURL) ?? domain(for: source)
        let existingDomain = domain(for: existing.seed.url) ?? domain(for: existing.seed.source)
        guard let candidateDomain, let existingDomain, candidateDomain == existingDomain else {
            return false
        }

        let normalizedTitle = normalized(title)
        var best = similarity(normalizedTitle, existing.topic)
        for alias in existing.aliases {
            best = max(best, similarity(normalizedTitle, alias))
        }
        return best >= fuzzyMergeThreshold
    }

    private static func tokens(in normalized: String) -> Set<String> {
        var tokens: Set<String> = []
        var latin = ""
        var cjkCharacters: [String] = []

        func flushLatin() {
            guard !latin.isEmpty else { return }
            tokens.insert("w:" + latin)
            latin = ""
        }

        func flushCJK() {
            if cjkCharacters.count == 1 {
                tokens.insert("c:" + cjkCharacters[0])
            } else if cjkCharacters.count > 1 {
                for index in 0..<(cjkCharacters.count - 1) {
                    tokens.insert("c:" + cjkCharacters[index] + cjkCharacters[index + 1])
                }
            }
            cjkCharacters.removeAll(keepingCapacity: true)
        }

        for scalar in normalized.unicodeScalars {
            if isCJK(scalar) {
                flushLatin()
                cjkCharacters.append(String(scalar))
            } else if isWhitespace(scalar) {
                flushLatin()
                flushCJK()
            } else {
                flushCJK()
                latin.unicodeScalars.append(scalar)
            }
        }
        flushLatin()
        flushCJK()
        return tokens
    }

    private static func isKept(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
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

    private static func domain(for url: String?) -> String? {
        guard let url, let host = URL(string: url)?.host, !host.isEmpty else { return nil }
        let domain = SourceTierCatalog.registrableDomain(host)
        return domain.isEmpty ? nil : domain
    }

    private static func domain(for source: NewsSource) -> String? {
        switch source {
        case .weibo:
            return "weibo.com"
        case .bilibili:
            return "bilibili.com"
        case let .rss(_, url):
            return domain(for: url)
        }
    }
}
