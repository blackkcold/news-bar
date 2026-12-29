import AppKit
import os
import SwiftUI
import XCTest
@testable import NewsBar

@MainActor
final class ResearchWorkspaceSurfaceTests: XCTestCase {
    func testOffscreenWorkspaceLaysOutEmptyDetailSelectedTopicAndReadOnlyBanner() async throws {
        let emptyTitle = "Create a topic to begin"
        let first = WorkspaceFixtureStore.topic("Northern seismograph field station reception ledger")
        let second = WorkspaceFixtureStore.topic("Southern observatory telescope maintenance register 700A")
        let banner = "The workspace index was written by a newer build. It is shown read-only and will not be overwritten."
        let lengths = [emptyTitle, first.title, second.title, banner].map(\.count)
        XCTAssertEqual(Set(lengths).count, lengths.count)
        var fixtureDirectories: Set<URL> = []

        try await withFixture { fixture in
            XCTAssertTrue(fixtureDirectories.insert(fixture.archiveURL.deletingLastPathComponent()).inserted)
            await fixture.model.load()
            let mounted = WorkspaceLayoutHost(fixture)
            defer { mounted.detach() }
            let emptyRows = try await mounted.wait(for: emptyTitle, in: .detail)
            XCTAssertFalse(emptyRows.contains { $0.isComplete(banner, in: .banner) })
            XCTAssertFalse(emptyRows.contains { $0.isComplete(first.title, in: .detailHeader) })
            XCTAssertFalse(emptyRows.contains { $0.isComplete(second.title, in: .detailHeader) })
        }

        try await withFixture(readOnly: true) { fixture in
            XCTAssertTrue(fixtureDirectories.insert(fixture.archiveURL.deletingLastPathComponent()).inserted)
            await fixture.model.load()
            let mounted = WorkspaceLayoutHost(fixture)
            defer { mounted.detach() }
            _ = try await mounted.wait(for: banner, in: .banner)
            let rows = try await mounted.wait(for: emptyTitle, in: .detail)
            XCTAssertTrue(rows.contains { $0.isComplete(banner, in: .banner) })
            XCTAssertFalse(rows.contains { $0.isComplete(first.title, in: .detailHeader) })
        }

        try await withFixture(subjects: [first, second], readOnly: true) { fixture in
            XCTAssertTrue(fixtureDirectories.insert(fixture.archiveURL.deletingLastPathComponent()).inserted)
            await fixture.model.load()
            await fixture.model.select(first.id)
            let mounted = WorkspaceLayoutHost(fixture)
            defer { mounted.detach() }
            _ = try await mounted.wait(for: banner, in: .banner)
            let rows = try await mounted.wait(for: first.title, in: .detailHeader)
            XCTAssertTrue(rows.contains { $0.isComplete(banner, in: .banner) })
            XCTAssertFalse(rows.contains { $0.isComplete(second.title, in: .detailHeader) })
            XCTAssertFalse(rows.contains { $0.isComplete(emptyTitle, in: .detail) })
        }
    }

