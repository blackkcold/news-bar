import Foundation

/// Deterministic quote matching. The model's quote is split on ellipses; each
/// surviving segment must appear verbatim in the fetched page text. A hit rate
/// of 0.6 with at least one hit is enough to keep the evidence verified. A
/// failed check only lowers confidence — evidence is never deleted for it.
enum QuoteVerifier {
    static let minimumSegmentLength = 8
    static let minimumHitRatio = 0.6

    static func normalize(_ text: String) -> String {
        var value = text
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))

        let punctuation: [Character: Character] = [
            "，": ",", "。": ".", "！": "!", "？": "?", "；": ";", "：": ":",
            "（": "(", "）": ")", "【": "[", "】": "]", "「": "\"", "」": "\"",
            "『": "\"", "』": "\"", "“": "\"", "”": "\"", "‘": "'", "’": "'",
            "、": ",", "～": "~", "—": "-", "–": "-",
        ]
        value = String(value.map { punctuation[$0] ?? $0 })

        let whitespace = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet.controlCharacters)
        value = value.unicodeScalars
            .filter { !whitespace.contains($0) }
            .map(String.init)
            .joined()
        return value.lowercased()
    }

    static func segments(of quote: String) -> [String] {
        let pattern = #"…+|\.{3,}|⋯+"#
        let regex = try? NSRegularExpression(pattern: pattern, options: [])
        let range = NSRange(quote.startIndex..., in: quote)
        let parts: [String]
        if let regex {
            parts = regex.stringByReplacingMatches(in: quote, options: [], range: range, withTemplate: "\u{0001}")
                .components(separatedBy: "\u{0001}")
        } else {
            parts = [quote]
        }

        let normalized = parts
            .map(normalize)
            .filter { $0.count >= minimumSegmentLength }
        if !normalized.isEmpty { return normalized }

        let whole = normalize(quote)
        return whole.count >= minimumSegmentLength ? [whole] : []
    }

    /// How much of a quote the page actually contains.
    ///
    /// Kept separate from `verified` because the two questions differ. "Are these
    /// the speaker's exact words" keeps the 0.6 threshold above; "did the speaker
    /// say anything like this at all" is a much weaker bar, and it is the bar
    /// that decides whether an item is a loose quotation or an invention. A
    /// quote sharing nothing with the page is not a paraphrase: there is no
    /// evidence the position was ever stated.
    struct Match: Equatable, Sendable {
        /// Segments that were long enough to check.
        var segments: Int
        /// Segments that appear verbatim in the page.
        var hits: Int
        /// True when the page contains at least one normalized run of the quote
        /// of the required length. A shortened or reworded real sentence keeps a
        /// run; a sentence the model wrote for a person the page merely mentions
        /// does not.
        var sharesRun: Bool

        /// Verbatim enough to render in quote marks. Unchanged rule.
        var isVerified: Bool {
            guard hits >= 1, segments > 0 else { return false }
            return Double(hits) / Double(segments) >= QuoteVerifier.minimumHitRatio
        }
    }

    /// The shortest run that counts as the same words.
    ///
    /// Not a flat `minimumSegmentLength`: a short item ("销量好于预期") can never
    /// contain an eight-character run and would be dropped for being brief
    /// rather than for being invented. Half the quote's length, capped at the
    /// segment threshold, keeps short real items and long fabrications apart.
    static func requiredRun(for quote: String) -> Int {
        let count = normalize(quote).count
        guard count > 0 else { return minimumSegmentLength }
        return min(minimumSegmentLength, max(2, count / 2))
    }

    /// Whether any window of `length` characters in the quote appears in the page.
    static func sharesRun(_ quote: String, page: String, length: Int) -> Bool {
        let characters = Array(quote)
        guard length > 0, characters.count >= length, !page.isEmpty else { return false }
        var start = 0
        while start + length <= characters.count {
            if page.contains(String(characters[start..<(start + length)])) { return true }
            start += 1
        }
        return false
    }

    static func match(quote: String, in pageText: String) -> Match {
        let segments = segments(of: quote)
        let page = normalize(pageText)
        var hits = 0
        if !page.isEmpty {
            hits = segments.filter { page.contains($0) }.count
        }
        let normalizedQuote = normalize(quote)
        return Match(
            segments: segments.count,
            hits: hits,
            sharesRun: sharesRun(
                normalizedQuote,
                page: page,
                length: requiredRun(for: quote)
            )
        )
    }

    static func verified(quote: String, in pageText: String) -> Bool {
        match(quote: quote, in: pageText).isVerified
    }
}

