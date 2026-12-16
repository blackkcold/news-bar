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

    /// A normalized text and its token set, computed once.
    ///
    /// `tokens` is the research identity set and is unchanged. `searchTokens`
    /// drops closed-class Latin function words ("at", "the", "of"): they occur
    /// in almost every English page, so counting them as topic evidence made a
    /// mixed query such as "苹果 Apple at Work 活动" look relevant to any page
    /// that happened to contain "at".
    struct Prepared: Sendable, Equatable {
        let normalized: String
        let tokens: Set<String>
        let searchTokens: Set<String>
    }

    static func prepare(_ text: String) -> Prepared {
        let normalizedText = normalized(text)
        let tokenSet = tokens(in: normalizedText)
        let searchSet = tokenSet.filter { token in
            guard token.hasPrefix("w:") else { return true }
            return !searchStopWords.contains(String(token.dropFirst(2)))
        }
        return Prepared(
            normalized: normalizedText,
            tokens: tokenSet,
            // A query made only of function words still has to match something.
            searchTokens: searchSet.isEmpty ? tokenSet : searchSet
        )
    }

    /// CJK bigrams plus Latin/digit word tokens, compared with Jaccard.
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        similarity(prepare(lhs), prepare(rhs))
    }

    static func similarity(_ lhs: Prepared, _ rhs: Prepared) -> Double {
        let left = lhs.tokens
        let right = rhs.tokens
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
        coverage(of: prepare(topic), in: prepare(text))
    }

    static func coverage(of topic: Prepared, in text: Prepared) -> Double {
        let topicTokens = topic.tokens
        guard !topicTokens.isEmpty else { return 0 }
        guard !text.tokens.isEmpty else { return 0 }
        return Double(topicTokens.intersection(text.tokens).count) / Double(topicTokens.count)
    }

    /// `coverage(of:in:)` restricted to the query's content tokens. Used for
    /// the quick-search web list, where a shared "at" or "the" is not evidence.
    static func searchCoverage(of topic: Prepared, in text: Prepared) -> Double {
        let topicTokens = topic.searchTokens
        guard !topicTokens.isEmpty else { return 0 }
        guard !text.tokens.isEmpty else { return 0 }
        return Double(topicTokens.intersection(text.searchTokens).count)
            / Double(topicTokens.count)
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

    /// The same two-token floor as `isOnTopic`, but function words are not
    /// evidence. This is the gate the automatic side window uses to decide
    /// whether the collected evidence still has a gap: it must not spend a
    /// dispatch because every English page contains "at".
    static func isOnTopicForSearch(_ text: Prepared, topic: Prepared) -> Bool {
        let topicTokens = topic.searchTokens
        guard !topicTokens.isEmpty else { return false }
        guard !text.tokens.isEmpty else { return false }
        let shared = topicTokens.intersection(text.searchTokens).count
        return shared >= min(pageRelevanceMinSharedTokens, topicTokens.count)
    }

    /// Stricter relevance for the quick-search web list.
    ///
    /// The two-token floor was measured for a *research* topic and is too
    /// permissive for a short mixed query: a four-requirement query admitted a
    /// page that shared only two generic tokens. Function words no longer count
    /// (`searchTokens`), and beyond a short topic the required share grows with
    /// the number of content tokens: at least a third of them, rounded up,
    /// never below two and never above the token count. A two-token query still
    /// needs both tokens; a six-token comparison still accepts a page about one
    /// side, which is what a comparison is.
    static func isSearchRelevant(_ text: Prepared, topic: Prepared) -> Bool {
        let topicTokens = topic.searchTokens
        guard !topicTokens.isEmpty else { return false }
        guard !text.tokens.isEmpty else { return false }
        let shared = topicTokens.intersection(text.searchTokens).count
        return shared >= searchRequiredSharedTokens(for: topicTokens)
    }

    static func searchRequiredSharedTokens(for topicTokens: Set<String>) -> Int {
        guard !topicTokens.isEmpty else { return 0 }
        let share = Int((Double(topicTokens.count) / 3).rounded(.up))
        return min(topicTokens.count, max(pageRelevanceMinSharedTokens, share))
    }

    /// Shared tokens a page must have before it counts as on-topic. See
    /// `isOnTopic(_:topic:)` for how the number was measured.
    static let pageRelevanceMinSharedTokens = 2

    /// Closed-class English words that carry no topic. Kept deliberately short:
    /// dropping a content word ("new", "all", "work") would change what the
    /// query asks for. CJK is untouched because bigram segmentation has no
    /// reliable function-word list here.
    private static let searchStopWords: Set<String> = [
        "a", "an", "the", "and", "or", "of", "for", "with", "to", "in", "on",
        "at", "by", "from", "as", "is", "are", "was", "were", "be", "it",
        "its", "this", "that", "these", "those", "vs", "versus", "via", "about",
    ]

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
