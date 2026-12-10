import Foundation
import Network
import SwiftUI
import UserNotifications
import os

/// What the dashboard actually renders for Weibo: the unread badge, whether a
/// following surface exists, and the newest posts for the sidebar card.
///
/// The dashboard used to read `WeiboMonitorSnapshot` directly, so every poll
/// that only refreshed `lastTickAt`/`nextCheckAt`/per-account bookkeeping
/// re-rendered the whole window and re-sorted the following feed. This value
/// type is recomputed per refreshed snapshot and published only when one of
/// these fields really changed.
struct WeiboDashboardSummary: Equatable, Sendable {
    var unreadCount = 0
    var hasAccounts = false
    var isEnabled = false
    /// Newest posts, newest first, collapsed posts omitted.
    var recentEntries: [FollowingPostEntry] = []
    /// Same list without the relevance filter, for the sidebar's wide card.
    var recentEntriesIncludingCollapsed: [FollowingPostEntry] = []
}

/// The main-actor facade the SwiftUI layers use. The service stays an actor;
/// this object mirrors its latest snapshot and serializes user actions.
@MainActor
@Observable
final class WeiboMonitorViewModel {
    private static let logger = Logger(subsystem: "com.newsbar.app", category: "weibo-monitor")
    /// The sidebar card shows at most this many posts; the projection never
    /// keeps more than that.
    private static let dashboardRecentLimit = 5
    private let settings: AppSettings
    private let service: WeiboMonitorService
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.newsbar.app.weibo-monitor.network")
    private var changeObserver: NSObjectProtocol?
    private var activityToken: NSObjectProtocol?
    private var isOnline = true
    private var isStarted = false
    private var relevanceDeciders: [any WeiboRelevanceDeciding] = []
    private var relevanceDeciderSignature: String?

    private(set) var snapshot: WeiboMonitorSnapshot = .empty
    /// Dashboard-only projection of `snapshot`. Keeping it separate means tick
    /// metadata cannot invalidate the dashboard.
    private(set) var dashboard = WeiboDashboardSummary()
    private(set) var isWorking = false
    private(set) var isAdding = false
    private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    /// Comment threads share the same first-party session as the feed. The
    /// reader asks this controller to load only the post that is open.
    let comments: WeiboCommentController
    var actionError: String?

    init(
        settings: AppSettings,
        service: WeiboMonitorService? = nil,
        commentFetcher: (any WeiboCommentFetching)? = nil,
        commentCache: WeiboCommentCache? = nil
    ) {
        self.settings = settings
        let resolvedCommentFetcher: any WeiboCommentFetching
        if let service {
            self.service = service
            resolvedCommentFetcher = commentFetcher ?? WeiboUserFeedService()
        } else {
            let store = WeiboMonitorStore()
            // One network service for both boundaries: comments reuse the
            // same session policy, headers and risk classifier as the feed.
            let feed = WeiboUserFeedService()
            self.service = WeiboMonitorService(
                store: store,
                feed: feed,
                notifier: WeiboNotificationAdapter(),
                authAlertRecorder: { [weak settings] date in
                    await MainActor.run {
                        settings?.weiboMonitorAuthAlertAt = date
                    }
                }
            )
            resolvedCommentFetcher = commentFetcher ?? feed
        }
        self.comments = WeiboCommentController(
            fetcher: resolvedCommentFetcher,
            cache: commentCache ?? WeiboCommentCache()
        )

        changeObserver = NotificationCenter.default.addObserver(
            forName: .weiboMonitorChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.refresh()
            }
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.isOnline = path.status == .satisfied
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    deinit {
        pathMonitor.cancel()
    }

    // MARK: - Lifecycle

    func start() async {
        guard !isStarted else { return }
        isStarted = true
        let config = WeiboMonitorConfig.from(settings)
        await service.start(now: Date(), config: config)
        updateActivity(enabled: config.enabled)
        await refreshNotificationStatus()
        await refresh()
    }

    func stop() {
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
        pathMonitor.cancel()
        if let changeObserver {
            NotificationCenter.default.removeObserver(changeObserver)
            self.changeObserver = nil
        }
    }

    func tick(now: Date = Date()) async {
        if !isStarted {
            await start()
        }
        let config = WeiboMonitorConfig.from(settings)
        updateActivity(enabled: config.enabled)
        let credentials = await loadCredentials()
        await service.tick(
            now: now,
            config: config,
            credentials: credentials,
            isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isOnline: isOnline,
            relevanceDeciders: resolveRelevanceDeciders()
        )
        await refresh()
    }

    func handleWake(now: Date = Date()) async {
        await service.handleWake(now: now)
        await tick(now: now)
    }

    func refresh() async {
        let latest = await service.snapshot()
        let previous = snapshot
        // Assigning an equal value would still invalidate every observer.
        if previous != latest {
            snapshot = latest
        }
        refreshDashboard(
            from: latest,
            feedChanged: previous.users != latest.users
                || previous.postsByUID != latest.postsByUID
        )
    }

    /// Projects the snapshot down to what the dashboard shows. The badge and
    /// the account flags are cheap; the two card lists are rebuilt only when the
    /// joined accounts or posts changed, so a tick that refreshed schedule
    /// metadata neither re-sorts the feed nor republishes the summary.
    private func refreshDashboard(from snapshot: WeiboMonitorSnapshot, feedChanged: Bool) {
        var summary = dashboard
        summary.unreadCount = snapshot.unreadCount
        summary.isEnabled = snapshot.isEnabled
        summary.hasAccounts = !snapshot.users.isEmpty
        if feedChanged {
            if summary.hasAccounts {
                let contents = FollowingFeedModel.contents(
                    snapshot: snapshot,
                    query: FollowingFeedQuery(filter: .all, includeCollapsed: true)
                )
                let limit = Self.dashboardRecentLimit
                summary.recentEntriesIncludingCollapsed = Array(contents.entries.prefix(limit))
                summary.recentEntries = Array(
                    contents.entries.filter { !$0.post.isCollapsedByRelevance }.prefix(limit)
                )
            } else {
                summary.recentEntries = []
                summary.recentEntriesIncludingCollapsed = []
            }
        }
        if summary != dashboard {
            dashboard = summary
        }
    }

    func refreshNotificationStatus() async {
        // The XCTest host has no app bundle; asking UserNotifications for its
        // status there raises. The rendering tests still need the rest of the
        // page, so use a benign value in tests.
        if TestIsolation.isActive {
            notificationStatus = .authorized
            return
        }
        notificationStatus = await NotificationService.authorizationStatus()
        if notificationStatus == .denied {
            Self.logger.notice("authorizationDenied")
        }
    }

    // MARK: - Account actions

    @discardableResult
    func addUser(
        input: String,
        priority: WeiboMonitorPriority = .p1,
        notifyMode: WeiboNotifyMode? = nil
    ) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        isAdding = true
        defer {
            isWorking = false
            isAdding = false
        }
        do {
            _ = try await service.addUser(
                input: input,
                priority: priority,
                notifyMode: notifyMode,
                now: Date()
            )
            actionError = nil
            await tick()
            return true
        } catch let error as WeiboMonitorAddError {
            actionError = L10n.string(
                error == .duplicate ? "weibo.accounts.addDuplicate" : "weibo.accounts.addInvalid",
                language: settings.appLanguage
            )
            return false
        } catch {
            actionError = error.localizedDescription
            return false
        }
    }