struct ReportValidationInput: Sendable {
    var draft: ResearchDraft
    var candidates: [EvidenceCandidate]
    var plannedClaims: [String]
    /// Canonical URL → fetched document. Snippet-only hits are included so a
    /// quote can still be checked against the snippet it came from.
    var documents: [String: ResearchDocument]
    /// Canonical URLs from this run's search results plus the seed URL.
    var allowedURLs: Set<String>
    var searchStatus: BurstSearchStatus
    var pagesRead: Int
    var truncated: Bool
    var depth: ResearchDepth
    var method: ResearchMethod
    var now: Date = Date()
    var language: AppLanguage = L10n.currentLanguage
}

/// Recomputes everything that can be derived deterministically. The model's
/// verdict is never trusted: evidence IDs, quotes, dates, syndication,
/// independence, claim status and the final verdict are all rebuilt here.
enum ReportValidator {
    static func validate(_ input: ReportValidationInput) -> BurstResearch {
        let allowed = Set(input.allowedURLs.map { ContentIdentity.canonicalURL($0) })

        // When extraction produced no candidates, fall back to the inline
        // evidence the synthesis model returned. It goes through the same URL
        // whitelist and verbatim quote check, so an ungrounded URL is dropped.
        var effectiveCandidates = input.candidates
        if effectiveCandidates.isEmpty {
            effectiveCandidates = input.draft.inlineEvidence.compactMap { raw in
                guard let url = raw.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return EvidenceCandidate(
                    url: url,
                    title: "",
                    quote: raw.quote,
                    claim: raw.claim,
                    stance: raw.stance,
                    publishedAt: raw.publishedAt,
                    fetchedAt: input.now
                )
            }
        }

        let evidence = buildEvidence(
            candidates: effectiveCandidates,
            documents: input.documents,
            allowed: allowed
        )
        let (mergedEvidence, idRemap) = mergeSameURL(evidence)
        let groupedEvidence = assignSyndicationGroups(mergedEvidence, documents: input.documents)
        let independentPublishers = independentPublisherSet(groupedEvidence)

        /// Everything each cited page said, before `mergeSameURL` folded the
        /// page down to one row. The title-figure check needs this: a figure can
        /// legitimately live in a quote that is no longer its own evidence row.
        var quotesByCanonicalURL: [String: [String]] = [:]
        for item in evidence {
            quotesByCanonicalURL[item.canonicalURL, default: []].append(item.quote)
        }

        var limitations: [String] = []
        if !input.draft.limitations.isEmpty {
            limitations.append(input.draft.limitations)
        }

        let claims = buildClaims(
            draftClaims: input.draft.claims,
            plannedClaims: input.plannedClaims,
            candidates: effectiveCandidates.filter { allowed.contains(ContentIdentity.canonicalURL($0.url)) },
            evidence: groupedEvidence,
            idRemap: idRemap,
            language: input.language
        )

        var timeline = input.draft.timeline.map { node -> TimelineNode in
            let normalizedIDs = EvidenceIdentity.normalizedIDs(node.evidenceIDs)
            var mapped = normalizedIDs.compactMap { id in idRemap[id] ?? id }
            mapped = Array(Set(mapped)).sorted { lhs, rhs in
                evidenceOrder(lhs) < evidenceOrder(rhs)
            }
            mapped = mapped.filter { id in groupedEvidence.contains(where: { $0.id == id }) }

            var sortDate = node.sortDate ?? TimelineDateParser.parse(node.date, now: input.now)?.date
            if let date = sortDate {
                let earliest = TimelineDateParser.defaultCalendar.date(
                    from: DateComponents(year: 1990, month: 1, day: 1)
                ) ?? .distantPast
                let latest = input.now.addingTimeInterval(86_400)
                if date < earliest || date > latest {
                    sortDate = nil
                }
            }

            var confidence = node.confidence
            if mapped.isEmpty {
                // The node stays visible, but no UI may present it as sourced.
                confidence = .low
            } else if sortDate == nil {
                confidence = lowered(confidence)
            }
            if !mapped.isEmpty,
               mapped.contains(where: { id in
                   groupedEvidence.first(where: { $0.id == id })?.quoteVerified == false
               }) {
                confidence = lowered(confidence)
            }

            return TimelineNode(
                date: node.date,
                title: node.title,
                detail: node.detail,
                sortDate: sortDate,
                precision: sortDate == nil ? .unknown : node.precision,
                evidenceIDs: mapped,
                confidence: confidence
            )
        }

        let originalTimelineCount = input.draft.timeline.count
        timeline = mergeTimeline(timeline)
        timeline.sort { lhs, rhs in
            switch (lhs.sortDate, rhs.sortDate) {
            case let (left?, right?): return left < right
            case (nil, _?): return false
            case (_?, nil): return true
            case (nil, nil): return false
            }
        }

        let citedTimelineCount = timeline.filter { !$0.evidenceIDs.isEmpty }.count
        let unverifiedTimelineCount = timeline.count - citedTimelineCount
        var unresolvedCitationCount = 0
        for node in input.draft.timeline {
            for rawID in Set(EvidenceIdentity.normalizedIDs(node.evidenceIDs)) {
                let mappedID = idRemap[rawID] ?? rawID
                if !groupedEvidence.contains(where: { $0.id == mappedID }) {
                    unresolvedCitationCount += 1
                }
            }
        }
        NSLog(
            "[ReportValidator] timelineDraft=%ld kept=%ld cited=%ld unresolvedIDs=%ld evidence=%ld",
            originalTimelineCount,
            timeline.count,
            citedTimelineCount,
            unresolvedCitationCount,
            groupedEvidence.count
        )

        if input.truncated {
            limitations.append(L10n.string("research.limitation.truncated", language: input.language))
        }

        let notOnline = input.searchStatus != .succeeded || groupedEvidence.isEmpty || input.pagesRead == 0
        if notOnline {
            limitations.append(L10n.string("research.limitation.notOnline", language: input.language))
        }
        if groupedEvidence.isEmpty {
            limitations.append(L10n.string("research.limitation.noEvidence", language: input.language))
        }

        if (originalTimelineCount > 0 || !groupedEvidence.isEmpty) && citedTimelineCount < 3 {
            limitations.append(L10n.string("research.limitation.noTimeline", language: input.language))
        }

        if unverifiedTimelineCount > 0 {
            limitations.append(
                L10n.string(
                    "research.limitation.unverifiedTimeline",
                    language: input.language,
                    unverifiedTimelineCount
                )
            )
        }

        // A quantitative title is the most useful line on the popup's first
        // screen and the easiest one to fabricate. The check warns only: the
        // node keeps its citations so the reader can see the sources for
        // themselves and decide.
        let unsupportedFigureCount = TimelineTitleFigures.unsupportedTitles(
            in: BurstResearch(timeline: timeline, evidence: groupedEvidence),
            extraQuotesByCanonicalURL: quotesByCanonicalURL
        ).count
        if unsupportedFigureCount > 0 {
            limitations.append(
                L10n.string(
                    "research.limitation.unverifiedFigures",
                    language: input.language
                )
            )
        }

        if !groupedEvidence.isEmpty,
           groupedEvidence.allSatisfy({ $0.tier.rawValue >= 3 }) {
            limitations.append(L10n.string("research.limitation.lowTier", language: input.language))
        }

        var verification = computeVerification(
            evidence: groupedEvidence,
            claims: claims,
            independentPublisherSet: independentPublishers,
            notOnline: notOnline || input.pagesRead == 0
        )
        verification.conflicts = uniqueNonEmpty(input.draft.conflicts)
        verification.missing = uniqueNonEmpty(input.draft.missing)

        var report = BurstResearch(
            summary: input.draft.summary,
            overview: input.draft.overview,
            timeline: timeline,
            sources: unique(groupedEvidence.map(\.url)),
            needsRefetch: false,
            refetchURLs: [],
            searchStatus: input.searchStatus,
            evidence: groupedEvidence,
            verification: verification,
            limitations: uniqueNonEmpty(limitations).joined(separator: "\n"),
            generatedAt: input.now,
            promptVersion: ResearchPrompts.version,
            depth: input.depth,
            method: input.method,
            // Commentary passes its own gates, all deterministic. It never
            // touches the verdict or the source count: it answers "what do
            // people think", not "what happened".
            commentary: ResearchCommentaryValidator.accepted(
                input.draft.commentary,
                // A snippet is not a page. Gate 1 asks whether the speaker
                // appears in the source body, and a short snippet cannot answer
                // that, so only fetched pages may vouch for an attribution.
                documents: input.documents.filter { $0.value.isFullText },
                language: input.language
            )
        )

        if verification.verdict == .unverified,
           input.draft.summary.isEmpty,
           input.draft.overview.isEmpty,
           citedTimelineCount == 0 {
            report.limitations = uniqueNonEmpty([
                report.limitations,
                L10n.string("research.limitation.insufficient", language: input.language),
            ]).joined(separator: "\n")
        }

        // Reader-facing prose must never expose the pipeline's own vocabulary,
        // even when an older prompt or a provider rewrite produced it.
        let readerFindings = ReaderFacingText.findings(in: report)
        if !readerFindings.isEmpty {
            NSLog(
                "[ReportValidator] hiding %ld reader-facing field(s) with internal vocabulary: %@",
                readerFindings.count,
                readerFindings.map(\.description).joined(separator: "; ")
            )
            report = ReaderFacingText.enforce(report)
        }
        return report
    }

