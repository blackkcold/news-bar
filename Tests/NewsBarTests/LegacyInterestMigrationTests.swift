import Foundation
import XCTest
@testable import NewsBar

final class LegacyInterestMigrationTests: XCTestCase {
    private let feed = "https://migration-fixture.example/feed"
    private let firstURL = "https://migration-fixture.example/story?id=17&utm_source=old#top"
    private let secondURL = "https://migration-fixture.example/story?id=17"
    private let date = Date(timeIntervalSince1970: 1_799_000_000)
    private let epoch = UUID(uuidString: "A0B0C0D0-0000-4000-8000-000000000012")!
    private let reading = UUID(uuidString: "A0B0C0D0-0000-4000-8000-000000000011")!
    private let contentID = "f8d384a0638e79d24da817cbded9ae98a18ad59bbf12860424b75ef386241e47"
    private let firstID = "111afaab0e8a7ca02ce7b59d4c0ab90f56b692c308ffec9bb8360824fe054a38"
    private let secondID = "67372f9afe1c4224da02f65b3f7942e607c773ec7b84866afe396cb3fa52fb45"

    /// This is a real SQLite database written by the released v3.15.0 code,
    /// not a state encoded by the candidate. See Fixtures/LegacyInterest/README.md.
    func testReleasedInterestDocumentLoadsAndRetainsStateAfterSave() async throws {
        let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/LegacyInterest/v3.15.0.sqlite")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsBarLegacyInterest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("interest.sqlite")
        try FileManager.default.copyItem(at: fixtureURL, to: file)

        let store = LocalInterestStore(fileURL: file)
        var loaded = try await store.load()
        XCTAssertEqual(loaded.revision, 1)
        let article = try checkReleasedFields(loaded, extraFeedback: false)
        let existingEventIDs = loaded.events.map(\.id)
        let existingFeedbackIDs = loaded.feedbacks.map(\.id)

        // Exercise the ordinary save path after loading legacy data, not just
        // the Codable initializer. Fixed time avoids pruning archival fixtures;
        // do not create a time-zone-dependent profile signal key.
        let newFeedbackID = loaded.feedback(item: article, kind: .lessLikeSource,
                                            now: date.addingTimeInterval(10))
        loaded.revision += 1
        try await store.save(loaded)
        let reopened = try await LocalInterestStore(fileURL: file).load()
        XCTAssertEqual(reopened.revision, 2)
        _ = try checkReleasedFields(reopened, extraFeedback: true)
        XCTAssertEqual(reopened.events.map(\.id), existingEventIDs)
        XCTAssertEqual(reopened.feedbacks.map(\.id), existingFeedbackIDs + [newFeedbackID])
    }