    func removeUser(_ uid: String) async {
        await run { [self] in await self.service.removeUser(uid: uid, now: Date()) }
    }

    func setPriority(_ uid: String, priority: WeiboMonitorPriority) async {
        await run { [self] in await self.service.setPriority(uid: uid, priority: priority, now: Date()) }
    }

    func setNotifyMode(_ uid: String, mode: WeiboNotifyMode) async {
        await run { [self] in await self.service.setNotifyMode(uid: uid, mode: mode, now: Date()) }
    }

    func setRelevanceMode(_ uid: String, mode: WeiboRelevanceMode?) async {
        await run { [self] in
            await self.service.setRelevanceMode(uid: uid, mode: mode, now: Date())
        }
    }

    func setEnabled(_ uid: String, enabled: Bool) async {
        await run { [self] in await self.service.setEnabled(uid: uid, enabled: enabled, now: Date()) }
    }

    func checkNow(_ uid: String) async {
        await run { [self] in await self.service.checkNow(uid: uid, now: Date()) }
        await tick()
    }

    func checkAll() async {
        await run { [self] in await self.service.checkAll(now: Date()) }
        await tick()
    }

    func mute(_ uid: String, for duration: TimeInterval = 3600) async {
        let until = Date().addingTimeInterval(duration)
        await run { [self] in await self.service.mute(uid: uid, until: until, now: Date()) }
    }

    func resumeUser(_ uid: String) async {
        await run { [self] in await self.service.resumeUser(uid: uid, now: Date()) }
        await tick()
    }

    func pauseAll(for duration: TimeInterval = 3600) async {
        let until = Date().addingTimeInterval(duration)
        await run { [self] in await self.service.pauseAll(until: until, now: Date()) }
    }

    func resumeAll() async {
        await run { [self] in await self.service.resumeAll(now: Date()) }
        await tick()
    }

    func markRead(mid: String, uid: String? = nil) async {
        await run { [self] in await self.service.markRead(mid: mid, now: Date()) }
    }

    func markAllRead() async {
        await run { [self] in await self.service.markAllRead(now: Date()) }
    }

    func clearGap(uid: String? = nil) async {
        await run { [self] in await self.service.clearGap(uid: uid, now: Date()) }
    }

    func persistNow() async {
        await service.persistNow(now: Date())
    }

    // MARK: - Navigation

    func openLogin() {
        NewsNavigationRouter.shared.open(
            url: "https://weibo.com",
            title: "微博",
            item: nil,
            surface: "weiboLogin"
        )
    }

