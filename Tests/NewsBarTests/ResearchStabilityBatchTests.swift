import XCTest
@testable import NewsBar

/// Long-term stability cover for the local ledgers:
///
/// * a missing quota ledger is a first launch, a corrupt/newer one is not,
/// * automatic traffic fails closed while the bytes of an unreadable ledger
///   are never rewritten,
/// * the event snapshot is owner-only and a rejected snapshot is preserved,
/// * a linked legacy record with a readable report is reused instead of
///   silently paying for a rerun, while an explicit force still runs.
@MainActor
final class ResearchStabilityBatchTests: XCTestCase {
    // MARK: - Search quota ledger

    func testMissingQuotaLedgerIsTreatedAsFirstLaunch() async throws {
        let file = try researchTestDirectory().appendingPathComponent("quota.json")
        let store = SearchQuotaStore(fileURL: file)

        let availability = await store.ledgerAvailability()
        XCTAssertEqual(availability, .missing)
        let blocked = await store.automaticSearchLimitReached(limit: 5)
        XCTAssertFalse(blocked, "a first launch must not block automatic research")
        let allowed = await store.consume(
            for: .tavily,
            keyed: true,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 5
        )
        XCTAssertTrue(allowed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testCorruptQuotaLedgerFailsClosedForAutomaticTrafficOnly() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("quota.json")
        let original = Data("{not-json".utf8)
        try original.write(to: file)
        let store = SearchQuotaStore(fileURL: file)

        let availability = await store.ledgerAvailability()
        XCTAssertEqual(availability, .corrupt)
        let blocked = await store.automaticSearchLimitReached(limit: 5)
        XCTAssertTrue(blocked, "an unreadable ledger cannot prove an automatic allowance")
        let automatic = await store.consume(
            for: .tavily,
            keyed: true,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 5
        )
        XCTAssertFalse(automatic)

        // Manual traffic keeps its escape hatch, but the unreadable file must
        // survive: it is evidence for a repair, not something to overwrite.
        let manual = await store.consume(for: .tavily, keyed: true)
        XCTAssertTrue(manual)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testNewerQuotaLedgerIsNeverRewritten() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("quota.json")
        let original = Data(#"{"version":99,"providers":{}}"#.utf8)
        try original.write(to: file)
        let store = SearchQuotaStore(fileURL: file)

        let availability = await store.ledgerAvailability()
        XCTAssertEqual(availability, .unsupportedVersion(99))
        let blocked = await store.automaticSearchLimitReached(limit: 5)
        XCTAssertTrue(blocked)
        _ = await store.consume(for: .tavily, keyed: true)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testUnreadableQuotaFileIsNotTreatedAsMissing() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("quota.json")
        let store = SearchQuotaStore(fileURL: file)
        // Write a valid ledger through the store first, then remove read
        // permission. The failure must not look like a first launch.
        let allowed = await store.consume(for: .tavily, keyed: true)
        XCTAssertTrue(allowed)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: file.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        }

        let reopened = SearchQuotaStore(fileURL: file)
        let availability = await reopened.ledgerAvailability()
        XCTAssertEqual(availability, .ioUnavailable)
        let blocked = await reopened.automaticSearchLimitReached(limit: 5)
        XCTAssertTrue(blocked, "an unreadable ledger must not reopen automatic spending")
        let automatic = await reopened.consume(
            for: .tavily,
            keyed: true,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 5
        )
        XCTAssertFalse(automatic)

        // Manual traffic still works, but it must not replace bytes this store
        // could not read: the counters may be higher than what memory knows.
        let manual = await reopened.consume(for: .tavily, keyed: true)
        XCTAssertTrue(manual)
        let stillUnreadable = await reopened.ledgerAvailability()
        XCTAssertEqual(stillUnreadable, .ioUnavailable)

        // Once the file is readable again, a fresh instance (a relaunch) reads
        // the real counters. This instance keeps the fail-closed state: it
        // already counted manual traffic it could not add to the unreadable
        // bytes, so re-reading would replace those counts with older numbers.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: file.path
        )
        let relaunched = SearchQuotaStore(fileURL: file)
        let repaired = await relaunched.ledgerAvailability()
        XCTAssertEqual(repaired, .available)
    }