    @discardableResult
    private func checkReleasedFields(_ state: LocalInterestState, extraFeedback: Bool) throws -> NewsItem {
        XCTAssertEqual(state.schemaVersion, 1)
        XCTAssertEqual(state.consentEpoch, epoch)
        XCTAssertTrue(state.learningEnabled)
        XCTAssertFalse(state.learningPaused)
        XCTAssertEqual(state.contents.count, 3)
        XCTAssertEqual(ContentIdentity.id(for: firstURL), contentID)
        XCTAssertEqual(ContentIdentity.id(for: secondURL), contentID)
        let source = NewsSource.rss(name: "Synthetic RSS", url: feed)
        XCTAssertEqual(NewsItem(title: "Synthetic story", url: firstURL, source: source,
                                identity: "fixture-guid-1").id, firstID)
        XCTAssertEqual(NewsItem(title: "Synthetic story", url: secondURL, source: source,
                                identity: "fixture-guid-2").id, secondID)
        let record = try XCTUnwrap(state.contents[contentID])
        let article = record.item
        XCTAssertEqual(record.aliases, Set([firstID, secondID]))
        XCTAssertEqual(record.clusterID, ContentIdentity.cluster(for: article))
        XCTAssertEqual(record.firstSeen, date)
        XCTAssertEqual(record.lastSeen, date.addingTimeInterval(1))
        XCTAssertEqual(article.id, secondID)
        XCTAssertEqual(article.source, source)
        XCTAssertEqual(article.source.id, feed)
        XCTAssertEqual(article.source.displayName, "Synthetic RSS")
        XCTAssertFalse(article.source.isBuiltIn)
        XCTAssertEqual(article.readerURL, secondURL)
        XCTAssertEqual(article.excerpt, "Synthetic excerpt")
        XCTAssertEqual(article.publishedAt, date.addingTimeInterval(-3600))
        let weibo = try XCTUnwrap(state.contents[ContentIdentity.id(for: "https://migration-fixture.example/trend")]?.item)
        let bili = try XCTUnwrap(state.contents[ContentIdentity.id(for: "https://migration-fixture.example/video")]?.item)
        XCTAssertEqual(weibo.id, "b723ff3c719ac66eae786ec7abad660fb9a7f35e859096e04178845f4535294c")
        XCTAssertEqual(bili.id, "bcb5d84caa5054de23b47394355e4ddad72badd4241bf2f2f092a1c49b587bc0")
        XCTAssertEqual(weibo.source, .weibo)
        XCTAssertEqual(bili.source, .bilibili)
        XCTAssertEqual(state.events.map(\.kind), [.impression, .opened, .qualifiedRead])
        XCTAssertTrue(state.events.allSatisfy { $0.contentID == contentID && $0.epoch == epoch })
        let qualified = try XCTUnwrap(state.events.last)
        XCTAssertEqual(qualified.readerSessionID, reading)
        XCTAssertEqual(qualified.policyVersion, "ranking-v2")
        XCTAssertEqual(state.evidence(for: contentID), 1)
        XCTAssertEqual(state.profileSignals.count, 1)
        XCTAssertEqual(state.profileSignals.values.first?.strength, 1)
        XCTAssertEqual(state.profileVersion, extraFeedback ? 6 : 5)
        XCTAssertEqual(state.readingSessions.count, 1)
        let session = try XCTUnwrap(state.readingSessions.first)
        XCTAssertEqual(session.id, reading)
        XCTAssertEqual(session.epoch, epoch)
        XCTAssertEqual(session.newsItemID, secondID)
        XCTAssertEqual(session.contentID, contentID)
        XCTAssertEqual(session.activeSeconds, 47)
        XCTAssertEqual(session.scrollCoverage, 0.75)
        XCTAssertTrue(session.articleAdapted)
        XCTAssertEqual(session.terminalState, .engaged)
        XCTAssertEqual(state.feedbacks.map(\.kind),
                       [.bookmark, .muteSource, .followTopic] + (extraFeedback ? [.lessLikeSource] : []))
        let bookmark = try XCTUnwrap(state.feedbacks.first(where: { $0.kind == .bookmark }))
        let mute = try XCTUnwrap(state.feedbacks.first(where: { $0.kind == .muteSource }))
        let follow = try XCTUnwrap(state.feedbacks.first(where: { $0.kind == .followTopic }))
        XCTAssertEqual(bookmark.scopeKey, "content:" + contentID)
        XCTAssertTrue(bookmark.participatesInProfile)
        XCTAssertEqual(mute.scopeKey, "source:weibo")
        XCTAssertTrue(state.isBlocked(weibo))
        XCTAssertFalse(state.isBlocked(bili))
        XCTAssertFalse(state.isBlocked(article))
        XCTAssertEqual(follow.scopeKey, "topic:synthetic ai")
        XCTAssertEqual(follow.topic, "Synthetic AI")
        XCTAssertEqual(state.followedTopics, ["Synthetic AI"])
        XCTAssertEqual(state.research.artifacts[contentID]?.summary, "Synthetic legacy report")
        XCTAssertEqual(state.research.artifacts[contentID]?.timeline.first?.title, "Synthetic timeline")
        XCTAssertEqual(state.archiveStartedAt, date)
        XCTAssertEqual(state.archiveUpdatedAt, date.addingTimeInterval(1))
        return article
    }
}
