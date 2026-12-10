import XCTest
@testable import NewsBar

/// Regression cover for the P1 background no-op work:
///
/// * a tick that finds nothing to do must not ask the store to rewrite events,
/// * tracking state and budget must be handed to the store as one write,
/// * a diagnostics-only record change must not post the workspace reconcile
///   signal that `NewsEventStore.commit` gates on.
@MainActor
final class EventTickNoOpWriteTests: XCTestCase {
    func testStableDisabledTickStopsWritingEvents() async throws {
        let now = Date()
        let settings = AppSettings()
        settings.newsEventMonitoringEnabled = false
        let store = TickCountingEventStore(events: [
            NewsEvent(
                id: "tick-fixture-a",
                title: "Fixture event A",
                eventDescription: "Stable fixture state.",
                subjectAliases: [],
                firstSeenAt: now,
                lastEvidenceAt: now
            ),
            NewsEvent(
                id: "tick-fixture-b",
                title: "Fixture event B",
                eventDescription: "Stable fixture state.",
                subjectAliases: [],
                firstSeenAt: now,
                lastEvidenceAt: now
            ),
        ])
        let controller = NewsEventController(
            settings: settings,
            store: store,
            tracker: IdleEventTracker()
        )

        await controller.recoverAndTick(now: now, sources: [])
        let afterFirst = await store.counts()
        await controller.recoverAndTick(now: now, sources: [])
        let afterSecond = await store.counts()

        XCTAssertGreaterThan(
            afterFirst.upserts, 0,
            "the first tick normalizes the fixtures once"
        )
        XCTAssertEqual(
            afterSecond.upserts, afterFirst.upserts,
            "a tick that changed nothing must not rewrite whole events"
        )
        XCTAssertEqual(
            afterSecond.separateTrackingWrites, 0,
            "tracking state and budget must never travel as two separate writes"
        )
        XCTAssertGreaterThan(
            afterSecond.combinedTrackingWrites, 0,
            "the tick reports metadata through the combined write"
        )
        XCTAssertEqual(
            afterSecond.combinedTrackingWrites, afterFirst.combinedTrackingWrites,
            "a stable tick keeps the same metadata hand-off instead of adding writes"
        )
    }

    func testContentGateKeepsDiagnosticsSilent() {
        let now = Date()
        let base = NewsEvent(
            id: "tick-fixture",
            title: "Fixture event",
            eventDescription: "Stable fixture state.",
            subjectAliases: ["Fixture"],
            firstSeenAt: now,
            lastEvidenceAt: now
        )

        var diagnosticsOnly = base
        diagnosticsOnly.nextCheckAt = now.addingTimeInterval(600)
        diagnosticsOnly.lastCheckedAt = now
        diagnosticsOnly.trackingStatus = .failed
        diagnosticsOnly.trackingMessage = "RSS 检查失败；due 保留。"
        diagnosticsOnly.followupIndex = 3
        diagnosticsOnly.provisionalCandidateExpiredAt = now
        diagnosticsOnly.expiresAt = now.addingTimeInterval(3_600)
        diagnosticsOnly.lastMajorProgressAt = now
        diagnosticsOnly.notificationEligibility = .insufficientPublishers
        diagnosticsOnly.notificationMessage = "通知去重键已持久化，系统投递结果待确认。"
        diagnosticsOnly.notificationKeys = ["news-event-key"]
        diagnosticsOnly.lastNotifiedAt = now
        diagnosticsOnly.lastNotifiedFingerprint = "fingerprint"

        XCTAssertFalse(
            NewsEventStore.contentChanged(
                from: [base.id: base],
                to: [diagnosticsOnly.id: diagnosticsOnly]
            ),
            "schedule, dedupe and diagnostic text must not trigger a workspace reconcile"
        )

        var contentChange = base
        contentChange.title = "Fixture event with new evidence"
        XCTAssertTrue(
            NewsEventStore.contentChanged(
                from: [base.id: base],
                to: [contentChange.id: contentChange]
            ),
            "searchable text changes must still notify"
        )

        var lifecycleChange = base
        lifecycleChange.lifecycle = .expired
        XCTAssertTrue(
            NewsEventStore.contentChanged(
                from: [base.id: base],
                to: [lifecycleChange.id: lifecycleChange]
            ),
            "an event leaving the visible set changes what consumers can read"
        )

        XCTAssertTrue(
            NewsEventStore.contentChanged(from: [base.id: base], to: [:]),
            "a removed event must notify"
        )
        XCTAssertTrue(
            NewsEventStore.contentChanged(from: [:], to: [base.id: base]),
            "a first durable write must notify"
        )
        XCTAssertFalse(
            NewsEventStore.contentChanged(from: nil, to: [:]),
            "an empty first write has nothing to announce"
        )
    }
}

