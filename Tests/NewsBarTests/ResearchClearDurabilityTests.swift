import XCTest
@testable import NewsBar

/// Durable half of the P0 clear work: the workspace layer must be observed
/// empty (links, versions, analysis state, search index) before the intent is
/// removed, and notification withdrawal must survive a relaunch without
/// touching event/news de-duplication keys.
final class ResearchClearDurabilityTests: XCTestCase {
    private var directory: URL!
    private var workspaceDirectory: URL!
    private var intentStore: ResearchClearIntentStore!

    override func setUp() async throws {
        directory = try researchTestDirectory()
        workspaceDirectory = directory.appendingPathComponent("workspace", isDirectory: true)
        intentStore = ResearchClearIntentStore(
            fileURL: directory.appendingPathComponent("clear-intent.json")
        )
    }

    private func makeWorkspace(now: @escaping @Sendable () -> Date = { Date() }) -> WorkspaceSubjectStore {
        let searchIndex = workspaceDirectory.appendingPathComponent("search-index-v1.json")
        return WorkspaceSubjectStore(
            directoryURL: workspaceDirectory,
            clearIntentStore: intentStore,
            resetSearchIndex: {
                try? FileManager.default.removeItem(at: searchIndex)
            },
            now: now
        )
    }

    private func seed(
        _ workspace: WorkspaceSubjectStore,
        record: ResearchRecord,
        date: Date
    ) async throws {
        let subject = try await workspace.createSubject(
            title: "主题",
            aliases: [],
            isFollowed: true,
            now: date
        )
        try await workspace.updateSubject(id: subject.id) { subject in
            subject.researchRecordIDs = [record.id]
            subject.lookupKeys.append("research:\(record.id)")
        }
        try await workspace.appendVersion(WorkspaceReportVersion(
            id: "\(record.id)#1",
            recordID: record.id,
            subjectID: subject.id,
            sequence: 1,
            createdAt: date,
            trigger: .manual,
            report: BurstResearch(summary: "摘要"),
            digest: WorkspaceReportDigest.make(BurstResearch(summary: "摘要"))
        ))
        try await workspace.saveReportState(WorkspaceReportState(
            recordID: record.id,
            subjectID: subject.id,
            status: .analyzed,
            signature: nil,
            analyzedFingerprint: "fingerprint",
            versionID: "\(record.id)#1",
            recordedAt: date
        ))
        try await workspace.saveUpdates(
            [WorkspaceUpdateCandidate(
                id: "update-1",
                subjectID: subject.id,
                title: "更新",
                url: "https://example.com/update",
                sourceName: "Example",
                publishedAt: date,
                discoveredAt: date,
                origin: .research
            )],
            for: subject.id
        )
        try Data(#"{"version":1,"documents":[]}"#.utf8).write(
            to: workspaceDirectory.appendingPathComponent("search-index-v1.json")
        )
    }

