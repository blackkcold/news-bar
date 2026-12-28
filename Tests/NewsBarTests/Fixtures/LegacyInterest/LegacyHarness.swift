import Foundation

// Uses production NewsItem/NewsSource/LocalInterestState/LocalInterestStore.
@main struct LegacyHarness {
    static let feed = "https://migration-fixture.example/feed"
    static let firstURL = "https://migration-fixture.example/story?id=17&utm_source=old#top"
    static let secondURL = "https://migration-fixture.example/story?id=17"
    static let when = Date(timeIntervalSince1970: 1_799_000_000)
    static let batch = UUID(uuidString: "A0B0C0D0-0000-4000-8000-000000000010")!
    static let reading = UUID(uuidString: "A0B0C0D0-0000-4000-8000-000000000011")!
    static let epoch = UUID(uuidString: "A0B0C0D0-0000-4000-8000-000000000012")!

    static func rss(_ title: String, url: String, guid: String) -> NewsItem {
        NewsItem(title: title, url: url, source: .rss(name: "Synthetic RSS", url: feed),
                 rank: 2, excerpt: "Synthetic excerpt", publishedAt: when.addingTimeInterval(-3600),
                 readerURL: secondURL, identity: guid)
    }
    static func makeItems() -> (NewsItem, NewsItem, NewsItem, NewsItem) {
        (rss("Synthetic story", url: firstURL, guid: "fixture-guid-1"),
         rss("Synthetic story", url: secondURL, guid: "fixture-guid-2"),
         NewsItem(title: "Synthetic trend", url: "https://migration-fixture.example/trend", source: .weibo),
         NewsItem(title: "Synthetic video", url: "https://migration-fixture.example/video", source: .bilibili))
    }
    static func check(_ s: LocalInterestState, rewritten: Bool) {
        let (a, b, weibo, bili) = makeItems()
        let content = ContentIdentity.id(for: firstURL)
        precondition(s.schemaVersion == 1 && s.revision == (rewritten ? 2 : 1))
        precondition(s.consentEpoch == epoch && s.learningEnabled && !s.learningPaused)
        precondition(a.id != b.id && content == ContentIdentity.id(for: secondURL))
        precondition(s.contents.count == 3)
        let record = s.contents[content]!
        precondition(record.item.id == b.id && record.aliases == Set([a.id, b.id]))
        precondition(record.clusterID == ContentIdentity.cluster(for: b))
        precondition(record.firstSeen == when && record.lastSeen == when.addingTimeInterval(1))
        precondition(record.item.source == .rss(name: "Synthetic RSS", url: feed) && record.item.source.id == feed)
        precondition(!record.item.source.isBuiltIn && record.item.source.displayName == "Synthetic RSS")
        precondition(record.item.excerpt == "Synthetic excerpt" && record.item.readerURL == secondURL)
        precondition(s.contents[ContentIdentity.id(for: weibo.url)]?.item.id == weibo.id)
        precondition(s.contents[ContentIdentity.id(for: bili.url)]?.item.id == bili.id)
        precondition(s.events.map { $0.kind } == ([.impression, .opened, .qualifiedRead] + (rewritten ? [.deepRead] : [])))
        precondition(s.events.allSatisfy { $0.contentID == content && $0.epoch == epoch })
        precondition(s.events[2].readerSessionID == reading && s.events[2].policyVersion == "ranking-v2")
        precondition(s.evidence(for: content) == (rewritten ? 1.5 : 1))
        precondition(s.profileSignals.count == 1 && s.profileSignals.values.first?.strength == (rewritten ? 1.5 : 1))
        precondition(s.readingSessions.count == 1)
        let r = s.readingSessions[0]
        precondition(r.id == reading && r.newsItemID == b.id && r.contentID == content && r.epoch == epoch)
        precondition(r.activeSeconds == 47 && r.scrollCoverage == 0.75 && r.articleAdapted && r.terminalState == .engaged)
        precondition(s.feedbacks.map { $0.kind } == ([.bookmark, .muteSource, .followTopic] + (rewritten ? [.lessLikeSource] : [])))
        precondition(s.feedbacks[0].scopeKey == "content:" + content && s.feedbacks[0].participatesInProfile)
        precondition(s.feedbacks[1].scopeKey == "source:weibo" && s.isBlocked(weibo) && !s.isBlocked(bili))
        precondition(s.feedbacks[2].topic == "Synthetic AI" && s.feedbacks[2].scopeKey == "topic:synthetic ai")
        precondition(s.followedTopics == ["Synthetic AI"])
        precondition(s.research.artifacts[content]?.summary == "Synthetic legacy report")
        precondition(s.archiveStartedAt == when && s.archiveUpdatedAt == when.addingTimeInterval(1))
        print("Verified revision \(s.revision), articles \(a.id) / \(b.id), content \(content), RSS \(feed), events \(s.events.count), reading \(s.readingSessions.count), feedback \(s.feedbacks.count), research \(s.research.artifacts.count)")
    }
    static func main() async throws {
        TestIsolation.activate()
        let args = CommandLine.arguments
        precondition(args.count == 3)
        let path = URL(fileURLWithPath: args[2])
        let store = LocalInterestStore(fileURL: path)
        if args[1] == "generate" {
            var s = try await store.load()
            let (a, b, weibo, bili) = makeItems()
            s.consentEpoch = epoch
            s.revision = 1
            s.learningEnabled = true
            s.ingest([a, weibo, bili], now: when)
            s.ingest([b], now: when.addingTimeInterval(1))
            precondition(s.record(item: b, kind: .impression, epoch: epoch, sessionID: batch, now: when.addingTimeInterval(2), surface: "dashboardRSS", contextID: "fixture", position: 0))
            precondition(s.record(item: b, kind: .opened, epoch: epoch, sessionID: batch, now: when.addingTimeInterval(3), surface: "dashboardRSS"))
            precondition(s.record(item: b, kind: .qualifiedRead, epoch: epoch, sessionID: batch, now: when.addingTimeInterval(4), surface: "dashboardRSS", readerSessionID: reading, policyVersion: "ranking-v2"))
            let content = ContentIdentity.id(for: b.url)
            precondition(s.recordSession(ReadingSessionRecord(id: reading, epoch: epoch, newsItemID: b.id, contentID: content, surface: "dashboardRSS", contextID: "fixture", endedAt: when.addingTimeInterval(5), activeSeconds: 47, scrollCoverage: 0.75, articleAdapted: true, terminalState: .engaged)))
            _ = s.feedback(item: b, kind: .bookmark, now: when.addingTimeInterval(6))
            _ = s.feedback(item: weibo, kind: .muteSource, now: when.addingTimeInterval(7))
            _ = s.feedback(item: b, kind: .followTopic, topic: "Synthetic AI", now: when.addingTimeInterval(8))
            s.followedTopics = ["Synthetic AI"]
            s.research.artifacts[content] = BurstResearch(summary: "Synthetic legacy report", overview: "Fixture only", timeline: [TimelineNode(date: "2027-01-03", title: "Synthetic timeline", detail: "No network")], sources: [secondURL], generatedAt: when)
            s.research.updatedAt = when
            try await store.reset(s)
            check(try await LocalInterestStore(fileURL: path).load(), rewritten: false)
        } else if args[1] == "rewrite" {
            var s = try await store.load()
            check(s, rewritten: false)
            let (_, b, _, _) = makeItems()
            precondition(s.record(item: b, kind: .deepRead, epoch: epoch, sessionID: batch, now: when.addingTimeInterval(9)))
            _ = s.feedback(item: b, kind: .lessLikeSource, now: when.addingTimeInterval(10))
            s.revision += 1
            try await store.save(s)
            check(try await LocalInterestStore(fileURL: path).load(), rewritten: true)
        } else {
            check(try await store.load(), rewritten: true)
        }
    }
}
