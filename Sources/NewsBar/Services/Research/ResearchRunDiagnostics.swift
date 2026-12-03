import Foundation

/// One run's countable outcome. Counts plus the guide's target domain: no
/// topic, no URL, no quote.
///
/// The point is to make the next optimisation measurable. Without this line the
/// only numbers a run leaves are search/page/AI totals in the record; the two
/// questions that decide whether the budget bought anything — how many
/// candidates became verified quotes, and how many of those were the reader's
/// own page — cannot be answered after the fact.
///
/// The file is append-only and rotated, and a failed write is ignored: a report
/// must never fail because bookkeeping could not write.
struct ResearchRunDiagnostics: Codable, Sendable, Equatable {
    struct ContractSnapshot: Codable, Sendable, Equatable {
        var verifiedQuotes: Int
        var nonSeedQuotes: Int
        var factBearingQuotes: Int
        var nonSeedDomains: Int
        var coveredAngles: Int
        var mandatoryAnglesCovered: Int
        var unmet: [String]
    }

    var version = 1
    /// Seconds since 1970. A Double keeps the line compact and locale-free.
    var at: Double
    var depth: String
    var origin: String
    var searchCalls: Int
    var aiCalls: Int
    var pagesRead: Int
    var queriesPlanned: Int
    var queriesCompleted: Int
    var candidates: Int
    /// Rows that the one-page-per-URL merge folded away, plus any candidate the
    /// validator dropped. Named for what it measures, not for one cause.
    var foldedRows: Int
    /// Pages dropped by the total-character cap after they had been fetched.
    var capDropped: Int
    var gapAllowance: Int
    var gapQueries: Int
    var gapPages: Int
    var targetedSearchHit: Bool
    /// Pages the guided query itself produced that passed every gate. Zero means
    /// the slot was spent and produced nothing usable.
    var targetedGatedPages: Int
    /// How many of those pages were selected for reading.
    var targetedSelectedPages: Int
    /// The registrable domain whose guided `site:` query this pass actually
    /// issued. Optional on purpose: a line written before this field existed
    /// must still decode, and nil also honestly means "no guided query" — quick
    /// depth, a topic the table does not recognise, or an English target that
    /// kept the model's plan because it carried no English phrasing.
    var targetedTargetDomain: String?
    var angleCounts: [String: Int]
    var timelineNodes: Int
    var nonSeedTimelineNodes: Int
    var contract: ContractSnapshot
}

enum ResearchRunDiagnosticsLog {
    static let fileName = "diagnostics.jsonl"
    static let defaultRotateAboveBytes = 512 * 1024
    private static let lock = NSLock()

    static func line(for diagnostics: ResearchRunDiagnostics) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(diagnostics) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func append(
        _ diagnostics: ResearchRunDiagnostics,
        directory: URL = ResearchPaths.researchDirectory,
        rotateAboveBytes: Int = defaultRotateAboveBytes
    ) {
        guard let line = line(for: diagnostics),
              let data = (line + "\n").data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }

        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(fileName)

        if let attributes = try? fileManager.attributesOfItem(atPath: file.path),
           let size = (attributes[.size] as? NSNumber)?.intValue,
           size > rotateAboveBytes {
            let rotated = directory.appendingPathComponent(fileName + ".1")
            try? fileManager.removeItem(at: rotated)
            try? fileManager.moveItem(at: file, to: rotated)
        }

        if !fileManager.fileExists(atPath: file.path) {
            try? data.write(to: file, options: .atomic)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