    func testClearObservesEmptyWorkspaceBeforeReportingSuccess() async throws {
        let date = Date(timeIntervalSince1970: 1_000_000)
        let workspace = makeWorkspace(now: { date })
        let record = researchTestRecord(title: "主题", updatedAt: date)
        try await seed(workspace, record: record, date: date)
        try intentStore.save(ResearchClearIntent.make(generation: 1, at: date))

        let outcome = try await workspace.applyHistoryClear(now: date)

        XCTAssertEqual(outcome.status, .cleared)
        XCTAssertGreaterThanOrEqual(outcome.removed, 2)
        let versions = await workspace.versions(recordID: record.id)
        XCTAssertTrue(versions.isEmpty)
        let state = await workspace.reportState(recordID: record.id)
        XCTAssertNil(state)
        let subject = await workspace.subject(containingResearchID: record.id)
        XCTAssertNil(subject)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: workspaceDirectory.appendingPathComponent("search-index-v1.json").path
        ))
        let generation = await workspace.historyClearGeneration()
        XCTAssertEqual(generation, 1)
        let readiness = await workspace.historyClearReadiness()
        XCTAssertEqual(readiness, .ready(generation: 1))
    }

    func testFutureWorkspaceIndexFailsClearReadinessClosed() async throws {
        let directory = workspaceDirectory.appendingPathComponent("future", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"version":99}"#.utf8).write(
            to: directory.appendingPathComponent("workspace-v1.json")
        )
        let workspace = WorkspaceSubjectStore(
            directoryURL: directory,
            clearIntentStore: intentStore,
            resetSearchIndex: {}
        )

        let readiness = await workspace.historyClearReadiness()

        XCTAssertEqual(readiness, .unsupported)
    }

    func testReadinessUsesPublishedGenerationNotThePendingIntent() async throws {
        let date = Date(timeIntervalSince1970: 5_700_000)
        let workspace = makeWorkspace(now: { date })
        _ = await workspace.bootstrap()

        try intentStore.save(ResearchClearIntent.make(generation: 9, at: date))
        let readiness = await workspace.historyClearReadiness()

        XCTAssertEqual(readiness, .ready(generation: 0))
    }

    func testReplayWithSameGenerationVerifiesEmptyInsteadOfFailing() async throws {
        let date = Date(timeIntervalSince1970: 2_000_000)
        let workspace = makeWorkspace(now: { date })
        let record = researchTestRecord(title: "主题", updatedAt: date)
        try await seed(workspace, record: record, date: date)
        try intentStore.save(ResearchClearIntent.make(generation: 3, at: date))
        _ = try await workspace.applyHistoryClear(now: date)

        // Simulate a crash after the index was published but before the
        // clearer removed the intent.
        try intentStore.save(ResearchClearIntent.make(generation: 3, at: date))
        let replay = try await workspace.applyHistoryClear(now: date)

        XCTAssertEqual(replay.status, .alreadyEmpty)
        XCTAssertEqual(replay.removed, 0)
    }

    func testPendingIntentReappliesAfterALateVersionWrite() async throws {
        let date = Date(timeIntervalSince1970: 3_000_000)
        let workspace = makeWorkspace(now: { date })
        let record = researchTestRecord(title: "主题", updatedAt: date)
        try await seed(workspace, record: record, date: date)
        try intentStore.save(ResearchClearIntent.make(generation: 2, at: date))
        _ = try await workspace.applyHistoryClear(now: date)

        // A late writer recreated a version file while the intent was pending.
        let late = WorkspaceReportVersion(
            id: "late#1",
            recordID: "late-record",
            subjectID: "late-subject",
            sequence: 1,
            createdAt: date,
            trigger: .manual,
            report: BurstResearch(summary: "迟到"),
            digest: WorkspaceReportDigest.make(BurstResearch(summary: "迟到"))
        )
        try FileManager.default.createDirectory(
            at: workspaceDirectory.appendingPathComponent("report-versions"),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode([late]).write(
            to: workspaceDirectory.appendingPathComponent("report-versions/late-record.json")
        )
        try intentStore.save(ResearchClearIntent.make(generation: 2, at: date))

        let outcome = try await workspace.applyHistoryClear(now: date)

        XCTAssertEqual(outcome.status, .cleared)
        XCTAssertGreaterThanOrEqual(outcome.removed, 1)
    }

    func testFutureIntentNeverPerformsDestructiveWork() async throws {
        let date = Date(timeIntervalSince1970: 4_000_000)
        let workspace = makeWorkspace(now: { date })
        let record = researchTestRecord(title: "主题", updatedAt: date)
        try await seed(workspace, record: record, date: date)

        let futureIntent = """
        {"version":99,"operationID":"future","generation":9,"stage":"prepared",\
        "createdAt":0,"updatedAt":0}
        """
        try Data(futureIntent.utf8).write(to: intentStore.url)

        let outcome = try await workspace.applyHistoryClear(now: date)

        XCTAssertEqual(outcome.status, .blocked)
        let versions = await workspace.versions(recordID: record.id)
        XCTAssertFalse(versions.isEmpty, "a future intent must not delete versions")
        let subject = await workspace.subject(containingResearchID: record.id)
        XCTAssertNotNil(subject)
    }

    func testGenerationStaysMonotonicAcrossStoreInstances() async throws {
        let date = Date(timeIntervalSince1970: 5_000_000)
        let first = makeWorkspace(now: { date })
        try intentStore.save(ResearchClearIntent.make(generation: 7, at: date))
        _ = try await first.applyHistoryClear(now: date)

        let relaunched = makeWorkspace(now: { date })
        let durable = await relaunched.historyClearGeneration()
        XCTAssertEqual(durable, 7, "the published index must carry the generation")

        try intentStore.save(ResearchClearIntent.make(generation: 8, at: date))
        let second = try await relaunched.applyHistoryClear(now: date)
        XCTAssertEqual(second.status, .cleared)
        let updated = await relaunched.historyClearGeneration()
        XCTAssertEqual(updated, 8)
    }

    func testOlderIntentCannotWipeANewerCompletedSession() async throws {
        let date = Date(timeIntervalSince1970: 5_500_000)
        let workspace = makeWorkspace(now: { date })
        try intentStore.save(ResearchClearIntent.make(generation: 5, at: date))
        _ = try await workspace.applyHistoryClear(now: date)

        // Research created after the completed clear is legitimate history.
        let newer = researchTestRecord(title: "新主题", updatedAt: date.addingTimeInterval(60))
        try await seed(workspace, record: newer, date: date.addingTimeInterval(60))

        // A stale intent from before that clear must not wipe it.
        try intentStore.save(ResearchClearIntent.make(generation: 1, at: date))
        let outcome = try await workspace.applyHistoryClear(now: date)

        XCTAssertEqual(outcome.status, .notRequested)
        let subject = await workspace.subject(containingResearchID: newer.id)
        XCTAssertNotNil(subject)
        let versions = await workspace.versions(recordID: newer.id)
        XCTAssertFalse(versions.isEmpty)
    }

    // MARK: - Notification ledger

    private func item(
        id: String,
        kind: NotificationDigestResearchKind,
        recordID: String? = nil,
        eventID: String? = nil,
        createdAt: Date
    ) -> NotificationDigestResearchItem {
        NotificationDigestResearchItem(
            id: id,
            kind: kind,
            title: id,
            detail: nil,
            eventID: eventID,
            recordID: recordID,
            versionID: nil,
            compareFromVersionID: nil,
            sourceURL: nil,
            createdAt: createdAt
        )
    }

    func testWithdrawalRemovesOnlyResearchQueueRowsAndKeepsEventDedup() async throws {
        let ledger = NotificationDeliveryLedger(
            fileURL: directory.appendingPathComponent("ledger.json")
        )
        let boundary = Date(timeIntervalSince1970: 6_000_000)
        let report = item(id: "report-1", kind: .reportReady, recordID: "r1", createdAt: boundary - 60)
        let correction = item(id: "correction-1", kind: .correction, recordID: "r2", createdAt: boundary - 50)
        let event = item(id: "event-1", kind: .eventUpdate, eventID: "e1", createdAt: boundary - 40)

        let enqueuedReport = await ledger.enqueueSummary(report)
        let enqueuedCorrection = await ledger.enqueueSummary(correction)
        let enqueuedEvent = await ledger.enqueueSummary(event)
        XCTAssertTrue(enqueuedReport)
        XCTAssertTrue(enqueuedCorrection)
        XCTAssertTrue(enqueuedEvent)

        let withdrawn = await ledger.withdrawResearchSummaryItems(at: boundary)
        XCTAssertTrue(withdrawn)

        let pending = await ledger.pendingSummaryItems()
        XCTAssertEqual(pending.map(\.id), [event.id])
        let reportState: NotificationDeliveryState? = await ledger.deliveryState(semanticID: report.id)
        XCTAssertEqual(reportState, .some(.suppressed))
        let correctionState: NotificationDeliveryState? = await ledger.deliveryState(semanticID: correction.id)
        XCTAssertEqual(correctionState, .some(.suppressed))
        let eventState: NotificationDeliveryState? = await ledger.deliveryState(semanticID: event.id)
        XCTAssertEqual(eventState, .some(.queued), "event de-duplication key must stay usable")
    }

    func testLateEnqueueIsRejectedAndSurvivesRelaunch() async throws {
        let url = directory.appendingPathComponent("ledger.json")
        let ledger = NotificationDeliveryLedger(fileURL: url)
        let boundary = Date(timeIntervalSince1970: 7_000_000)
        let withdrawn = await ledger.withdrawResearchSummaryItems(at: boundary)
        XCTAssertTrue(withdrawn)

        let late = item(id: "late", kind: .reportReady, recordID: "r-late", createdAt: boundary - 10)
        let lateEnqueued = await ledger.enqueueSummary(late)
        XCTAssertFalse(lateEnqueued)
        let lateState: NotificationDeliveryState? = await ledger.deliveryState(semanticID: late.id)
        XCTAssertEqual(lateState, .some(.suppressed))

        let fresh = item(id: "fresh", kind: .reportReady, recordID: "r-fresh", createdAt: boundary + 10)
        let freshEnqueued = await ledger.enqueueSummary(fresh)
        XCTAssertTrue(freshEnqueued)

        // A new process reads the durable boundary and tombstones.
        let relaunched = NotificationDeliveryLedger(fileURL: url)
        let pending = await relaunched.pendingSummaryItems()
        XCTAssertEqual(pending.map(\.id), [fresh.id])
        let older = item(id: "older", kind: .reportReady, recordID: "r-old", createdAt: boundary - 1)
        let olderEnqueued = await relaunched.enqueueSummary(older)
        XCTAssertFalse(olderEnqueued)
    }

    func testHistoryClearTombstonesTheRecordNotJustTheTimestamp() async throws {
        let ledger = NotificationDeliveryLedger(
            fileURL: directory.appendingPathComponent("ledger.json")
        )
        let boundary = Date(timeIntervalSince1970: 8_500_000)
        let queued = item(id: "queued", kind: .reportReady, recordID: "r-shared", createdAt: boundary - 5)
        let enqueued = await ledger.enqueueSummary(queued)
        XCTAssertTrue(enqueued)

        let withdrawn = await ledger.withdrawResearchSummaryItems(
            at: boundary,
            recordTombstones: true
        )
        XCTAssertTrue(withdrawn)

        // A late callback may stamp a fresh creation time. The cleared record
        // identity must still block it.
        let late = item(id: "late-fresh", kind: .correction, recordID: "r-shared", createdAt: boundary + 60)
        let lateEnqueued = await ledger.enqueueSummary(late)
        XCTAssertFalse(lateEnqueued)
    }

    func testInFlightPublicationIsWithdrawnBeforeConfirmation() async throws {
        let ledger = NotificationDeliveryLedger(
            fileURL: directory.appendingPathComponent("ledger.json")
        )
        let boundary = Date(timeIntervalSince1970: 8_000_000)
        let report = item(id: "in-flight", kind: .reportReady, recordID: "r9", createdAt: boundary - 5)
        let started = await ledger.beginSubmission(
            [report],
            requestID: NotificationIdentifier.hourlyRequest,
            at: boundary
        )
        XCTAssertTrue(started)

        let withdrawn = await ledger.withdrawResearchSummaryItems(at: boundary)
        XCTAssertTrue(withdrawn)
        let shouldWithdraw = await ledger.shouldWithdraw([report])
        XCTAssertTrue(shouldWithdraw)
        let state: NotificationDeliveryState? = await ledger.deliveryState(semanticID: report.id)
        XCTAssertEqual(state, .some(.suppressed))
    }
}
