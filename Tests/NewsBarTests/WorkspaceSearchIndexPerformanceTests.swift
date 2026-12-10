import Foundation
import XCTest
@testable import NewsBar

/// Search index maintenance must follow searchable content, not every write to
/// a record. Progress ticks and read flips are cheap projections; a publication
/// still has to become searchable.
@MainActor
final class WorkspaceSearchIndexPerformanceTests: XCTestCase {
    func testProgressAndReadFlipDoNotRebuildButPublicationDoes() async throws {
        let directory = try researchTestDirectory()
        let research = ResearchStore(directoryURL: directory.appendingPathComponent("research"))
        let workspace = WorkspaceSubjectStore(directoryURL: directory.appendingPathComponent("workspace"))
        let events = NewsEventStore(fileURL: directory.appendingPathComponent("events.json"))
        let archive = AISearchArchiveStore(
            persistence: FileAISearchArchivePersistence(
                fileURL: directory.appendingPathComponent("archive.json")
            )
        )
        let index = WorkspaceSearchIndex(
            fileURL: directory.appendingPathComponent("search-index.json")
        )
        let service = WorkspaceSearchService(
            store: workspace,
            index: index,
            researchStore: research,
            eventStore: events,
            archiveStore: archive
        )

        let record = researchTestRecord(
            title: "星舰第七次试飞",
            report: BurstResearch(summary: "首次回收成功")
        )
        try await research.save(record)
        let subject = try await workspace.createSubject(
            title: "星舰计划",
            aliases: [],
            isFollowed: true,
            now: Date()
        )
        _ = try await workspace.updateSubject(id: subject.id) { latest in
            latest.link(researchID: record.id, title: record.topic, aliases: [])
        }

        await service.reloadIndex()
        let initial = await service.searchLocal("星舰", scopes: .all, limit: 20)
        XCTAssertTrue(initial.results.contains { $0.id == "report:\(record.id)" })
        let initialBuilds = await index.rebuildCount
        XCTAssertEqual(initialBuilds, 1)

        // Progress-only write: no index rebuild, but the run snapshot moves.
        var running = record
        running.status = .running
        running.run.phase = .searching
        running.run.queriesCompleted = 3
        running.run.queriesPlanned = 8
        try await research.save(running)
        await service.recordDidChange(recordID: record.id)

        let during = await service.searchLocal("星舰", scopes: .all, limit: 20)
        let buildsDuringProgress = await index.rebuildCount
        XCTAssertEqual(buildsDuringProgress, initialBuilds)
        XCTAssertEqual(during.activeResearchRuns.first?.queriesCompleted, 3)

        // Read flip: still no rebuild, and metadata reflects it immediately.
        var read = running
        read.isRead = true
        try await research.save(read)
        await service.recordDidChange(recordID: record.id)

        let afterRead = await service.searchLocal("星舰", scopes: .all, limit: 20)
        let buildsAfterRead = await index.rebuildCount
        XCTAssertEqual(buildsAfterRead, initialBuilds)
        XCTAssertEqual(afterRead.metadata["report:\(record.id)"]?.isRead, true)

        // Publication: the next search rebuilds once and sees the new report.
        var published = read
        published.status = .ready
        published.updatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        published.run.phase = .done
        published.report = BurstResearch(
            summary: "新的回收结论",
            generatedAt: published.updatedAt
        )
        try await research.save(published)
        await service.recordDidChange(recordID: record.id)

        let afterPublish = await service.searchLocal("回收结论", scopes: .reports, limit: 20)
        XCTAssertTrue(afterPublish.results.contains { $0.id == "report:\(record.id)" })
        let buildsAfterPublish = await index.rebuildCount
        XCTAssertEqual(buildsAfterPublish, initialBuilds + 1)

        // Notification bookkeeping (a follow toggle) is not searchable
        // content: a repeated reload compares digests and skips the rebuild.
        _ = try await workspace.updateSubject(id: subject.id) { latest in
            latest.isFollowed.toggle()
            latest.markUserStateChanged(at: Date())
        }
        await service.reloadIndex()
        let repeated = await service.searchLocal("回收结论", scopes: .reports, limit: 20)
        XCTAssertTrue(repeated.results.contains { $0.id == "report:\(record.id)" })
        let buildsAfterRepeatedReload = await index.rebuildCount
        XCTAssertEqual(buildsAfterRepeatedReload, initialBuilds + 1)
    }

    func testResetFencesAnAlreadyStartedRebuild() async throws {
        let directory = try researchTestDirectory()
        let index = WorkspaceSearchIndex(
            fileURL: directory.appendingPathComponent("search-index.json")
        )
        let staleGeneration = await index.beginRebuild()
        await index.reset()

        let committed = await index.rebuild(
            subjects: [],
            records: [],
            events: [],
            answers: [],
            now: Date(),
            sourceDigest: "stale",
            generation: staleGeneration
        )

        XCTAssertFalse(committed)
        let builds = await index.rebuildCount
        XCTAssertEqual(builds, 0)
    }
}