    func testTopicReportAndEvidenceRoutesKeepSeparateTopicSegments() async throws {
        let target = Self.evidence("E1", slug: "target", quote: "The receiver recovered at dawn.")
        let decoy = Self.evidence("E2", slug: "decoy", quote: "The first station stayed offline.")
        let earlier = researchTestRecord(
            title: "North station", updatedAt: .now.addingTimeInterval(-60), seedURL: nil,
            report: BurstResearch(summary: "Initial report from the north station.")
        )
        let latest = researchTestRecord(
            title: "North station", seedURL: nil,
            report: BurstResearch(summary: "The final report has two sources.", evidence: [decoy, target])
        )
        let north = WorkspaceFixtureStore.topic("North station", records: [earlier, latest])
        let south = WorkspaceFixtureStore.topic("South observatory")

        try await withFixture(subjects: [north, south], records: [earlier, latest]) { fixture in
            let model = fixture.model
            await model.load()
            await model.openSearchResult(.subject(id: south.id, title: south.title, snippet: "", isFollowed: false))
            XCTAssertEqual(model.detail?.subject.id, south.id)
            XCTAssertNil(model.detail?.research)
            XCTAssertEqual(model.presentation.segment(for: south.id), .overview)

            // The report route must honor the requested version's record ID,
            // even when the same topic has a newer record.
            await model.openSearchResult(.report(
                recordID: earlier.id, subjectID: north.id, title: earlier.topic, snippet: "", generatedAt: nil
            ))
            XCTAssertEqual(model.detail?.subject.id, north.id)
            XCTAssertEqual(model.detail?.research?.id, earlier.id)
            XCTAssertEqual(model.detail?.research?.report?.summary, "Initial report from the north station.")
            XCTAssertEqual(model.segmentRequest?.segment, .research)
            let reportRequest = model.segmentRequest?.id

            await model.openSearchResult(.evidence(
                id: "orphan", subjectID: "", title: target.title, snippet: target.quote, url: target.url
            ))
            XCTAssertNil(model.evidenceFocus)
            XCTAssertEqual(model.segmentRequest?.id, reportRequest)
            XCTAssertEqual(model.detail?.research?.id, earlier.id)
            XCTAssertEqual(model.actionNotice?.message, L10n.string("workspace.search.evidenceSubjectMissing", language: .en))
            model.dismissNotice()

            await model.openSearchResult(.evidence(
                id: "target-hit", subjectID: north.id, title: target.title, snippet: target.quote,
                url: target.url + "?utm_source=fixture"
            ))
            let focus = try XCTUnwrap(model.evidenceFocus)
            XCTAssertEqual(focus.resultID, "target-hit")
            XCTAssertEqual(focus.canonicalURL, target.url)
            XCTAssertEqual(focus.quoteHint, target.quote)
            XCTAssertEqual(focus.title, target.title)
            XCTAssertEqual(model.detail?.research?.id, latest.id)
            XCTAssertEqual(model.detail?.evidence.count, 2)
            XCTAssertEqual(model.detail?.evidence.filter { $0.canonicalURL == focus.canonicalURL }.map(\.quote), [target.quote])
            XCTAssertEqual(model.segmentRequest?.segment, .evidence)
            XCTAssertNotEqual(model.segmentRequest?.id, reportRequest)
            XCTAssertEqual(model.presentation.segment(for: north.id), .evidence)

            await model.select(south.id)
            XCTAssertEqual(model.detail?.subject.id, south.id)
            XCTAssertEqual(model.presentation.segment(for: south.id), .overview)
            await model.select(north.id)
            XCTAssertEqual(model.detail?.subject.id, north.id)
            XCTAssertEqual(model.presentation.segment(for: north.id), .evidence)
        }
    }