    // MARK: - Evidence

    private static func buildEvidence(
        candidates: [EvidenceCandidate],
        documents: [String: ResearchDocument],
        allowed: Set<String>
    ) -> [EvidenceItem] {
        var items: [EvidenceItem] = []

        for candidate in EvidenceIdentity.ordered(candidates, allowedURLs: allowed) {
            let canonical = ContentIdentity.canonicalURL(candidate.url)
            let document = documents[canonical]
            let info = SourceTierCatalog.info(for: candidate.url)
            let title = [document?.title, candidate.title]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? info.domain
            let quoteVerified = document.map {
                QuoteVerifier.verified(quote: candidate.quote, in: $0.text)
            } ?? false

            items.append(
                EvidenceItem(
                    id: "E\(items.count + 1)",
                    url: candidate.url,
                    canonicalURL: canonical,
                    domain: info.domain,
                    title: title,
                    publishedAt: candidate.publishedAt ?? document?.publishedAt,
                    quote: String(candidate.quote.prefix(300)),
                    quoteVerified: quoteVerified,
                    stance: candidate.stance,
                    tier: info.tier,
                    syndicationGroup: nil,
                    fetchedAt: candidate.fetchedAt,
                    angle: candidate.angle
                )
            )
        }
        return items
    }

    /// One evidence row per page: later quotes from the same URL are folded in
    /// and their IDs remapped, so claims and timeline references stay valid.
    private static func mergeSameURL(_ evidence: [EvidenceItem]) -> ([EvidenceItem], [String: String]) {
        var output: [EvidenceItem] = []
        var indexByURL: [String: Int] = [:]
        var remap: [String: String] = [:]

        for item in evidence {
            guard let existingIndex = indexByURL[item.canonicalURL] else {
                indexByURL[item.canonicalURL] = output.count
                remap[item.id] = item.id
                output.append(item)
                continue
            }

            var existing = output[existingIndex]
            remap[item.id] = existing.id
            // A verified quote is more valuable than an unverified one; a clear
            // stance is more valuable than "unclear". Never invent a stance.
            if !existing.quoteVerified, item.quoteVerified {
                existing = EvidenceItem(
                    id: existing.id,
                    url: existing.url,
                    canonicalURL: existing.canonicalURL,
                    domain: existing.domain,
                    title: existing.title,
                    publishedAt: existing.publishedAt ?? item.publishedAt,
                    quote: item.quote,
                    quoteVerified: true,
                    stance: mergedStance(existing.stance, item.stance),
                    tier: existing.tier,
                    syndicationGroup: nil,
                    fetchedAt: existing.fetchedAt
                )
            } else if existing.stance == .unclear, item.stance != .unclear {
                existing = EvidenceItem(
                    id: existing.id,
                    url: existing.url,
                    canonicalURL: existing.canonicalURL,
                    domain: existing.domain,
                    title: existing.title,
                    publishedAt: existing.publishedAt ?? item.publishedAt,
                    quote: existing.quote,
                    quoteVerified: existing.quoteVerified,
                    stance: mergedStance(existing.stance, item.stance),
                    tier: existing.tier,
                    syndicationGroup: nil,
                    fetchedAt: existing.fetchedAt
                )
            }
            output[existingIndex] = existing
        }
        return (output, remap)
    }