    func testQuotaPersistenceFailureFailsClosedAndRecovers() async throws {
        let file = try researchTestDirectory().appendingPathComponent("quota.json")
        let store = SearchQuotaStore(fileURL: file)
        let initial = await store.ledgerAvailability()
        XCTAssertEqual(initial, .missing)

        PrivateFileFaults.failBeforeRename = true
        defer { PrivateFileFaults.reset() }

        let firstAutomatic = await store.consume(
            for: .tavily,
            keyed: true,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 5
        )
        XCTAssertFalse(firstAutomatic, "a failed write must not dispatch automatic traffic")
        let failed = await store.ledgerAvailability()
        XCTAssertEqual(failed, .persistenceFailed)
        let blockedWhileFailing = await store.automaticSearchLimitReached(limit: 5)
        XCTAssertTrue(blockedWhileFailing)

        // The blocked attempt was rolled back: manual traffic still has its
        // full allowance and remains available.
        let manual = await store.consume(for: .tavily, keyed: true)
        XCTAssertTrue(manual)
        let blockedAgain = await store.consume(
            for: .tavily,
            keyed: true,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 5
        )
        XCTAssertFalse(blockedAgain)

        // Writing recovers without clearing the in-memory counters.
        PrivateFileFaults.reset()
        let recovered = await store.consume(
            for: .tavily,
            keyed: true,
            trafficClass: .automaticSearch,
            automaticDailyLimit: 5
        )
        XCTAssertTrue(recovered)
        let healed = await store.ledgerAvailability()
        XCTAssertEqual(healed, .available)
    }

    // MARK: - Event snapshot

    func testEventSnapshotIsOwnerOnly() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("news-events-v1.json")
        let store = NewsEventStore(fileURL: file)
        let now = Date()
        try await store.upsert(
            NewsEvent(
                id: "stability-fixture",
                title: "Fixture event",
                eventDescription: "Owner-only snapshot fixture.",
                subjectAliases: [],
                firstSeenAt: now,
                lastEvidenceAt: now
            )
        )

