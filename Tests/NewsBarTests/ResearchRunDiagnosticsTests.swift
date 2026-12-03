import XCTest
@testable import NewsBar

/// The diagnostics line is the measurement backbone for every later budget
/// decision, so its shape is pinned: counts plus the guide's target domain, and
/// no topic, URL or quote.
final class ResearchRunDiagnosticsTests: XCTestCase {

    func testLineCarriesCountsAndNoContent() throws {
        let line = try XCTUnwrap(ResearchRunDiagnosticsLog.line(for: sample()))

        XCTAssertTrue(line.contains("\"searchCalls\":3"))
        XCTAssertTrue(line.contains("\"nonSeedQuotes\":4"))
        XCTAssertTrue(line.contains("\"targetedTargetDomain\":\"stats.gov.cn\""))
        XCTAssertTrue(line.contains("\"unmet\":[\"coveredAngles\"]"))
        XCTAssertFalse(line.contains("http"))
        XCTAssertFalse(line.contains("双十一"))
    }

    /// A bookkeeping file must never grow without bound. Rotation happens before
    /// the append that would exceed the ceiling.
    func testAppendRotatesWhenTheFileGrows() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("newsbar-diagnostics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for _ in 0..<8 {
            ResearchRunDiagnosticsLog.append(
                sample(),
                directory: dir,
                rotateAboveBytes: 300
            )
        }

        let live = dir.appendingPathComponent(ResearchRunDiagnosticsLog.fileName)
        let rotated = dir.appendingPathComponent(ResearchRunDiagnosticsLog.fileName + ".1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rotated.path))
    }

    private func sample() -> ResearchRunDiagnostics {
        ResearchRunDiagnostics(
            at: 1_800_000_000,
            depth: "deep",
            origin: "manual",
            searchCalls: 3,
            aiCalls: 6,
            pagesRead: 5,
            queriesPlanned: 5,
            queriesCompleted: 5,
            candidates: 12,
            foldedRows: 4,
            capDropped: 0,
            gapAllowance: 2,
            gapQueries: 2,
            gapPages: 4,
            targetedSearchHit: true,
            targetedGatedPages: 2,
            targetedSelectedPages: 1,
            targetedTargetDomain: "stats.gov.cn",
            angleCounts: ["time": 3, "structure": 2],
            timelineNodes: 5,
            nonSeedTimelineNodes: 4,
            contract: .init(
                verifiedQuotes: 8,
                nonSeedQuotes: 4,
                factBearingQuotes: 3,
                nonSeedDomains: 2,
                coveredAngles: 2,
                mandatoryAnglesCovered: 2,
                unmet: ["coveredAngles"]
            )
        )
    }
}