    func testMountedWorkspaceConsumesEvidenceRoutesAndRecoversAfterNoMatch() async throws {
        let decoy = Self.evidence(
            "E1", slug: "first", quote: "The first station stayed offline.", title: "Field log",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let target = Self.evidence("E2", slug: "second", quote: "The receiver recovered at dawn.", title: "Field log")
        let record = researchTestRecord(
            title: "Northern observatory recovery notes", seedURL: nil,
            report: BurstResearch(summary: "Two field logs describe separate receivers.", evidence: [decoy, target])
        )
        let subject = WorkspaceFixtureStore.topic(record.topic, records: [record])
        try await withFixture(subjects: [subject], records: [record]) { fixture in
            let model = fixture.model
            await model.load()
            let rows = try XCTUnwrap(model.detail?.evidence)
            XCTAssertEqual(rows.map(\.url), [decoy.url, target.url])
            let first = try XCTUnwrap(rows.first { $0.url == decoy.url })
            let second = try XCTUnwrap(rows.first { $0.url == target.url })
            XCTAssertEqual(first.title, second.title)
            XCTAssertNotEqual(first.quote, second.quote)
            XCTAssertNotEqual(first.id, second.id)

            @MainActor func anchor() -> String? { model.presentation.anchor(for: subject.id, segment: .evidence) }
            let firstHit = WorkspaceSearchResult.evidence(
                id: "first-hit", subjectID: subject.id, title: decoy.title, snippet: decoy.quote, url: decoy.url
            )
            await model.openSearchResult(firstHit)
            XCTAssertNil(anchor(), "The model publishes a request without choosing an evidence row")
            XCTAssertNil(model.actionNotice)

            let mounted = WorkspaceLayoutHost(fixture)
            defer { mounted.detach() }
            try await mounted.waitUntil("the view consumes the first pending route") { anchor() == first.id }

            await model.openSearchResult(.evidence(
                id: "second-hit", subjectID: subject.id, title: target.title, snippet: target.quote,
                url: target.url + "?utm_source=fixture"
            ))
            try await mounted.waitUntil("the view anchors the second row rather than its same-title neighbor") {
                anchor() == second.id
            }

            await model.openSearchResult(.evidence(
                id: "missing-hit", subjectID: subject.id, title: target.title,
                snippet: "A completely unrelated observation.", url: "https://observatory.example/missing"
            ))
            let missing = L10n.string("workspace.search.evidenceMissing", language: .en)
            try await mounted.waitUntil("the view reports evidenceMissing for an existing topic") {
                model.actionNotice?.message == missing
            }
            XCTAssertEqual(model.actionNotice?.subjectID, subject.id)
            XCTAssertEqual(anchor(), second.id, "A missing hit must not move to the first same-title row")

            model.dismissNotice()
            await model.openSearchResult(firstHit)
            try await mounted.waitUntil("a valid route anchors the first row again") { anchor() == first.id }
            XCTAssertNil(model.actionNotice)
        }
    }

    func testSearchReplaysTheArchivedAnswerAndUnknownIDShowsAnError() async throws {
        let wanted = Self.answer(query: "When did the receivers agree?", summary: "Both agreed before dawn.")
        let decoy = Self.answer(query: "Why did the mirror fail?", summary: "It lost power.")
        try await withFixture(answers: [decoy, wanted]) { fixture in
            let model = fixture.model
            await model.load()
            await model.replayAnswer(id: "answer:\(UUID().uuidString)")
            XCTAssertNil(model.archiveReplay)
            XCTAssertEqual(model.actionNotice?.tone, .error)
            XCTAssertEqual(model.actionNotice?.message, L10n.string("workspace.search.answerMissing", language: .en))
            model.dismissNotice()

            model.searchText = wanted.query
            await model.searchAll()
            // The index passes a prefixed ID as the route payload; match that
            // payload directly rather than the result's display identity.
            let hit = try XCTUnwrap(model.searchResults.first {
                guard case let .answer(id, _, _, _) = $0 else { return false }
                return id == "answer:\(wanted.id.uuidString)"
            }, "Indexed results: \(model.searchResults.map(\.id))")
            XCTAssertFalse(model.searchResults.contains {
                guard case let .answer(id, _, _, _) = $0 else { return false }
                return id == "answer:\(decoy.id.uuidString)"
            })
            await model.openSearchResult(hit)
            let replay = try XCTUnwrap(model.archiveReplay)
            XCTAssertEqual(replay.id, wanted.id)
            XCTAssertEqual(replay.query, wanted.query)
            XCTAssertEqual(replay.answerDocument().oneLine, "Both agreed before dawn.")
            XCTAssertEqual(replay.answerDocument().sources.map(\.index), [3])
            XCTAssertNil(model.actionNotice)
        }
    }

    func testCorruptArchiveCannotReplayAnAnswer() async throws {
        try await withFixture(corruptArchive: true) { fixture in
            await fixture.model.load()
            let loadError = await fixture.archive.loadError
            XCTAssertNotNil(loadError)
            await fixture.model.replayAnswer(id: "answer:\(UUID().uuidString)")
            XCTAssertNil(fixture.model.archiveReplay)
            XCTAssertEqual(fixture.model.actionNotice?.tone, .error)
            XCTAssertEqual(fixture.model.actionNotice?.message, L10n.string("workspace.search.answerMissing", language: .en))
            let bytes = try Data(contentsOf: fixture.archiveURL)
            XCTAssertEqual(bytes, Data("invalid archive fixture".utf8))
        }
    }

    func testLoadingTransitionsToEmptyAndUnsupportedIndexRemainsReadOnly() async throws {
        try await withFixture(readOnly: true, suspended: true) { fixture in
            let model = fixture.model
            XCTAssertFalse(model.isLoading)
            XCTAssertNil(model.bootstrap)

            let load = Task { await model.load() }
            let deadline = ContinuousClock.now + .seconds(2)
            while !model.isLoading && ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertTrue(model.isLoading)
            XCTAssertNil(model.bootstrap)
            XCTAssertNil(model.detail)
            await fixture.store.resumeBootstrap()
            await load.value

            XCTAssertFalse(model.isLoading)
            XCTAssertTrue(model.visibleSubjects.isEmpty)
            XCTAssertNil(model.selectedSubjectID)
            XCTAssertTrue(model.isReadOnly)
            XCTAssertEqual(model.bootstrap?.issue, .unsupportedVersion)
            let created = await model.createSubject(title: "Must stay empty", aliases: [], seedURL: nil)
            XCTAssertNil(created)
            XCTAssertEqual(model.actionNotice?.message, model.readOnlyMessage)
            XCTAssertTrue(model.visibleSubjects.isEmpty)
        }
    }

    func testRefreshRecoversSubjectsAndDetailAfterReconcileSaveFails() async throws {
        let record = researchTestRecord(
            title: "Recovered weather station", seedURL: nil,
            report: BurstResearch(summary: "The weather station has resumed service.")
        )
        try await withFixture(records: [record], failFirstSave: true) { fixture in
            let model = fixture.model
            await model.load()
            XCTAssertEqual(model.errorMessage, L10n.string("workspace.error.save", language: .en))
            XCTAssertTrue(model.visibleSubjects.isEmpty)
            XCTAssertNil(model.detail)

            // Refresh is the model action used by Retry. The banner itself
            // owns error dismissal; this does not exercise the UI callback.
            await model.refresh()
            let subject = try XCTUnwrap(model.visibleSubjects.first)
            XCTAssertEqual(model.visibleSubjects.count, 1)
            XCTAssertEqual(subject.researchRecordIDs, [record.id])
            XCTAssertEqual(model.selectedSubjectID, subject.id)
            XCTAssertEqual(model.detail?.research?.id, record.id)
            XCTAssertEqual(model.detail?.research?.report?.summary, "The weather station has resumed service.")
        }
    }

    private static func evidence(
        _ id: String, slug: String, quote: String, title: String? = nil, publishedAt: Date? = nil
    ) -> EvidenceItem {
        let url = "https://observatory.example/\(slug)"
        return EvidenceItem(
            id: id, url: url, canonicalURL: url, domain: "observatory.example", title: title ?? "Observation \(id)",
            publishedAt: publishedAt, quote: quote, quoteVerified: true, stance: .supports, tier: .primary,
            syndicationGroup: nil, fetchedAt: .now
        )
    }

    private static func answer(query: String, summary: String) -> AISearchArchiveEntry {
        let source = AISearchSource(
            index: 3, url: "https://observatory.example/records", title: "Observatory release", text: summary
        )
        return AISearchArchiveEntry(
            query: query, scope: .web, origin: .readerSearch, pageTitle: nil, pageURL: nil, providerName: "Fixture",
            answer: AnswerDocument(
                kind: .event, oneLine: summary, blocks: [AnswerBlock(id: 0, heading: "Timing", body: "\(summary) [3]")],
                sources: [source], mode: .web, model: "fixture", thinking: .off, generatedAt: .now, question: query
            )
        )
    }

    private func withFixture(
        subjects: [WorkspaceSubject] = [],
        records: [ResearchRecord] = [],
        answers: [AISearchArchiveEntry] = [],
        corruptArchive: Bool = false,
        readOnly: Bool = false,
        suspended: Bool = false,
        failFirstSave: Bool = false,
        _ body: (WorkspaceFixture) async throws -> Void
    ) async throws {
        // The model remembers its selection and AppSettings writes test
        // preferences, including date-scoped counters at initialization.
        try XCTSkipUnless(TestIsolation.isActive, "Workspace tests require isolated preferences")
        let defaults = TestIsolation.defaults
        guard defaults !== UserDefaults.standard else {
            XCTFail("Workspace tests could not open isolated preferences")
            return
        }
        let selectionKey = "researchWorkspace.selectedSubjectID"
        let keys = [
            selectionKey, "appLanguage", "appTheme", "researchMarkReadOnOpen",
            "todayRefreshCount", "todayAIRequestCount", "todayBurstResearchCount", "statsDayTimestamp",
        ]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        let language = L10n.currentLanguage
        defer {
            for (key, value) in previous { defaults.set(value, forKey: key) }
            L10n.currentLanguage = language
        }
        defaults.removeObject(forKey: selectionKey)
        let fixture = try WorkspaceFixture(
            subjects: subjects, records: records, answers: answers, corruptArchive: corruptArchive,
            readOnly: readOnly, suspended: suspended, failFirstSave: failFirstSave
        )
        XCTAssertEqual(
            fixture.archiveURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
            TestIsolation.root.appendingPathComponent("ResearchWorkspaceSurfaceTests", isDirectory: true).standardizedFileURL
        )
        try await body(fixture)
    }
}

private struct WorkspaceTextRow: Sendable {
    let length: Int
    let bounds: CGRect
    let truncated: Bool

