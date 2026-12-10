import Foundation

/// Local-only search index. It stores short snippets, never raw fetched page
/// text. The file is rebuildable from the authoritative stores.
actor WorkspaceSearchIndex {
    static let shared = WorkspaceSearchIndex()
    static let snippetLimit = 400

    private struct Snapshot: Codable {
        var version = 1
        var updatedAt: Date
        var documents: [WorkspaceSearchDocument]

        enum CodingKeys: String, CodingKey {
            case version, updatedAt, documents
        }
    }

    private let fileURL: URL
    private var documents: [String: WorkspaceSearchDocument] = [:]
    private var loaded = false
    /// Bumped by `beginRebuild` and `reset`. A rebuild started before a clear
    /// cannot publish its stale snapshot.
    private var generation = 0
    /// Semantic digest of the authoritative input that produced `documents`.
    /// In-memory only: a snapshot loaded from disk is never trusted as proof
    /// that its source records are current, so the first reload of a session
    /// always rebuilds once. Afterwards an unchanged digest skips both the
    /// rebuild and the index write.
    private var committedSourceDigest: String?
    /// Diagnostic/test counter: number of snapshots actually published.
    private(set) var rebuildCount = 0

    init(fileURL: URL = ResearchPaths.workspaceSearchIndexFile) {
        self.fileURL = fileURL
    }

    func beginRebuild() -> Int {
        generation += 1
        return generation
    }

    /// Whether the authoritative input changed since the last published
    /// snapshot in this session. A digest loaded from disk intentionally does
    /// not count: the record file layer cannot prove an old snapshot still
    /// matches the records it was built from.
    func needsRebuild(sourceDigest: String) -> Bool {
        loadIfNeeded()
        return committedSourceDigest != sourceDigest
    }

    func rebuild(
        subjects: [WorkspaceSubject],
        records: [ResearchRecord],
        events: [NewsEvent],
        answers: [AISearchArchiveEntry],
        now: Date,
        sourceDigest: String,
        generation expected: Int
    ) async -> Bool {
        var docs: [String: WorkspaceSearchDocument] = [:]

        func insert(_ doc: WorkspaceSearchDocument) {
            docs[doc.id] = doc
        }

        let subjectByRecord: [String: String] = Dictionary(
            subjects.flatMap { subject in
                subject.researchRecordIDs.map { ($0, subject.id) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let subjectByEvent: [String: String] = Dictionary(
            subjects.flatMap { subject in
                subject.eventIDs.map { ($0, subject.id) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        for subject in subjects {
            let aliasText = subject.normalizedAliases.joined(separator: " · ")
            insert(
                WorkspaceSearchDocument(
                    id: "subject:\(subject.id)",
                    subjectID: subject.id,
                    kind: .subject,
                    title: subject.title,
                    body: Self.snippet(aliasText),
                    url: nil,
                    updatedAt: subject.lastActivityAt,
                    aliases: aliasText
                )
            )
        }

        for record in records {
            guard let report = record.report else { continue }
            let subjectID = subjectByRecord[record.id]
            let body = [
                // Keep the source article discoverable from the same local
                // query as its report. The news result remains a separate,
                // higher-priority hit in the reader search surface.
                record.seed.title,
                record.aliases.joined(separator: " · "),
                report.summary,
                report.overview,
                report.limitations,
            ]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            insert(
                WorkspaceSearchDocument(
                    id: "report:\(record.id)",
                    subjectID: subjectID,
                    kind: .report,
                    title: record.topic,
                    body: Self.snippet(body),
                    url: record.seed.url,
                    updatedAt: report.generatedAt ?? record.updatedAt,
                    publishedAt: report.generatedAt
                )
            )

            for item in report.evidence {
                let id = "evidence:" + ContentIdentity.digest(
                    "research\n\(item.canonicalURL)\n\(QuoteVerifier.normalize(item.quote))"
                )
                insert(
                    WorkspaceSearchDocument(
                        id: id,
                        subjectID: subjectID,
                        kind: .evidence,
                        title: item.title.isEmpty ? item.domain : item.title,
                        body: Self.snippet(item.quote),
                        url: item.url,
                        updatedAt: item.publishedAt ?? item.fetchedAt,
                        publishedAt: item.publishedAt
                    )
                )
            }
        }

        for event in events {
            guard let subjectID = subjectByEvent[event.id] else { continue }
            for item in event.evidence {
                let canonical = ContentIdentity.canonicalURL(item.url)
                let id = "evidence:" + ContentIdentity.digest(
                    "event\n\(canonical)\n\(QuoteVerifier.normalize(item.excerpt))"
                )
                insert(
                    WorkspaceSearchDocument(
                        id: id,
                        subjectID: subjectID,
                        kind: .evidence,
                        title: item.title.isEmpty ? item.sourceName : item.title,
                        body: Self.snippet(item.excerpt),
                        url: item.url,
                        updatedAt: item.publishedAt ?? item.fetchedAt,
                        publishedAt: item.publishedAt
                    )
                )
            }
        }

        for entry in answers {
            // Selection lookups can quote a private page. They stay out of the
            // persistent local index; explicit reader searches already store
            // only the answer text in the archive.
            guard entry.origin == .readerSearch else { continue }
            let body = ([entry.answer.oneLine]
                + entry.answer.blocks.map { block in
                    [block.heading, block.body].compactMap { $0 }.joined(separator: " ")
                }
                + entry.answer.sources.map(\.title))
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            insert(
                WorkspaceSearchDocument(
                    id: "answer:\(entry.id.uuidString)",
                    subjectID: nil,
                    kind: .answer,
                    title: entry.query,
                    body: Self.snippet(body),
                    url: entry.pageURL,
                    updatedAt: entry.createdAt,
                    publishedAt: entry.createdAt
                )
            )
        }

        guard expected == generation else { return false }
        documents = docs
        committedSourceDigest = sourceDigest
        loaded = true
        rebuildCount += 1
        persist(now: now)
        return true
    }

    func upsert(_ newDocuments: [WorkspaceSearchDocument]) async {
        loadIfNeeded()
        for document in newDocuments {
            documents[document.id] = document
        }
        // The caller changed documents outside a full rebuild, so the digest
        // no longer describes this snapshot.
        committedSourceDigest = nil
        persist(now: Date())
    }

    func remove(subjectID: String) async {
        loadIfNeeded()
        documents = documents.filter { $0.value.subjectID != subjectID }
        committedSourceDigest = nil
        persist(now: Date())
    }

    func reset() async {
        generation += 1
        documents.removeAll()
        committedSourceDigest = nil
        loaded = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    func search(
        text: String,
        scopes: WorkspaceSearchScope,
        limit: Int
    ) async -> WorkspaceSearchResponse {
        loadIfNeeded()
        let query = QuickSearchText.makeQuery(text)
        guard !query.isEmpty else {
            return WorkspaceSearchResponse(results: [], isLocalOnly: true, truncated: false)
        }

        var primary: [ScoredDocument] = []
        var partial: [ScoredDocument] = []
        for document in documents.values {
            guard scopes.contains(Self.scope(for: document.kind)) else { continue }
            guard let match = QuickSearchRanker.match(
                query: query,
                title: document.title,
                aliases: (document.aliases ?? "")
                    .components(separatedBy: "·")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty },
                body: document.body,
                url: document.url
            ) else { continue }
            let scored = ScoredDocument(document: document, match: match)
            if match.quality.isPartial {
                partial.append(scored)
            } else {
                primary.append(scored)
            }
        }

        primary.sort(by: Self.sort)
        partial.sort(by: Self.sort)

        let capped = max(0, limit)
        let visiblePrimary = Array(primary.prefix(capped))
        let visiblePartial = Array(partial.prefix(capped))
        return WorkspaceSearchResponse(
            results: visiblePrimary.compactMap { Self.result(from: $0) },
            isLocalOnly: true,
            truncated: primary.count > capped,
            partialResults: visiblePartial.compactMap { Self.result(from: $0) },
            metadata: Self.metadata(for: visiblePrimary + visiblePartial)
        )
    }

    // MARK: - Persistence

    private struct ScoredDocument {
        let document: WorkspaceSearchDocument
        let match: QuickSearchMatch
    }

    private static func sort(_ lhs: ScoredDocument, _ rhs: ScoredDocument) -> Bool {
        if lhs.match.quality != rhs.match.quality {
            return lhs.match.quality > rhs.match.quality
        }
        if lhs.match.score != rhs.match.score {
            return lhs.match.score > rhs.match.score
        }
        if lhs.document.updatedAt != rhs.document.updatedAt {
            return lhs.document.updatedAt > rhs.document.updatedAt
        }
        return lhs.document.id < rhs.document.id
    }

    private static func metadata(
        for scored: [ScoredDocument]
    ) -> [String: WorkspaceSearchResultMetadata] {
        var output: [String: WorkspaceSearchResultMetadata] = [:]
        for item in scored {
            guard let result = result(from: item) else { continue }
            let url = item.document.url ?? ""
            let sourceName = url.isEmpty
                ? nil
                : SourceTierCatalog.registrableDomain(URL(string: url)?.host ?? "")
            output[result.id] = WorkspaceSearchResultMetadata(
                resultID: result.id,
                snippet: item.match.snippet,
                sourceName: sourceName?.isEmpty == false ? sourceName : nil,
                publishedAt: item.document.publishedAt,
                isRead: nil,
                quality: item.match.quality,
                identityKey: url.isEmpty ? nil : ContentIdentity.canonicalURL(url)
            )
        }
        return output
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1 else {
            return
        }
        documents = Dictionary(
            uniqueKeysWithValues: snapshot.documents.map { ($0.id, $0) }
        )
    }

    private func persist(now: Date) {
        let snapshot = Snapshot(
            version: 1,
            updatedAt: now,
            documents: documents.values.sorted { $0.id < $1.id }
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? PrivateFile.write(data, to: fileURL, durable: true)
    }

    private static func snippet(_ value: String) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(snippetLimit))
    }

    private static func scope(for kind: WorkspaceSearchDocumentKind) -> WorkspaceSearchScope {
        switch kind {
        case .subject: return .subjects
        case .report: return .reports
        case .evidence: return .evidence
        case .answer: return .answers
        }
    }

    private static func result(from scored: ScoredDocument) -> WorkspaceSearchResult? {
        let document = scored.document
        let snippet = scored.match.snippet.isEmpty ? document.body : scored.match.snippet
        switch document.kind {
        case .subject:
            return .subject(
                id: document.subjectID ?? document.id,
                title: document.title,
                snippet: snippet,
                isFollowed: false
            )
        case .report:
            return .report(
                recordID: String(document.id.dropFirst("report:".count)),
                subjectID: document.subjectID ?? "",
                title: document.title,
                snippet: snippet,
                generatedAt: document.updatedAt
            )
        case .evidence:
            return .evidence(
                id: document.id,
                subjectID: document.subjectID ?? "",
                title: document.title,
                snippet: snippet,
                url: document.url ?? ""
            )
        case .answer:
            return .answer(
                id: document.id,
                query: document.title,
                snippet: snippet,
                createdAt: document.updatedAt
            )
        }
    }
}