/// Counts the persistence calls the controller makes. The counters record
/// intent, so a store that would skip an unchanged value cannot mask a
/// controller that still asks for the write.
private actor TickCountingEventStore: NewsEventPersisting {
    struct Counts {
        var upserts = 0
        var combinedTrackingWrites = 0
        var separateTrackingWrites = 0
    }

    private var stored: [String: NewsEvent]
    private var budget = NewsEventBudgetSnapshot()
    private var tally = Counts()

    init(events: [NewsEvent]) {
        stored = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
    }

    func counts() -> Counts { tally }

    func events() async throws -> [NewsEvent] { Array(stored.values) }

    func event(id: String) async throws -> NewsEvent? { stored[id] }

    func upsert(_ event: NewsEvent) async throws {
        tally.upserts += 1
        stored[event.id] = event
    }

    func claimNotification(eventID: String, key: String, at: Date) async throws -> Bool {
        false
    }

    func feedCursor(for sourceID: String) async throws -> NewsEventFeedCursor? { nil }

    func saveFeedCursor(_ cursor: NewsEventFeedCursor) async throws {}

    func trackingAttempts(since start: Date) async throws -> [Date] { [] }

    func recordTrackingAttempt(at date: Date) async throws {}

    func trackingState() async throws -> NewsEventTrackingState { .idle }

    func saveTrackingState(_ state: NewsEventTrackingState) async throws {
        tally.separateTrackingWrites += 1
    }

    func budgetSnapshot() async throws -> NewsEventBudgetSnapshot { budget }

    func saveBudgetSnapshot(_ snapshotValue: NewsEventBudgetSnapshot) async throws {
        tally.separateTrackingWrites += 1
        budget = snapshotValue
    }

    func saveTracking(status: NewsEventTrackingState, budget: NewsEventBudgetSnapshot) async throws {
        tally.combinedTrackingWrites += 1
        self.budget = budget
    }

    func prune(
        now: Date,
        maximumEvents: Int,
        terminalRetention: TimeInterval
    ) async throws -> NewsEventPruneResult {
        NewsEventPruneResult(deletedEventIDs: [], capacityLimited: false)
    }
}

private actor IdleEventTracker: NewsEventTracking {
    private let budget = NewsEventBudgetSnapshot()

    func tick(now: Date, sources: [NewsSource]) async -> NewsEventTrackingResult {
        result()
    }

    func recover(now: Date, sources: [NewsSource]) async -> NewsEventTrackingResult {
        result()
    }

    func budgetSnapshot(now: Date) async throws -> NewsEventBudgetSnapshot { budget }

    func checkFeed(_ source: NewsSource, now: Date) async -> NewsEventSharedFeedCheck {
        .pending(budget: budget, reason: "fixture")
    }

    func acknowledgeFeedCheck(sourceID: String, outcome: NewsEventFeedAck) async {}

    private func result() -> NewsEventTrackingResult {
        NewsEventTrackingResult(
            state: .idle,
            evidence: [],
            budgetSnapshot: budget,
            checkedEventIDs: [],
            pendingEventIDs: [],
            message: nil
        )
    }
}
