import XCTest
@testable import NewsBar

@MainActor
final class QuickSearchPresentationTests: XCTestCase {
    func testReadStateKeepsUnknownDistinctFromUnread() {
        XCTAssertEqual(QuickSearchReadState(isRead: true), .read)
        XCTAssertEqual(QuickSearchReadState(isRead: false), .unread)
        XCTAssertEqual(QuickSearchReadState(isRead: nil), .unknown)
    }

    func testArchiveRowUsesArchiveTimeAndNoInventedReadState() throws {
        let entry = archiveEntry(query: "needle question", summary: "needle answer")
        let model = QuickSearchModel()

        model.searchLocal(
            query: "needle",
            newsItems: [],
            readingHistory: [],
            archiveEntries: [entry]
        )

        let result = try XCTUnwrap(model.localResults.first { result in
            if case .archive = result { return true }
            return false
        })
        let presentation = try XCTUnwrap(model.presentation(for: result))

        XCTAssertEqual(presentation.dateKind, .archived)
        XCTAssertEqual(presentation.publishedAt, entry.createdAt)
        XCTAssertEqual(presentation.readState, .unknown)
    }

    func testHistoryRowUsesLastVisitAsAVisitedDate() throws {
        let openedAt = Date(timeIntervalSince1970: 1_770_000_000)
        let history = historyEntry(title: "Needle history", url: "https://history.example/needle", lastOpenedAt: openedAt)
        let model = QuickSearchModel()

        model.searchLocal(
            query: "needle",
            newsItems: [],
            readingHistory: [history],
            archiveEntries: []
        )

        let result = try XCTUnwrap(model.localResults.first { result in
            if case .readerHistory = result { return true }
            return false
        })
        let presentation = try XCTUnwrap(model.presentation(for: result))

        XCTAssertEqual(presentation.dateKind, .visited)
        XCTAssertEqual(presentation.publishedAt, openedAt)
        XCTAssertEqual(presentation.readState, .read)
    }

    func testNewsReadStateFollowsRealHistoryIdentity() throws {
        let readNews = NewsItem(
            title: "Needle read story",
            url: "https://news.example/needle-read?utm_source=feed",
            source: .weibo
        )
        let unreadNews = NewsItem(
            title: "Needle unread story",
            url: "https://news.example/needle-unread",
            source: .weibo
        )
        let history = historyEntry(
            title: "Needle read story",
            url: "https://news.example/needle-read",
            lastOpenedAt: Date()
        )
        let model = QuickSearchModel()

        model.searchLocal(
            query: "needle",
            newsItems: [readNews, unreadNews],
            readingHistory: [history],
            archiveEntries: []
        )

        let readResult = try XCTUnwrap(model.localResults.first { result in
            guard case .news(let item) = result else { return false }
            return item.url == readNews.url
        })
        let unreadResult = try XCTUnwrap(model.localResults.first { result in
            guard case .news(let item) = result else { return false }
            return item.url == unreadNews.url
        })

        XCTAssertEqual(model.presentation(for: readResult)?.readState, .read)
        XCTAssertEqual(model.presentation(for: unreadResult)?.readState, .unread)
    }

    func testNewsWithoutPublisherDateHasNoDateKind() throws {
        let news = NewsItem(title: "Needle undated", url: "https://news.example/undated", source: .weibo)
        let model = QuickSearchModel()

        model.searchLocal(query: "needle", newsItems: [news], readingHistory: [], archiveEntries: [])

        let result = try XCTUnwrap(model.localResults.first { result in
            if case .news = result { return true }
            return false
        })
        let presentation = try XCTUnwrap(model.presentation(for: result))

        XCTAssertNil(presentation.publishedAt)
        XCTAssertNil(presentation.dateKind)
    }