    func openPost(_ post: WeiboPost) {
        Task { await markRead(mid: post.mid, uid: post.uid) }
        NotificationCenter.default.post(name: .openWeiboFollowFeed, object: nil)
        NewsNavigationRouter.shared.open(
            url: post.url,
            title: post.screenName,
            item: nil,
            surface: "weiboFollowing"
        )
    }

    /// Loads the selected post's first comment page. `force` is used by the
    /// retry and refresh controls and bypasses the auto-load preference.
    func loadComments(for post: WeiboPost, force: Bool = false) async {
        guard settings.weiboCommentsAutoLoad || force else { return }
        let credentials = await loadCredentials()
        await comments.load(post: post, credentials: credentials, force: force)
    }

    func loadMoreComments(for post: WeiboPost) async {
        let credentials = await loadCredentials()
        await comments.loadMore(post: post, credentials: credentials)
    }

    /// User-initiated writes are gated twice: the setting must be on and the
    /// cookie snapshot must actually allow writes. No hidden write path.
    func toggleCommentLike(_ comment: WeiboComment, in post: WeiboPost) async {
        guard settings.weiboCommentInteractionsEnabled else { return }
        let credentials = await loadCredentials()
        await comments.toggleLike(mid: post.mid, comment: comment, credentials: credentials)
    }

    func sendCommentReply(_ text: String, to post: WeiboPost) async {
        guard settings.weiboCommentInteractionsEnabled else { return }
        let credentials = await loadCredentials()
        await comments.sendReply(mid: post.mid, text: text, credentials: credentials)
    }

    func openNotificationSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Helpers

    private func run(_ action: @escaping @MainActor () async -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        await action()
        actionError = nil
        await refresh()
    }

    /// Clients are rebuilt only when the relevant settings change, so a toggle
    /// takes effect on the next tick instead of requiring an app restart.
    private func resolveRelevanceDeciders() -> [any WeiboRelevanceDeciding] {
        let enabled = settings.weiboMonitorRelevanceAICorrection
            && settings.weiboMonitorRelevancePrivacyAckAt != nil
        let preferLocal = settings.weiboMonitorRelevancePreferLocal
        let signature = "\(enabled)-\(preferLocal)"
        if relevanceDeciderSignature == signature {
            return relevanceDeciders
        }
        relevanceDeciderSignature = signature
        guard enabled else {
            relevanceDeciders = []
            return []
        }
        var deciders: [any WeiboRelevanceDeciding] = []
        if preferLocal {
            deciders.append(WeiboSystemOneClient.ollamaLocal())
            deciders.append(WeiboSystemOneClient.openCodeFree())
        } else {
            deciders.append(WeiboSystemOneClient.openCodeFree())
            deciders.append(WeiboSystemOneClient.ollamaLocal())
        }
        relevanceDeciders = deciders
        return deciders
    }

    private func loadCredentials() async -> WeiboCredentials {
        let desktop = await BrowserDataController.shared.cookiesForInjection(host: "weibo.com")
        let mobile = await BrowserDataController.shared.cookiesForInjection(host: "m.weibo.cn")
        let desktopHeader = Self.cookieHeader(from: desktop)
        let mobileHeader = Self.cookieHeader(from: mobile)
        return WeiboCredentials(
            desktopCookieHeader: desktopHeader,
            mobileCookieHeader: mobileHeader,
            hasDesktopLogin: desktop.contains { $0.name == "SUB" && !$0.value.isEmpty },
            hasMobileLogin: mobile.contains { $0.name == "SUB" && !$0.value.isEmpty }
        )
    }

    private static func cookieHeader(from cookies: [HTTPCookie]) -> String? {
        guard !cookies.isEmpty else { return nil }
        let fields = HTTPCookie.requestHeaderFields(with: cookies)
        return fields["Cookie"]
    }

    private func updateActivity(enabled: Bool) {
        if enabled, activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.background],
                reason: "Weibo monitor polling"
            )
        } else if !enabled, let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
    }

    /// The notification delegate runs outside the main actor. It only needs a
    /// lock-protected boolean, not the whole view model.
    static func setFeedVisible(_ visible: Bool) {
        WeiboFeedPresence.setVisible(visible)
    }
}

private let weiboFeedPresenceLock = NSLock()
private struct WeiboFeedPresenceState {
    var isVisible = false
    var isAppActive = true
}
private var weiboFeedPresenceState = WeiboFeedPresenceState()

enum WeiboFeedPresence {
    static var isVisible: Bool {
        weiboFeedPresenceLock.lock()
        defer { weiboFeedPresenceLock.unlock() }
        return weiboFeedPresenceState.isVisible
    }

    static var isAppActive: Bool {
        weiboFeedPresenceLock.lock()
        defer { weiboFeedPresenceLock.unlock() }
        return weiboFeedPresenceState.isAppActive
    }

    static func setVisible(_ visible: Bool) {
        weiboFeedPresenceLock.lock()
        weiboFeedPresenceState.isVisible = visible
        weiboFeedPresenceLock.unlock()
    }

    static func setAppActive(_ active: Bool) {
        weiboFeedPresenceLock.lock()
        weiboFeedPresenceState.isAppActive = active
        weiboFeedPresenceLock.unlock()
    }
}
