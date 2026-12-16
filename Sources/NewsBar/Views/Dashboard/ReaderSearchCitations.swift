import Foundation

/// One verified quote paired with the exact source it came from.
///
/// `id` is stable for one point, one source index, and one quote, so duplicate
/// pairs inside a point collapse while the same quote repeated by two points
/// stays attached to both points.
struct ReaderSearchCitation: Identifiable, Equatable, Sendable {
    let id: String
    let pointID: Int
    let quote: String
    let sourceIndex: Int
    let sourceTitle: String
    let sourceURL: URL?
    let sourcePublishedAt: Date?
}

/// The validated citations of one summary card.
///
/// Only actual point/source/quote triples count. Uncited pages never increase
/// `sourceCount`, evidence indices are matched by `AISearchSource.index` rather
/// than array position, and a failed navigation policy check keeps the quote
/// readable while dropping only the tap target.
struct ReaderSearchCitations: Equatable, Sendable {
    let entries: [ReaderSearchCitation]
    let sourceCount: Int

    static let empty = ReaderSearchCitations(entries: [], sourceCount: 0)

    var isEmpty: Bool { entries.isEmpty }

    func entries(for pointID: Int) -> [ReaderSearchCitation] {
        entries.filter { $0.pointID == pointID }
    }

    static func make(
        points: [ReaderAutoSearchSummary.Point],
        sources: [AISearchSource]
    ) -> Self {
        guard !points.isEmpty, !sources.isEmpty else { return .empty }

        var sourceByIndex: [Int: AISearchSource] = [:]
        for source in sources where sourceByIndex[source.index] == nil {
            sourceByIndex[source.index] = source
        }

        var result: [ReaderSearchCitation] = []
        var citedSourceIndices: Set<Int> = []
        var seenIDs: Set<String> = []

        for point in points {
            // Position is the only valid pairing between `evidence` and
            // `quotes`. Never look up a quote by source index or array offset
            // in `sources`.
            let pairCount = min(point.evidence.count, point.quotes.count)
            guard pairCount > 0 else { continue }
            for position in 0..<pairCount {
                let sourceIndex = point.evidence[position]
                guard let source = sourceByIndex[sourceIndex] else { continue }
                let quote = normalizedQuote(point.quotes[position])
                guard !quote.isEmpty else { continue }

                let id = "\(point.id)|\(sourceIndex)|\(quote)"
                guard seenIDs.insert(id).inserted else { continue }

                citedSourceIndices.insert(sourceIndex)
                result.append(ReaderSearchCitation(
                    id: id,
                    pointID: point.id,
                    quote: quote,
                    sourceIndex: sourceIndex,
                    sourceTitle: cleanTitle(source),
                    sourceURL: ReaderNavigationPolicy.allowedURL(source.url),
                    sourcePublishedAt: source.publishedAt
                ))
            }
        }

        return ReaderSearchCitations(
            entries: result,
            sourceCount: citedSourceIndices.count
        )
    }

    private static func normalizedQuote(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func cleanTitle(_ source: AISearchSource) -> String {
        let title = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let host = source.host.trimmingCharacters(in: .whitespacesAndNewlines)
        return host
    }
}