    func isComplete(_ text: String, in region: CGRect) -> Bool {
        length == text.count && !truncated && !bounds.isEmpty && region.contains(bounds)
    }
}

/// Collects native text geometry from the window's real root view. The probe
/// only sees lengths and bounds; it never orders the host window front.
@MainActor
private final class WorkspaceLayoutHost {
    private let host: NSHostingView<AnyView>
    private let window: NSWindow
    private let snapshot: OSAllocatedUnfairLock<[WorkspaceTextRow]>

    init(_ fixture: WorkspaceFixture) {
        let frame = CGRect(x: 0, y: 0, width: 1240, height: 820)
        let snapshot = OSAllocatedUnfairLock(initialState: [WorkspaceTextRow]())
        self.snapshot = snapshot
        host = NSHostingView(rootView: AnyView(
            GeometryReader { proxy in
                ResearchWorkspaceView(model: fixture.model)
                    .environment(fixture.settings)
                    .id(fixture.settings.appLanguage)
                    .onPreferenceChange(Text.LayoutKey.self) { layouts in
                        let rows = layouts.map { layout in
                            let origin = proxy[layout.origin]
                            var length = 0
                            var bounds = CGRect.null
                            for line in layout.layout {
                                length += line.reduce(0) { $0 + $1.characterIndices.count }
                                bounds = bounds.union(line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y))
                            }
                            return WorkspaceTextRow(length: length, bounds: bounds, truncated: layout.layout.isTruncated)
                        }
                        snapshot.withLock { $0 = rows }
                    }
            }
            .frame(width: frame.width, height: frame.height)
        ))
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
    }

