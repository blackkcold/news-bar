import Foundation

/// Built-in checks for the reader tab takeover rule.
///
/// Each scenario drives the same `WorkspaceTabStore.openOrActivate` the
/// dashboard uses, with one fresh request per open — the shape
/// `NewsNavigationRouter` mints. No window opens, no network request is sent
/// and no store is written.
enum AgentReaderTabs {
    struct Check: Encodable, Sendable {
        let name: String
        let passed: Bool
        let tabs: Int
        let detail: String
    }

    struct Report: Encodable, Sendable {
        let ok: Bool
        let checks: [Check]
    }

    static func run(
        _ arguments: [String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) async -> Int32 {
        if let unknown = arguments.first(where: { $0 != "--json" }) {
            stderr("Unknown option: \(unknown)")
            return 2
        }
        let checks = await MainActor.run { scenarios() }
        let report = Report(ok: checks.allSatisfy(\.passed), checks: checks)
        do {
            stdout(String(decoding: try AgentHeadless.encodeJSON(report), as: UTF8.self))
            return report.ok ? 0 : 1
        } catch {
            stderr("Could not encode result: \(error.localizedDescription)")
            return 1
        }
    }

    // MARK: - Scenarios

    @MainActor
    private static func scenarios() -> [Check] {
        [
            sameArticleReopen(),
            trackingParameters(),
            backgroundTabActivated(),
            privateIsolation(),
            navigatedAwayNotReused(),
            failedTabNotReused(),
        ]
    }

    /// Reopening a loaded article must keep one tab and the same live model,
    /// instead of building a second WebView and reloading the page.
    @MainActor
    private static func sameArticleReopen() -> Check {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let first = request("https://example.com/a", epoch: epoch)
        store.openOrActivate(first)
        let model = store.model(for: store.tabs[0])
        store.openOrActivate(request("https://example.com/a", epoch: epoch))
        let reused = store.tabs.count == 1 && store.model(for: store.tabs[0]) === model
        let passed = reused && store.activeRequest?.id == first.id
        return Check(
            name: "same-article-reopen",
            passed: passed,
            tabs: store.tabs.count,
            detail: passed
                ? "one tab, same model, first request kept"
                : "tabs=\(store.tabs.count) reused=\(reused)"
        )
    }

    /// Tracking parameters must not defeat the match.
    @MainActor
    private static func trackingParameters() -> Check {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        store.openOrActivate(request("https://example.com/a?utm_source=agent&fbclid=1", epoch: epoch))
        store.openOrActivate(request("https://example.com/a", epoch: epoch))
        let passed = store.tabs.count == 1
        return Check(
            name: "tracking-parameters",
            passed: passed,
            tabs: store.tabs.count,
            detail: passed ? "utm/fbclid ignored" : "a second tab was created"
        )
    }

    /// The reused tab may sit behind another one; takeover must activate it
    /// and stop the previously active tab's reading clock.
    @MainActor
    private static func backgroundTabActivated() -> Check {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let first = request("https://example.com/a", epoch: epoch)
        store.openOrActivate(first)
        store.openOrActivate(request("https://example.com/b", epoch: epoch))
        store.openOrActivate(request("https://example.com/a", epoch: epoch))
        let firstModel = store.model(for: store.tabs[0])
        let secondModel = store.model(for: store.tabs[1])
        let passed = store.tabs.count == 2
            && store.activeRequest?.id == first.id
            && firstModel.isTabActive
            && !secondModel.isTabActive
        return Check(
            name: "background-tab-activated",
            passed: passed,
            tabs: store.tabs.count,
            detail: passed ? "existing background tab became active" : "active tab did not change"
        )
    }

    /// Private and standard reading must never share a tab.
    @MainActor
    private static func privateIsolation() -> Check {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        store.openOrActivate(request("https://example.com/a", epoch: epoch))
        store.openOrActivate(request("https://example.com/a", privateSession: true, epoch: epoch))
        let passed = store.tabs.count == 2 && store.tabs[1].request.privateSession
        return Check(
            name: "private-isolation",
            passed: passed,
            tabs: store.tabs.count,
            detail: passed ? "private and standard requests kept apart" : "privacy modes shared a tab"
        )
    }

    /// A tab that navigated to another document must not be handed over.
    @MainActor
    private static func navigatedAwayNotReused() -> Check {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        store.openOrActivate(request("https://example.com/a", epoch: epoch))
        store.model(for: store.tabs[0]).currentURL = "https://example.com/b"
        store.openOrActivate(request("https://example.com/a", epoch: epoch))
        let passed = store.tabs.count == 2
        return Check(
            name: "navigated-away-not-reused",
            passed: passed,
            tabs: store.tabs.count,
            detail: passed ? "tab showing another document was left alone" : "a navigated tab was handed over"
        )
    }

    /// A failed page has no loaded content to take over.
    @MainActor
    private static func failedTabNotReused() -> Check {
        let store = WorkspaceTabStore()
        let epoch = UUID()
        let url = "file:///tmp/newsbar-agent-reader-tabs"
        store.openOrActivate(request(url, epoch: epoch))
        store.model(for: store.tabs[0]).loadInitial()
        store.openOrActivate(request(url, epoch: epoch))
        let passed = store.tabs.count == 2
        return Check(
            name: "failed-tab-not-reused",
            passed: passed,
            tabs: store.tabs.count,
            detail: passed ? "failed tab was left alone" : "a failed tab was handed over"
        )
    }

    @MainActor
    private static func request(
        _ url: String,
        privateSession: Bool = false,
        epoch: UUID = UUID()
    ) -> NewsReaderRequest {
        NewsReaderRequest(
            url: url,
            title: url,
            item: nil,
            surface: "agent",
            contextID: nil,
            consentEpoch: epoch,
            privateSession: privateSession
        )
    }
}