        let fileAttributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(
            (fileAttributes[.posixPermissions] as? NSNumber)?.intValue,
            0o600,
            "the event snapshot holds notification dedupe keys and must stay owner-only"
        )
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testCorruptEventSnapshotIsPreservedAndReported() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("news-events-v1.json")
        let original = Data(#"{"version":1,"events":"#.utf8)
        try original.write(to: file)
        let store = NewsEventStore(fileURL: file)

        do {
            _ = try await store.events()
            XCTFail("expected the corrupt snapshot to be reported")
        } catch let error as NewsEventStoreError {
            guard case .corruptSnapshot = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        // A mutation must fail the same way instead of rewriting the bytes.
        do {
            try await store.upsert(
                NewsEvent(
                    id: "would-overwrite",
                    title: "Fixture",
                    eventDescription: "Must not replace a rejected snapshot.",
                    subjectAliases: [],
                    firstSeenAt: Date(),
                    lastEvidenceAt: Date()
                )
            )
            XCTFail("expected upsert to fail on a corrupt snapshot")
        } catch let error as NewsEventStoreError {
            guard case .corruptSnapshot = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testUnreadableEventSnapshotIsNotTreatedAsEmpty() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("news-events-v1.json")
        let store = NewsEventStore(fileURL: file)
        let now = Date()
        try await store.upsert(
            NewsEvent(
                id: "permission-fixture",
                title: "Fixture event",
                eventDescription: "Permission fixture.",
                subjectAliases: [],
                firstSeenAt: now,
                lastEvidenceAt: now
            )
        )
        let original = try Data(contentsOf: file)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: file.path
        )

        let reopened = NewsEventStore(fileURL: file)
        do {
            _ = try await reopened.events()
            XCTFail("a permission error must not look like an empty event store")
        } catch let error as NewsEventStoreError {
            guard case .corruptSnapshot = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: file.path
        )
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testNewerEventSnapshotVersionIsPreserved() async throws {
        let directory = try researchTestDirectory()
        let file = directory.appendingPathComponent("news-events-v1.json")
        let original = Data(#"{"version":99}"#.utf8)
        try original.write(to: file)
        let store = NewsEventStore(fileURL: file)

        do {
            _ = try await store.events()
            XCTFail("expected the newer snapshot to be reported")
        } catch let error as NewsEventStoreError {
            XCTAssertEqual(error, .unsupportedVersion(99))
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    // MARK: - Legacy report reuse

    func testLauncherReusesFreshReportWhenAnalysisStateIsMissing() async throws {
        let directory = try researchTestDirectory()
        let record = researchTestRecord(
            title: "Legacy subject",
            report: BurstResearch(summary: "Existing report", generatedAt: Date())
        )
        let fixture = try await makeFixture(directory: directory, record: record)

        let action = await fixture.launcher.start(
            WorkspaceResearchRequest(subjectID: fixture.subject.id, recordID: record.id)
        )
        XCTAssertEqual(action, .reused(recordID: record.id, reason: .freshReport))
        XCTAssertEqual(fixture.executed.count, 0, "showing an existing report must not start a paid run")
    }

    func testReusePreviewMatchesLegacyFallbackWithoutGenerationDate() async throws {
        let directory = try researchTestDirectory()
        let record = researchTestRecord(
            title: "Undated legacy subject",
            report: BurstResearch(summary: "Existing undated report")
        )
        let fixture = try await makeFixture(directory: directory, record: record)

        // Both the footer preview and the real start must treat the record's
        // update time as the fallback date, so the hint cannot promise less
        // than the start call does.
        let preview = await fixture.launcher.reusePreview(
            subjectID: fixture.subject.id,
            depth: .standard
        )
        XCTAssertEqual(preview?.recordID, record.id)
        XCTAssertEqual(preview?.reason, .freshReport)
        let action = await fixture.launcher.start(
            WorkspaceResearchRequest(subjectID: fixture.subject.id, recordID: record.id)
        )
        XCTAssertEqual(action, .reused(recordID: record.id, reason: .freshReport))
    }

    func testLauncherForceRefreshStillRunsWithoutAnalysisState() async throws {
        let directory = try researchTestDirectory()
        let record = researchTestRecord(
            title: "Legacy forced subject",
            report: BurstResearch(summary: "Existing report", generatedAt: Date())
        )
        let fixture = try await makeFixture(directory: directory, record: record)

        let action = await fixture.launcher.start(
            WorkspaceResearchRequest(
                subjectID: fixture.subject.id,
                forceRefresh: true,
                recordID: record.id
            )
        )
        XCTAssertEqual(action, .started(recordID: record.id), "force must bypass the legacy reuse")
        for _ in 0..<50 where fixture.executed.count == 0 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(fixture.executed.count, 1)
    }

    func testLauncherStillReusesAnAnalyzedRecordWithMatchingState() async throws {
        let directory = try researchTestDirectory()
        let record = researchTestRecord(
            title: "Analyzed subject",
            report: BurstResearch(summary: "Analyzed report", generatedAt: Date())
        )
        let fixture = try await makeFixture(directory: directory, record: record)

        let signature = WorkspaceResearchLauncher.makeSignature(
            subjectID: fixture.subject.id,
            depth: .standard,
            settings: fixture.settings
        )
        let fingerprint = WorkspaceEvidenceFingerprint.make(
            event: nil,
            research: record,
            updates: []
        )
        try await fixture.workspace.saveReportState(
            WorkspaceReportState(
                recordID: record.id,
                subjectID: fixture.subject.id,
                status: .analyzed,
                signature: signature,
                analyzedFingerprint: fingerprint,
                versionID: nil,
                recordedAt: Date()
            )
        )

        let action = await fixture.launcher.start(
            WorkspaceResearchRequest(subjectID: fixture.subject.id, recordID: record.id)
        )
        XCTAssertEqual(action, .reused(recordID: record.id, reason: .freshReport))
        XCTAssertEqual(fixture.executed.count, 0)
    }

    // MARK: - Fixtures

    private struct LauncherFixture {
        let workspace: WorkspaceSubjectStore
        let settings: AppSettings
        let subject: WorkspaceSubject
        let launcher: WorkspaceResearchLauncher
        let executed: ExecutedRecords
    }

    private func makeFixture(
        directory: URL,
        record: ResearchRecord
    ) async throws -> LauncherFixture {
        let workspace = WorkspaceSubjectStore(
            directoryURL: directory.appendingPathComponent("workspace", isDirectory: true)
        )
        let research = ResearchFakeStore(records: [record])
        let events = NewsEventStore(fileURL: directory.appendingPathComponent("events.json"))
        let settings = AppSettings()
        let executed = ExecutedRecords()
        let coordinator = ResearchCoordinator(store: research, notifier: { _ in })
        let launcher = WorkspaceResearchLauncher(
            settings: settings,
            store: workspace,
            researchStore: research,
            eventStore: events,
            coordinator: coordinator,
            now: { Date() },
            executor: { _, _ in
                executed.count += 1
                return .failure("fixture executor must not produce a report")
            }
        )

        let created = try await workspace.createSubject(
            title: record.topic,
            aliases: record.aliases,
            isFollowed: false,
            now: Date()
        )
        let subject = try await workspace.updateSubject(id: created.id) { latest in
            latest.link(
                researchID: record.id,
                title: record.topic,
                aliases: record.aliases
            )
        }
        return LauncherFixture(
            workspace: workspace,
            settings: settings,
            subject: subject,
            launcher: launcher,
            executed: executed
        )
    }
}

/// Mutable call counter for the fixture executor. `@MainActor` because the
/// executor is main-actor isolated.
@MainActor
private final class ExecutedRecords {
    var count = 0
}