    func detach() { window.contentView = nil }

    func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for \(description)")
    }

    func wait(for text: String, in region: CGRect) async throws -> [WorkspaceTextRow] {
        let deadline = ContinuousClock.now + .seconds(2)
        var rows: [WorkspaceTextRow]
        repeat {
            host.layoutSubtreeIfNeeded()
            rows = snapshot.withLock { $0 }
            if rows.contains(where: { $0.isComplete(text, in: region) }) { return rows }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        let matches = rows.filter { $0.length == text.count }
        _ = try XCTUnwrap(
            matches.first { $0.isComplete(text, in: region) },
            "Missing full layout of \(text.count) characters in \(region); same-length rows: \(matches)"
        )
        return rows
    }
}

private extension CGRect {
    static let banner = CGRect(x: 0, y: 0, width: 1240, height: 85)
    static let detailHeader = CGRect(x: 560, y: 0, width: 680, height: 155)
    static let detail = CGRect(x: 560, y: 155, width: 680, height: 665)
}

@MainActor
private struct WorkspaceFixture {
    let settings: AppSettings
    let store: WorkspaceFixtureStore
    let archive: AISearchArchiveStore
    let archiveURL: URL
    let model: ResearchWorkspaceModel

    init(
        subjects: [WorkspaceSubject], records: [ResearchRecord], answers: [AISearchArchiveEntry],
        corruptArchive: Bool, readOnly: Bool, suspended: Bool, failFirstSave: Bool
    ) throws {
        let namespace = TestIsolation.root.appendingPathComponent("ResearchWorkspaceSurfaceTests", isDirectory: true)
        let directory = namespace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        settings = AppSettings(modelService: ProviderModelService(
            fileURL: directory.appendingPathComponent("models.json"),
            transport: { _ in throw URLError(.notConnectedToInternet) }
        ))
        settings.appLanguage = .en
        settings.appTheme = .modern
        settings.researchMarkReadOnOpen = false
        store = WorkspaceFixtureStore(
            subjects: subjects, readOnly: readOnly, suspended: suspended, failFirstSave: failFirstSave
        )
        let research = ResearchFakeStore(records: records)
        let events = NewsEventStore(fileURL: directory.appendingPathComponent("events.json"))
        archiveURL = directory.appendingPathComponent("archive.json")
        if corruptArchive {
            try Data("invalid archive fixture".utf8).write(to: archiveURL)
        } else if !answers.isEmpty {
            // Seed the persisted shape without announcing a real archive write
            // through the process-wide notification center.
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(AISearchArchiveSnapshot(version: 1, entries: answers)).write(to: archiveURL)
        }
        archive = AISearchArchiveStore(persistence: FileAISearchArchivePersistence(fileURL: archiveURL))
        let search = WorkspaceSearchService(
            store: store, index: WorkspaceSearchIndex(fileURL: directory.appendingPathComponent("index.json")),
            researchStore: research, eventStore: events, archiveStore: archive
        )
        let coordinator = ResearchCoordinator(store: research, notifier: { _ in
            XCTFail("A workspace fixture must not send a notification")
        })
        let launcher = WorkspaceResearchLauncher(
            settings: settings, store: store, researchStore: research, eventStore: events, coordinator: coordinator,
            executor: { _, _ in
                XCTFail("A workspace fixture must not execute research")
                return .failure("Unexpected research execution")
            }
        )
        model = ResearchWorkspaceModel(
            orchestrator: NewsOrchestrator(), settings: settings, store: store,
            coordinator: coordinator, launcher: launcher, search: search, researchStore: research,
            eventStore: events, archiveStore: archive
        )
        model.filter = .all
    }
}