    private static func mergedStance(_ lhs: EvidenceStance, _ rhs: EvidenceStance) -> EvidenceStance {
        if lhs == .unclear { return rhs }
        if rhs == .unclear { return lhs }
        if lhs == rhs { return lhs }
        return .unclear
    }

    /// Two evidence items are one syndicated story in either of two ways.
    ///
    /// 1. **One publisher, one path.** `bbc.com/news/articles/cm15ekqvlezeo` and
    ///    `bbc.co.uk/news/articles/cm15ekqvlezeo` are the same article served by
    ///    the same newsroom on two domains. This is a string comparison, not a
    ///    guess, so it needs no page text — which matters because both real
    ///    duplicates found on this machine were snippet-only.
    /// 2. **Different publishers, same story.** The original rule: equal
    ///    normalized titles plus ≥0.9 body similarity. Kept because two
    ///    newsrooms running one wire story is the case this feature exists for.
    ///
    /// The body comparison now requires both sides to be **full text**. A
    /// snippet is a sentence or two, and one shared sentence is enough to make
    /// two independently written articles look 90% identical; the same
    /// reasoning already governs commentary attribution, which refuses to judge
    /// a speaker from a snippet.
    ///
    /// Removing the title gate was considered and rejected: the two confirmed
    /// duplicates both had *equal* titles and were still unmerged, so the gate
    /// was never what blocked them — the snippet body was. Dropping it would
    /// have merged different articles that merely quote the same wire copy
    /// (nine such pairs exist in this machine's reports) without fixing either
    /// defect.
    private static func assignSyndicationGroups(
        _ evidence: [EvidenceItem],
        documents: [String: ResearchDocument]
    ) -> [EvidenceItem] {
        var output = evidence
        var groupByIndex: [Int: String] = [:]
        var nextGroup = 1

        for i in output.indices {
            guard groupByIndex[i] == nil else { continue }
            let left = output[i]
            let leftTitle = TopicFingerprint.normalized(left.title)
            let leftPublisher = publisherKey(for: left)
            let leftPath = storyPath(left.url)

            for j in output.indices where j > i {
                guard groupByIndex[j] == nil else { continue }
                let right = output[j]
                // Same registrable domain is already folded by `mergeSameURL`.
                guard right.domain != left.domain else { continue }

                let sameStoryByPath = !leftPath.isEmpty
                    && leftPublisher == publisherKey(for: right)
                    && leftPath == storyPath(right.url)

                let sameStoryByBody: Bool = {
                    guard !leftTitle.isEmpty,
                          TopicFingerprint.normalized(right.title) == leftTitle,
                          let leftDoc = documents[left.canonicalURL],
                          let rightDoc = documents[right.canonicalURL],
                          leftDoc.isFullText,
                          rightDoc.isFullText
                    else { return false }
                    return textSimilarity(leftDoc.text, rightDoc.text) >= 0.9
                }()

                guard sameStoryByPath || sameStoryByBody else { continue }
                let group = "SYN-\(nextGroup)"
                if groupByIndex[i] == nil {
                    groupByIndex[i] = group
                    nextGroup += 1
                }
                groupByIndex[j] = groupByIndex[i]
            }
        }

        for index in groupByIndex.keys {
            let item = output[index]
            output[index] = EvidenceItem(
                id: item.id,
                url: item.url,
                canonicalURL: item.canonicalURL,
                domain: item.domain,
                title: item.title,
                publishedAt: item.publishedAt,
                quote: item.quote,
                quoteVerified: item.quoteVerified,
                stance: item.stance,
                tier: item.tier,
                syndicationGroup: groupByIndex[index],
                fetchedAt: item.fetchedAt
            )
        }
        return output
    }

