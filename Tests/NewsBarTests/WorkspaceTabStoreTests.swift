import XCTest
@testable import NewsBar

@MainActor
final class WorkspaceTabStoreTests: XCTestCase {
    func testOpeningTwoRequestsCreatesTwoTabsAndActivatesTheNewest() {
        let store = WorkspaceTabStore()
        let first = makeRequest("https://example.com/a")
        let second = makeRequest("https://example.com/b")

        store.openOrActivate(first)
        store.openOrActivate(second)

        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeRequest?.id, second.id)
        XCTAssertTrue(store.model(for: store.tabs[0]).isTabActive == false)
        XCTAssertTrue(store.model(for: store.tabs[1]).isTabActive == true)
    }

    func testReopeningSameRequestActivatesInsteadOfDuplicating() {
        let store = WorkspaceTabStore()
        let first = makeRequest("https://example.com/a")
        let second = makeRequest("https://example.com/b")

        store.openOrActivate(first)
        store.openOrActivate(second)
        store.openOrActivate(first)

        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeRequest?.id, first.id)
        XCTAssertTrue(store.model(for: store.tabs[0]).isTabActive == true)
        XCTAssertTrue(store.model(for: store.tabs[1]).isTabActive == false)
    }

    /// Re-opening an article that is already loaded must hand the existing tab
    /// to the new open: no second WebView, no reload, no lost scroll position.
    func testOpeningAnAlreadyOpenArticleReusesItsTab() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let first = makeRequest("https://example.com/a", epoch: epoch)
        let second = makeRequest("https://example.com/a", epoch: epoch)

        store.openOrActivate(first)
        let model = store.model(for: store.tabs[0])
        store.openOrActivate(second)

        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.activeRequest?.id, first.id)
        XCTAssertTrue(store.model(for: store.tabs[0]) === model)
        XCTAssertTrue(model.isTabActive)
    }

    func testTrackingParametersDoNotCreateASecondTab() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let first = makeRequest("https://example.com/a?utm_source=feed", epoch: epoch)
        let second = makeRequest("https://example.com/a", epoch: epoch)

        store.openOrActivate(first)
        store.openOrActivate(second)

        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.activeRequest?.id, first.id)
    }

    func testPrivateAndStandardSessionsNeverShareATab() {
        let store = WorkspaceTabStore()
        let standard = makeRequest("https://example.com/a")
        let privateRequest = makeRequest("https://example.com/a", privateSession: true)

        store.openOrActivate(standard)
        store.openOrActivate(privateRequest)

        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeRequest?.id, privateRequest.id)
        XCTAssertTrue(store.model(for: store.tabs[0]).isTabActive == false)
        XCTAssertTrue(store.model(for: store.tabs[1]).isTabActive == true)
    }

    func testATabThatNavigatedAwayIsNotReused() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        store.openOrActivate(makeRequest("https://example.com/a", epoch: epoch))
        store.model(for: store.tabs[0]).currentURL = "https://example.com/b"

        store.openOrActivate(makeRequest("https://example.com/a", epoch: epoch))

        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeRequest?.id, store.tabs[1].request.id)
    }

    func testAFailedTabIsNotReused() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        // `loadInitial` rejects the non-HTTPS URL synchronously through
        // `ReaderNavigationPolicy`, so the tab holds a failure without a web view.
        store.openOrActivate(makeRequest("file:///tmp/article", epoch: epoch))
        store.model(for: store.tabs[0]).loadInitial()

        store.openOrActivate(makeRequest("file:///tmp/article", epoch: epoch))

        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeRequest?.id, store.tabs[1].request.id)
    }

    func testReuseActivatesTheBackgroundTab() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let first = makeRequest("https://example.com/a", epoch: epoch)
        let second = makeRequest("https://example.com/b", epoch: epoch)

        store.openOrActivate(first)
        store.openOrActivate(second)
        store.openOrActivate(makeRequest("https://example.com/a", epoch: epoch))

        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeRequest?.id, first.id)
        XCTAssertTrue(store.model(for: store.tabs[0]).isTabActive)
        XCTAssertFalse(store.model(for: store.tabs[1]).isTabActive)
    }

    func testStoppedTabIsNotReused() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        store.openOrActivate(makeRequest("https://example.com/a", epoch: epoch))
        store.model(for: store.tabs[0]).stop()

        store.openOrActivate(makeRequest("https://example.com/a", epoch: epoch))

        XCTAssertEqual(store.tabs.count, 2)
    }

    func testFeedItemAndPlainURLDoNotShareATab() {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let url = "https://example.com/a"
        store.openOrActivate(makeRequest(url, epoch: epoch, item: makeItem(url)))

        store.openOrActivate(makeRequest(url, epoch: epoch))

        XCTAssertEqual(store.tabs.count, 2)
    }

    func testClosingActiveTabSelectsItsNeighbour() {
        let store = WorkspaceTabStore()
        let first = makeRequest("https://example.com/a")
        let second = makeRequest("https://example.com/b")
        store.openOrActivate(first)
        store.openOrActivate(second)

        let next = store.close(store.tabs[1].id)

        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(next?.request.id, first.id)
        XCTAssertEqual(store.activeRequest?.id, first.id)
        XCTAssertTrue(store.model(for: store.tabs[0]).isTabActive == true)
    }

    func testClosingInactiveTabKeepsCurrentSelection() {
        let store = WorkspaceTabStore()
        let first = makeRequest("https://example.com/a")
        let second = makeRequest("https://example.com/b")
        store.openOrActivate(first)
        store.openOrActivate(second)

        let activeBefore = store.activeID
        _ = store.close(store.tabs[0].id)

        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.activeID, activeBefore)
        XCTAssertEqual(store.activeRequest?.id, second.id)
    }

    func testClosingLastTabReturnsToBrowse() {
        let store = WorkspaceTabStore()
        let request = makeRequest("https://example.com/a")
        store.openOrActivate(request)

        let next = store.close(store.tabs[0].id)

        XCTAssertNil(next)
        XCTAssertNil(store.activeID)
        XCTAssertTrue(store.tabs.isEmpty)
    }

    func testDeactivateKeepsTabsButStopsTheReadingClock() {
        let store = WorkspaceTabStore()
        let request = makeRequest("https://example.com/a")
        store.openOrActivate(request)
        let model = store.model(for: store.tabs[0])

        store.deactivate()

        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertNil(store.activeID)
        XCTAssertFalse(model.isTabActive)
    }

    func testTerminateAllClearsTabsAndModels() {
        let store = WorkspaceTabStore()
        store.openOrActivate(makeRequest("https://example.com/a"))
        store.openOrActivate(makeRequest("https://example.com/b"))

        store.terminateAll()

        XCTAssertTrue(store.tabs.isEmpty)
        XCTAssertNil(store.activeID)
        XCTAssertNil(store.activeRequest)
    }

    private func makeRequest(
        _ url: String,
        privateSession: Bool = false,
        epoch: UUID = UUID(),
        item: NewsItem? = nil
    ) -> NewsReaderRequest {
        NewsReaderRequest(
            url: url,
            title: url,
            item: item,
            surface: "test",
            contextID: nil,
            consentEpoch: epoch,
            privateSession: privateSession
        )
    }

    private func makeItem(_ url: String) -> NewsItem {
        NewsItem(title: url, url: url, source: .bilibili)
    }
}