private actor WorkspaceFixtureStore: WorkspacePersisting {
    private var topics: [WorkspaceSubject]
    private let readOnly: Bool
    private var suspended: Bool
    private var bootstrapWaiters: [CheckedContinuation<Void, Never>] = []
    private var failFirstSave: Bool
    private var reports: [WorkspaceReportVersion] = []

    init(subjects: [WorkspaceSubject], readOnly: Bool, suspended: Bool, failFirstSave: Bool) {
        topics = subjects
        self.readOnly = readOnly
        self.suspended = suspended
        self.failFirstSave = failFirstSave
    }

    static func topic(_ title: String, records: [ResearchRecord] = []) -> WorkspaceSubject {
        let now = Date()
        return WorkspaceSubject(
            title: title, createdAt: now, updatedAt: now, lastActivityAt: now,
            researchRecordIDs: records.map(\.id)
        )
    }

    func bootstrap() async -> WorkspaceBootstrap {
        if suspended {
            await withCheckedContinuation { bootstrapWaiters.append($0) }
        }
        return WorkspaceBootstrap(subjects: topics, readOnly: readOnly, issue: readOnly ? .unsupportedVersion : nil)
    }

    func resumeBootstrap() {
        suspended = false
        for waiter in bootstrapWaiters { waiter.resume() }
        bootstrapWaiters.removeAll()
    }

    func subjects() -> [WorkspaceSubject] { topics }
    func subject(id: String) -> WorkspaceSubject? { topics.first { $0.id == id } }
    func subject(containingResearchID id: String) -> WorkspaceSubject? {
        topics.first { $0.researchRecordIDs.contains(id) }
    }
    func subject(containingEventID id: String) -> WorkspaceSubject? {
        topics.first { $0.eventIDs.contains(id) }
    }
    func createSubject(
        title: String, aliases: [String], isFollowed: Bool, now: Date
    ) throws -> WorkspaceSubject {
        let topic = WorkspaceSubject(
            title: title, aliases: aliases, createdAt: now, updatedAt: now, lastActivityAt: now, isFollowed: isFollowed
        )
        // Model-level read-only enforcement is what the test exercises.
        topics.append(topic)
        return topic
    }
    func save(_ subject: WorkspaceSubject) throws { throw CocoaError(.featureUnsupported) }
    func saveAll(_ subjects: [WorkspaceSubject]) throws {
        if failFirstSave {
            failFirstSave = false
            throw CocoaError(.fileWriteUnknown)
        }
        topics = subjects
    }
    func updates(subjectID: String) -> [WorkspaceUpdateCandidate] { [] }
    func saveUpdates(_ updates: [WorkspaceUpdateCandidate], for subjectID: String) throws {
        throw CocoaError(.featureUnsupported)
    }
    func versions(recordID: String) -> [WorkspaceReportVersion] { reports.filter { $0.recordID == recordID } }
    func appendVersion(_ version: WorkspaceReportVersion) { reports.append(version) }
    func dataEpoch() -> Int { 0 }
}