    /// The identifier a URL carries for one story, when it has one.
    ///
    /// Only used between two domains of the *same* publisher, which is what
    /// makes it safe: a shared identifier is a coincidence across newsrooms and
    /// a fact within one. Even so, it is deliberately narrow — the **last path
    /// component**, not the whole path, and it must be at least 12 characters.
    ///
    /// The first version of this compared the whole path and would have merged
    /// every article on a query-driven site: `bbc.com/news/article.html?id=A`
    /// and `bbc.co.uk/news/article.html?id=B` share the path but are different
    /// stories, and the query is dropped on purpose (publisher-specific
    /// parameters such as `?syn-25a6b1a6=1` would otherwise make the same page
    /// compare unequal). Requiring a long final component — a slug or an id —
    /// rejects container paths like `/news/articles` while still catching
    /// `/news/articles/cm15ekqvlezeo`.
    ///
    /// Returning an empty string means "no opinion", never "matches".
    static func storyPath(_ rawURL: String) -> String {
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return "" }
        let last = url.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .last
            .map(String.init) ?? ""
        // Strip the extension so `article.html` and `article` agree, then demand
        // a slug-length identifier.
        let identifier = (last as NSString).deletingPathExtension
        guard identifier.count >= 12 else { return "" }
        // A bare word is a container page, not a story id.
        guard identifier.contains(where: { $0.isNumber }) || identifier.count >= 20 else {
            return ""
        }
        return identifier.lowercased()
    }

    private static func textSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let left = trigrams(String(lhs.prefix(3_000)))
        let right = trigrams(String(rhs.prefix(3_000)))
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let intersection = left.intersection(right).count
        let union = left.union(right).count
        guard union > 0 else { return 0 }
        return Double(intersection) / Double(union)
    }

    private static func trigrams(_ text: String) -> Set<String> {
        let normalized = QuoteVerifier.normalize(text)
        let characters = Array(normalized)
        guard characters.count >= 3 else {
            return characters.isEmpty ? [] : [String(characters)]
        }
        var output: Set<String> = []
        for index in 0..<(characters.count - 2) {
            output.insert(String(characters[index...index + 2]))
        }
        return output
    }

    /// The key one evidence item counts under when independence is measured.
    ///
    /// It is the **publisher**, not the registrable domain: `bbc.com` and
    /// `bbc.co.uk` are one newsroom, and counting them as two let a single
    /// outlet supply the second independent supporter a `confirmed` verdict
    /// requires. Items with no domain fall back to their canonical URL, which is
    /// what the domain-based counting did — such an item is its own publisher.
    ///
    /// Every counting function below goes through this one accessor. They used
    /// to each read `item.domain` directly, and a change applied to some of
    /// them but not all would leave two functions comparing sets in different
    /// key spaces: `tier12Independent` would silently drop to zero and demote
    /// every confirmed report to strength 1 without failing a single test.
    private static func publisherKey(for item: EvidenceItem) -> String {
        guard !item.domain.isEmpty else { return item.canonicalURL }
        return PublisherCatalog.publisher(for: item.domain)
    }

    private static func independentPublisherSet(_ evidence: [EvidenceItem]) -> Set<String> {
        var representatives: [String: String] = [:]
        var ungrouped: Set<String> = []
        for item in evidence {
            // Both branches must key on the publisher. Updating only the
            // grouped branch would let one publisher appear twice — once as a
            // syndication representative and once as an ungrouped item — which
            // is worse than the plain domain count it replaced.
            let key = publisherKey(for: item)
            if let group = item.syndicationGroup {
                if representatives[group] == nil { representatives[group] = key }
            } else {
                ungrouped.insert(key)
            }
        }
        return ungrouped.union(representatives.values)
    }

    // MARK: - Claims

    private static func buildClaims(
        draftClaims: [ClaimCheck],
        plannedClaims: [String],
        candidates: [EvidenceCandidate],
        evidence: [EvidenceItem],
        idRemap: [String: String],
        language: AppLanguage
    ) -> [ClaimCheck] {
        // A claim without evidence is not a conclusion. Keeping planned claims
        // here is what produced "5 claims · 0 evidence" reports; the UI must
        // show an evidence gap instead of a fake checklist.
        guard !evidence.isEmpty else { return [] }

        var claims: [ClaimCheck]

        if !draftClaims.isEmpty {
            claims = draftClaims
        } else {
            let planned = plannedClaims
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let source = planned.isEmpty
                ? candidates.map(\.claim).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                : planned
            claims = unique(source.filter { !$0.isEmpty }).prefix(5).map {
                ClaimCheck(claim: $0, status: nil, evidenceIDs: [], note: "")
            }
        }

        return claims.map { claim in
            let normalizedIDs = EvidenceIdentity.normalizedIDs(claim.evidenceIDs)
            var ids = normalizedIDs.compactMap { id in idRemap[id] ?? id }
            ids = unique(ids).filter { id in evidence.contains(where: { $0.id == id }) }

            // Only the evidence cited by *this* claim counts, and only quotes
            // that were found verbatim in the fetched page. A claim backed only
            // by tier-3/4 sources can no longer borrow another claim's tier-1
            // domain, and a hallucinated quote cannot support anything.
            let claimEvidence = evidence.filter { ids.contains($0.id) && $0.quoteVerified }
            let supportPublishers = independentPublishers(for: claimEvidence, stance: .supports)
            let refutePublishers = independentPublishers(for: claimEvidence, stance: .refutes)
            let tier12Support = tier12Publishers(claimEvidence, stance: .supports)
            let tier12Refute = tier12Publishers(claimEvidence, stance: .refutes)

            let status: EvidenceStance?
            if ids.isEmpty || claimEvidence.isEmpty {
                status = nil
            } else if tier12Refute.count >= 2, tier12Support.isEmpty, supportPublishers.isEmpty {
                status = .refutes
            } else if tier12Support.count >= 1, tier12Refute.isEmpty, supportPublishers.count >= 2 {
                status = .supports
            } else if !supportPublishers.isEmpty, !refutePublishers.isEmpty {
                status = .unclear
            } else if supportPublishers.isEmpty, refutePublishers.isEmpty {
                status = nil
            } else {
                status = .unclear
            }

            var note = claim.note
            if let aiStatus = claim.status, let status, aiStatus != status, note.isEmpty {
                note = L10n.string("research.limitation.claimAdjusted", language: language)
            }

            return ClaimCheck(claim: claim.claim, status: status, evidenceIDs: ids, note: note)
        }
    }

    private static func independentPublishers(
        for evidence: [EvidenceItem],
        stance: EvidenceStance
    ) -> Set<String> {
        var output: Set<String> = []
        var groupsSeen: Set<String> = []
        for item in evidence where item.stance == stance {
            if let group = item.syndicationGroup {
                guard !groupsSeen.contains(group) else { continue }
                groupsSeen.insert(group)
            }
            output.insert(publisherKey(for: item))
        }
        return output
    }

    private static func tier12Publishers(
        _ evidence: [EvidenceItem],
        stance: EvidenceStance
    ) -> Set<String> {
        var output: Set<String> = []
        var groupsSeen: Set<String> = []
        for item in evidence where item.stance == stance && item.tier.rawValue <= 2 {
            if let group = item.syndicationGroup {
                guard !groupsSeen.contains(group) else { continue }
                groupsSeen.insert(group)
            }
            output.insert(publisherKey(for: item))
        }
        return output
    }

    // MARK: - Verification

    private static func computeVerification(
        evidence: [EvidenceItem],
        claims: [ClaimCheck],
        independentPublisherSet: Set<String>,
        notOnline: Bool
    ) -> VerificationReport {
        var verification = VerificationReport()
        verification.claims = claims
        verification.independentSources = independentPublisherSet.count

        // Only verified evidence actually cited by a claim may shape the
        // verdict; uncited tier-1 pages must not upgrade an unrelated claim.
        let citedIDs = Set(claims.flatMap(\.evidenceIDs))
        let citedEvidence = evidence.filter { citedIDs.contains($0.id) && $0.quoteVerified }

        let supportPublishers = independentPublishers(for: citedEvidence, stance: .supports)
        let refutePublishers = independentPublishers(for: citedEvidence, stance: .refutes)
        let tier12Support = tier12Publishers(citedEvidence, stance: .supports)
        let tier12Refute = tier12Publishers(citedEvidence, stance: .refutes)
        let otherSupport = supportPublishers.subtracting(tier12Support)

        let keyClaims = claims
        let allSupported = !keyClaims.isEmpty && keyClaims.allSatisfy { $0.status == .supports }
        let allRefuted = !keyClaims.isEmpty && keyClaims.allSatisfy { $0.status == .refutes }

        if notOnline || evidence.isEmpty {
            verification.verdict = .unverified
        } else if allSupported, tier12Support.count >= 2, tier12Refute.isEmpty {
            verification.verdict = .confirmed
        } else if allSupported,
                  tier12Support.count >= 1,
                  !otherSupport.isEmpty,
                  tier12Refute.isEmpty {
            verification.verdict = .mostlyConfirmed
        } else if !tier12Support.isEmpty, !tier12Refute.isEmpty {
            verification.verdict = .mixed
        } else if tier12Refute.count >= 2,
                  tier12Support.isEmpty,
                  allRefuted || keyClaims.isEmpty {
            verification.verdict = .refuted
        } else {
            verification.verdict = .unverified
        }

        // Counted in the same key space as `independentPublisherSet` (the
        // parameter this function was handed, which already holds publisher
        // keys). This loop compares against the set's own keys, so the predicate
        // must use `publisherKey` too: reading `item.domain` here would leave
        // unmapped domains matching and mapped ones silently missing, so the
        // count comes out low (mutation test: 3 → 2 on a report whose two
        // supporters are reuters and bbc) and only becomes 0 when every
        // tier-1/2 supporter is a mapped publisher. A low count demotes
        // strength, and this particular slip *is* covered by
        // `testStrengthIsCountedInPublisherKeySpace`.
        //
        // The uncovered one is `independentPublishers(for:stance:)`: reverting
        // it left all 28 tests green while promoting a one-newsroom report from
        // `unverified` to `mostlyConfirmed`. That assertion lives in
        // `testSamePublisherDifferentStoriesAreNotMerged`.
        let tier12Independent = independentPublisherSet.filter { key in
            citedEvidence.contains { item in
                publisherKey(for: item) == key && item.tier.rawValue <= 2
            }
        }.count
        let hasPrimary = citedEvidence.contains { $0.tier == .primary }

        switch verification.verdict {
        case .confirmed, .mostlyConfirmed:
            // Strength 4 requires a primary source plus at least three
            // independent tier-1/2 domains; three tier-2 outlets alone cap at 3.
            if hasPrimary, tier12Independent >= 3 { verification.strength = 4 }
            else if tier12Independent >= 2 { verification.strength = 3 }
            else if tier12Independent >= 1 { verification.strength = 2 }
            else { verification.strength = 1 }
        case .mixed, .refuted:
            verification.strength = tier12Independent >= 2 ? 2 : (tier12Independent >= 1 ? 1 : 0)
        case .unverified:
            // Offline or unsupported runs never claim more than "unverified".
            verification.strength = 0
        }
        return verification
    }

    // MARK: - Timeline helpers

    private static func mergeTimeline(_ nodes: [TimelineNode]) -> [TimelineNode] {
        var output: [TimelineNode] = []
        var indexByKey: [String: Int] = [:]
        for node in nodes {
            let title = TopicFingerprint.normalized(node.title)
            let key = (node.sortDate.map { TimelineDateParser.dayKey($0) } ?? "undated") + "\n" + title
            guard let index = indexByKey[key] else {
                indexByKey[key] = output.count
                output.append(node)
                continue
            }

            let existing = output[index]
            if existing.evidenceIDs.isEmpty, !node.evidenceIDs.isEmpty {
                // A duplicate without evidence must never hide the sourced one.
                output[index] = node
            } else if !existing.evidenceIDs.isEmpty, !node.evidenceIDs.isEmpty {
                let mergedIDs = Array(Set(existing.evidenceIDs + node.evidenceIDs)).sorted {
                    evidenceOrder($0) < evidenceOrder($1)
                }
                output[index] = TimelineNode(
                    date: existing.date,
                    title: existing.title,
                    detail: existing.detail,
                    sortDate: existing.sortDate ?? node.sortDate,
                    precision: existing.sortDate == nil ? node.precision : existing.precision,
                    evidenceIDs: mergedIDs,
                    confidence: higherConfidence(existing.confidence, node.confidence)
                )
            }
        }
        return output
    }

    private static func higherConfidence(_ lhs: Confidence, _ rhs: Confidence) -> Confidence {
        func rank(_ value: Confidence) -> Int {
            switch value {
            case .high: return 3
            case .medium: return 2
            case .low: return 1
            }
        }
        return rank(lhs) >= rank(rhs) ? lhs : rhs
    }

    private static func evidenceOrder(_ id: String) -> Int {
        guard id.hasPrefix("E"), let number = Int(id.dropFirst()) else { return Int.max }
        return number
    }

    private static func lowered(_ confidence: Confidence) -> Confidence {
        switch confidence {
        case .high: return .medium
        case .medium: return .low
        case .low: return .low
        }
    }

    // MARK: - Generic

    private static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen: Set<T> = []
        return values.filter { seen.insert($0).inserted }
    }

    private static func uniqueNonEmpty(_ values: [String]) -> [String] {
        unique(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }
}