    func testWorkspaceReportDateIsGeneratedNotPublished() throws {
        let generatedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let report = WorkspaceSearchResult.report(
            recordID: "record-1",
            subjectID: "subject-1",
            title: "Needle report",
            snippet: "Needle body",
            generatedAt: generatedAt
        )
        let metadata = WorkspaceSearchResultMetadata(
            resultID: report.id,
            snippet: "Needle body",
            sourceName: "research.report",
            publishedAt: generatedAt,
            isRead: nil,
            quality: .allTerms,
            identityKey: "report:record-1"
        )
        let model = QuickSearchModel()

        model.searchLocal(
            query: "needle",
            newsItems: [],
            readingHistory: [],
            archiveEntries: [],
            workspaceResults: [report],
            workspaceMetadata: [report.id: metadata]
        )

        let result = try XCTUnwrap(model.localResults.first { result in
            if case .workspace = result { return true }
            return false
        })
        let presentation = try XCTUnwrap(model.presentation(for: result))

        XCTAssertEqual(presentation.dateKind, .generated)
        XCTAssertEqual(presentation.publishedAt, generatedAt)
        XCTAssertEqual(presentation.readState, .unknown)
    }

    func testDateLabelsStateWhichFactTheDateRepresents() {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let kinds: [QuickSearchDateKind] = [.published, .visited, .archived, .generated]
        let labels = kinds.map { kind in
            QuickSearchContent.dateLabel(date, kind: kind, language: .en)
        }

        XCTAssertEqual(Set(labels).count, kinds.count)
        XCTAssertFalse(labels.contains { $0.contains("reader.quickSearch") })
    }

    func testWebFailureGuidancePointsToSettingsOnlyForCredentialFailures() {
        XCTAssertEqual(
            QuickSearchWebFailureGuidance.forFailures([
                SearchProviderFailure(provider: .tavily, reason: .missingKey)
            ]),
            .settings
        )
        XCTAssertEqual(
            QuickSearchWebFailureGuidance.forFailures([
                SearchProviderFailure(provider: .tavily, reason: .timeout),
                SearchProviderFailure(provider: .brave, reason: .rateLimited)
            ]),
            .retry
        )
        XCTAssertEqual(
            QuickSearchWebFailureGuidance.forFailures([
                SearchProviderFailure(provider: .tavily, reason: .timeout),
                SearchProviderFailure(provider: .exa, reason: .authRejected)
            ]),
            .settings
        )
        XCTAssertEqual(QuickSearchWebFailureGuidance.forFailures([]), .retry)
    }

    func testSpentBudgetIsNotPresentedAsRetryable() {
        XCTAssertEqual(
            QuickSearchWebFailureGuidance.forFailures([
                SearchProviderFailure(provider: nil, reason: .budgetExhausted)
            ]),
            .budget
        )
        XCTAssertEqual(
            QuickSearchWebFailureGuidance.forFailures([
                SearchProviderFailure(provider: .tavily, reason: .timeout),
                SearchProviderFailure(provider: .brave, reason: .automaticDailyCap)
            ]),
            .budget
        )
        // A credential problem is the actionable fix even when the budget also
        // stopped the search.
        XCTAssertEqual(
            QuickSearchWebFailureGuidance.forFailures([
                SearchProviderFailure(provider: nil, reason: .budgetExhausted),
                SearchProviderFailure(provider: .tavily, reason: .missingKey)
            ]),
            .settings
        )
    }
}

private func historyEntry(
    title: String,
    url: String,
    lastOpenedAt: Date
) -> ReaderHistoryEntry {
    ReaderHistoryEntry(
        id: UUID(),
        url: url,
        canonicalURL: ContentIdentity.canonicalURL(url),
        title: title,
        host: URL(string: url)?.host ?? "",
        firstOpenedAt: lastOpenedAt,
        lastOpenedAt: lastOpenedAt,
        visitCount: 1
    )
}

private func archiveEntry(query: String, summary: String) -> AISearchArchiveEntry {
    AISearchArchiveEntry(
        query: query,
        scope: .web,
        origin: .readerSearch,
        pageTitle: "Archive page",
        pageURL: "https://archive.example/article",
        providerName: "Test provider",
        answer: AnswerDocument(
            kind: .term,
            oneLine: summary,
            blocks: [],
            sources: [],
            mode: .web,
            model: "test-model",
            thinking: .medium,
            generatedAt: Date(),
            question: nil
        )
    )
}
