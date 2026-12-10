import AppKit
import Foundation
import Observation
import os
import WebKit

private let readerCookieLogger = Logger(subsystem: "com.newsbar.app", category: "ReaderCookie")

/// Fragment-only navigation and tracking-parameter rewrites stay in the same
/// document. The reader model (reading history) and the rail (when to close)
/// must answer this the same way.
enum ReaderDocumentIdentity {
    static func isSameDocument(_ old: String, _ new: String) -> Bool {
        guard !old.isEmpty, !new.isEmpty else { return false }
        return ContentIdentity.canonicalURL(old) == ContentIdentity.canonicalURL(new)
    }
}

@MainActor
enum ReaderRuleListCache {
    private static let identifier = "newsbar-local-resource-policy-v1"
    private static var cached: WKContentRuleList?
    private static var inFlight: Task<WKContentRuleList?, Never>?

    static func prewarm() async {
        _ = await rules()
    }

    static func rules() async -> WKContentRuleList? {
        if let cached { return cached }
        if let inFlight { return await inFlight.value }
        let task = Task { () -> WKContentRuleList? in
            do {
                return try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: identifier,
                    encodedContentRuleList: ReaderNavigationPolicy.resourceRules
                )
            } catch {
                return nil
            }
        }
        inFlight = task
        let list = await task.value
        inFlight = nil
        if let list { cached = list }
        return list
    }
}

@MainActor
@Observable
final class NewsReaderModel: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKHTTPCookieStoreObserver {
    struct SessionOptions: Equatable {
        var cookieMemoryEnabled = false
        var historyEnabled = false
    }

    /// A right-click on selected page text. The view owns presentation; the
    /// model only reports what the user selected.
    struct SelectionExplainRequest: Identifiable, Equatable {
        let id = UUID()
        let text: String
    }

    let request: NewsReaderRequest
    private(set) var webView: WKWebView?
    var loading = true
    private(set) var failure: ReaderFailure?
    var errorMessage: String? { failure?.message(language: L10n.currentLanguage) }
    var canRetry: Bool { failure?.canRetry ?? true }
    var canOpenExternally: Bool {
        guard ReaderNavigationPolicy.allowedURL(currentURL) != nil else { return false }
        if failure == .privateDestination { return blockedByFakeIPPolicy }
        return true
    }
    private(set) var progress: Double = 0
    private(set) var pageTitle: String
    private(set) var notice: ReaderFailure?
    private(set) var selectionExplainRequest: SelectionExplainRequest?
    /// Reader mode is a native re-layout of the current page. It is cleared on
    /// every navigation and on close, so a stale article can never be shown for
    /// a different URL.
    private(set) var readerModeDocument: ReaderModeDocument?
    private(set) var isReaderModeActive = false
    private(set) var isReaderModeExtracting = false
    private(set) var readerModeNotice: String?
    /// Effective page scale for the web view. `1` is the site's actual size.
    private(set) var pageZoom: CGFloat = 1
    private(set) var zoomMode: ReaderZoomMode = .fit
    /// True when the page still overflows at the minimum readable scale, so the
    /// reader must offer its native layout instead of pretending the page fits.
    private(set) var isPageWidthConstrained = false
    private(set) var widthFitNoticeDismissed = false
    @ObservationIgnored private var readerViewportWidth: CGFloat = 0
    @ObservationIgnored private var naturalContentWidth: CGFloat?
    @ObservationIgnored private var zoomTask: Task<Void, Never>?
    /// Reading position carried across a layout change that reflows the page
    /// (docking the rail, changing zoom). macOS WKWebView exposes no public
    /// scroll view, so the ratio comes from one page script round-trip taken
    /// before the change. The ratio, not the pixel offset, survives a new
    /// column width.
    private struct ReadingAnchorState {
        let ratio: Double
        let maxOffset: CGFloat
        let documentURL: String
        let capturedAt: TimeInterval
    }
    @ObservationIgnored private var pendingReadingAnchor: ReadingAnchorState?
    @ObservationIgnored private var pendingAnchorCapture: Task<ReadingAnchorState?, Never>?
    @ObservationIgnored private var pendingAnchorCaptureToken = 0
    @ObservationIgnored private var anchorHoldToken = 0
    @ObservationIgnored private var readingAnchorTask: Task<Void, Never>?
    @ObservationIgnored private var anchorScrollMonitor: Any?
    private let readerModeExtractor = ReaderModeExtractor()
    var currentURL: String
    var canGoBack = false
    var canGoForward = false
    private var evidence = ReaderEvidence()
    private var openAttribution = OpenAttribution()
    private var documentAttribution = DocumentAttribution()
    private var loaded = false
    private var attributed = false
    private var adapted = false
    private var nonce = UUID().uuidString
    /// Fixed for the reader session. The user script survives navigations, so a
    /// per-navigation nonce would reject the first link the reader follows.
    private let selectionToken = UUID().uuidString
    private var timer: Timer?
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var lastMessageAt: TimeInterval = 0
    private var stopped = false
    /// A stopped session can never load again; a tab holding one must not be
    /// handed to a later open.
    var isStopped: Bool { stopped }
    private var sessionOptions = SessionOptions()
    /// Set only for a document the user explicitly opened from search or a
    /// citation. Its successful main-frame load is a real reading history
    /// entry even though it is not attributed to the original item. Ordinary
    /// links, forms, back/forward and popups keep the original behavior and
    /// never arm this.
    private struct HistoryNavigationIntent {
        let id: UUID
        let url: String
        var sawServerRedirect = false
    }
    private var historyIntent: HistoryNavigationIntent?
    private var recordedHistoryKeys: Set<String> = []
    private var observingCookieStore: WKHTTPCookieStore?
    private var cookieCaptureTask: Task<Void, Never>?
    private var cookieSessionEpoch: ReaderCookieCaptureEpoch?
    private var cookieSiteSessionEpochs: [String: ReaderCookieCaptureEpoch] = [:]
    private var terminalState = ReadingTerminalState.unknown
    private var suspended = false
    /// Only the selected workspace tab may accrue reading time or emit an
    /// "opened" event. Background tabs keep their WebView and page state; they
    /// simply stop the evidence clock.
    private(set) var isTabActive = true
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var urlObserver: NSKeyValueObservation?
    private var progressObserver: NSKeyValueObservation?
    private var backObserver: NSKeyValueObservation?
    private var forwardObserver: NSKeyValueObservation?
    private let world = WKContentWorld.world(name: "NewsBarAggregateMetrics")
    private let proxyController: ReaderProxyController
    private var proxySession: ReaderProxySession?
    private var networkRevision: UUID
    private let destinationResolver: @Sendable (URL) async -> ReaderNavigationPolicy.DestinationResolution
    private let browserDataControllerOverride: BrowserDataController?
    private var browserDataController: BrowserDataController {
        browserDataControllerOverride ?? .shared
    }
    /// The failure came from a Fake-IP destination that automatic mode did not
    /// accept. Only that case may offer the browser escape hatch; real private
    /// destinations keep the previous no-external-open behavior.
    private(set) var blockedByFakeIPPolicy = false

    var usesTrustedProxy: Bool { proxySession != nil }
    private var networkContextIsCurrent: Bool {
        guard networkRevision == proxyController.revision else { return false }
        if let proxySession { return proxyController.isCurrent(proxySession) }
        return proxyController.mode == .strict
    }

    convenience init(request: NewsReaderRequest) {
        self.init(request: request, proxyController: .shared)
    }

    init(
        request: NewsReaderRequest,
        proxyController: ReaderProxyController,
        destinationResolver: @escaping @Sendable (URL) async -> ReaderNavigationPolicy.DestinationResolution = {
            await ReaderNavigationPolicy.resolveDestination($0)
        },
        browserDataController: BrowserDataController? = nil
    ) {
        self.request = request
        self.proxyController = proxyController
        self.networkRevision = proxyController.revision
        self.destinationResolver = destinationResolver
        self.browserDataControllerOverride = browserDataController
        currentURL = request.url
        pageTitle = request.title
        super.init()
    }

    func start(options: SessionOptions? = nil) async {
        guard webView == nil, !stopped else { return }
        ReaderSessionRegistry.register(self)
        if let options { sessionOptions = options }
        blockedByFakeIPPolicy = false
        networkRevision = proxyController.revision
        do { proxySession = try proxyController.authorizedSession() }
        catch { fail(.proxyTrustRequired); return }
        if sessionOptions.cookieMemoryEnabled, !request.privateSession, cookieSessionEpoch == nil {
            cookieSessionEpoch = browserDataController.cookieCaptureEpoch
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let proxySession { configuration.websiteDataStore.proxyConfigurations = [proxySession.configuration] }
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        guard let rules = await ReaderRuleListCache.rules() else {
            loading = false
            failure = .safetyRulesUnavailable
            return
        }
        configuration.userContentController.add(rules)
        guard !stopped else { return }
        guard networkContextIsCurrent else { fail(.proxyTrustRequired); return }
        configuration.userContentController.add(self, contentWorld: world, name: "aggregate")
        configuration.userContentController.add(self, contentWorld: world, name: "selectionMenu")
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.selectionMenuScript(token: selectionToken),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: world
            )
        )
        // Give the opening transition a chance to paint before WebKit's
        // synchronous construction and first layout land on the main thread.
        try? await Task.sleep(for: .milliseconds(50))
        guard !stopped else { return }
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.customUserAgent = ReaderUserAgent.value()
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        webView = web
        readerModeExtractor.attach(to: web, world: world)
        progressObserver = web.observe(\.estimatedProgress, options: [.new]) { [weak self] web, _ in
            let value = web.estimatedProgress
            Task { @MainActor [weak self] in self?.progress = value }
        }
        backObserver = web.observe(\.canGoBack, options: [.new]) { [weak self] web, _ in
            let value = web.canGoBack
            Task { @MainActor [weak self] in self?.canGoBack = value }
        }
        forwardObserver = web.observe(\.canGoForward, options: [.new]) { [weak self] web, _ in
            let value = web.canGoForward
            Task { @MainActor [weak self] in self?.canGoForward = value }
        }
        urlObserver = web.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentURL = self.webView?.url?.absoluteString ?? self.request.url
                if ContentIdentity.canonicalURL(self.currentURL) != ContentIdentity.canonicalURL(self.request.url) {
                    // Includes SPA history changes: never attribute another document to the original item.
                    self.attributed = false
                    self.loaded = false
                    // A pushState navigation swaps the document without a
                    // provisional navigation, so the previous page's zoom
                    // would otherwise survive into the new route.
                    self.resetPageWidthFit()
                    self.scheduleWidthFit(forceMeasurement: true)
                }
            }
        }
        if sessionOptions.cookieMemoryEnabled, !request.privateSession {
            let hosts = ReaderCookieSiteScope.injectionHosts(for: request.url)
            if !hosts.isEmpty {
                await browserDataController.prepare()
                let cookies = await browserDataController.cookiesForInjection(hosts: hosts)
                let cookieStore = web.configuration.websiteDataStore.httpCookieStore
                await injectCookies(cookies, into: cookieStore)
                guard !stopped else { return }
                #if DEBUG
                await verifyInjectedCookies(cookies, in: cookieStore, host: hosts.joined(separator: ","))
                #endif
                cookieStore.add(self)
                observingCookieStore = cookieStore
            }
        }
        guard !stopped, networkContextIsCurrent else { return }
        installLifecycleObservers()
        if isTabActive { startTimerIfNeeded() }
        loadInitial()
    }

    func setTabActive(_ active: Bool) {
        guard isTabActive != active else { return }
        isTabActive = active
        if active {
            lastTick = ProcessInfo.processInfo.systemUptime
            startTimerIfNeeded()
            recordOpenIfNeeded()
            recordHistoryIfNeeded()
            tick()
            if sessionOptions.cookieMemoryEnabled, !request.privateSession {
                Task { _ = await self.captureCurrentSite() }
            }
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil, !stopped, isTabActive else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    private func recordOpenIfNeeded() {
        guard isTabActive,
              openAttribution.shouldRecordLoaded(
                  attributed: attributed,
                  privateSession: request.privateSession
              ),
              let item = request.item else { return }
        InterestController.shared.record(
            item,
            kind: .opened,
            epoch: request.consentEpoch,
            sessionID: request.id,
            surface: request.surface,
            contextID: request.contextID,
            position: request.position,
            readerSessionID: request.id,
            policyVersion: request.policyVersion,
            profileVersion: request.profileVersion
        )
    }

    func stop(terminal: ReadingTerminalState? = nil) {
        guard !stopped else { return }
        tick(final: true)
        discardPendingReadingAnchor()
        cookieCaptureTask?.cancel()
        cookieCaptureTask = nil
        observingCookieStore?.remove(self)
        observingCookieStore = nil
        if sessionOptions.cookieMemoryEnabled, !request.privateSession,
           let host = currentHost,
           let site = ReaderCookieSiteScope.site(for: host),
           let epoch = cookieSiteSessionEpochs[site] ?? cookieSessionEpoch,
           let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore {
            let title = pageTitle
            let allowEmptyRemoval = isLogoutDestination
            let controller = browserDataController
            Task {
                let cookies = await cookieStore.allCookies()
                let count = await controller.capture(
                    cookies: cookies, host: host, title: title,
                    allowEmptyRemoval: allowEmptyRemoval, epoch: epoch
                )
                readerCookieLogger.debug("capture host=\(host, privacy: .public) cookies=\(cookies.count, privacy: .public) stored=\(count, privacy: .public) reason=stop")
            }
        }
        if let item = request.item, !request.privateSession {
            let finalState = terminal ?? (evidence.signal(articleAdapted: adapted) == .qualifiedRead || evidence.signal(articleAdapted: adapted) == .deepRead ? .engaged : terminalState)
            InterestController.shared.recordSession(ReadingSessionRecord(id: request.id, epoch: request.consentEpoch,
                newsItemID: item.id, contentID: ContentIdentity.id(for: item.url), surface: request.surface, contextID: request.contextID,
                endedAt: Date(), activeSeconds: evidence.activeSeconds, scrollCoverage: evidence.scrollCoverage,
                articleAdapted: adapted, terminalState: finalState))
        }
        stopped = true
        timer?.invalidate()
        timer = nil
        zoomTask?.cancel()
        zoomTask = nil
        observers.forEach { $0.0.removeObserver($0.1) }
        observers = []
        urlObserver?.invalidate()
        progressObserver?.invalidate()
        backObserver?.invalidate()
        forwardObserver?.invalidate()
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "aggregate", contentWorld: world)
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "selectionMenu", contentWorld: world)
        readerModeExtractor.detach()
        readerModeDocument = nil
        isReaderModeActive = false
        isReaderModeExtracting = false
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        ReaderSessionRegistry.unregister(self)
        webView = nil // ephemeral cookies/data are released with the session
    }

    func loadInitial() {
        guard let url = ReaderNavigationPolicy.allowedURL(request.url) else {
            fail(.unsupportedURL, kind: .blocked)
            return
        }
        blockedByFakeIPPolicy = false
        failure = nil
        webView?.load(URLRequest(url: url))
    }

    func reload() {
        guard canRetry, !stopped else { return }
        blockedByFakeIPPolicy = false
        failure = nil
        notice = nil
        loading = true
        if webView == nil { Task { await start() } }
        else if webView?.url == nil { loadInitial() }
        else { webView?.reload() }
    }

    func dismissNotice() { notice = nil }

    // MARK: - Reader mode

    /// Extracts the current document into a native re-layout. Failure never
    /// blanks the reader: the web view stays visible and one line explains why.
    func toggleReaderMode() async {
        if isReaderModeActive {
            exitReaderMode()
            return
        }
        guard !isReaderModeExtracting, !loading, loaded, webView?.url != nil else { return }
        isReaderModeExtracting = true
        readerModeNotice = nil
        let extraction = await readerModeExtractor.extract()
        isReaderModeExtracting = false
        if let document = extraction.document {
            readerModeDocument = document
            isReaderModeActive = true
        } else {
            readerModeDocument = nil
            isReaderModeActive = false
            readerModeNotice = (extraction.error ?? .tooShort).message(language: L10n.currentLanguage)
        }
    }

    func exitReaderMode() {
        readerModeDocument = nil
        isReaderModeActive = false
        isReaderModeExtracting = false
        readerModeNotice = nil
    }

    func dismissReaderModeNotice() { readerModeNotice = nil }

    // MARK: - Page width fit

    private func resetPageWidthFit() {
        zoomTask?.cancel()
        zoomTask = nil
        naturalContentWidth = nil
        isPageWidthConstrained = false
        widthFitNoticeDismissed = false
        if let webView, abs(webView.pageZoom - 1) > 0.001 {
            webView.pageZoom = 1
        }
        pageZoom = 1
    }

    /// The mode is persisted in `AppSettings`; the model only applies it.
    func setZoomMode(_ mode: ReaderZoomMode) {
        if zoomMode != mode {
            // A zoom change reflows the document; hold the reading position
            // first, then let the fit path apply it once layout settles.
            captureReadingAnchor()
            zoomMode = mode
            naturalContentWidth = nil
            isPageWidthConstrained = false
            widthFitNoticeDismissed = false
            zoomTask?.cancel()
            zoomTask = nil
            applyZoom(ReaderZoomPolicy.scale(for: mode))
            restoreReadingAnchorSoon()
        }
        guard mode == .fit, webView != nil else { return }
        scheduleWidthFit(forceMeasurement: naturalContentWidth == nil)
    }

    /// The SwiftUI reader pane reports its real width. The model never reads a
    /// stale frame from the web view, which can lag a splitter commit.
    func updateReaderViewportWidth(_ width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        guard abs(width - readerViewportWidth) > 0.5 else { return }
        readerViewportWidth = width
        guard zoomMode == .fit, webView != nil else {
            // A fixed zoom still reflows when the column changes. The fit path
            // restores the anchor itself; every other mode restores here.
            if webView != nil { restoreReadingAnchorSoon() }
            return
        }
        scheduleWidthFit(forceMeasurement: naturalContentWidth == nil)
    }

    func dismissWidthFitNotice() {
        widthFitNoticeDismissed = true
    }

    // MARK: - Reading anchor

    private static let readingAnchorCaptureScript = """
    (() => {
      const doc = document.documentElement;
      const body = document.body;
      const height = Math.max(
        doc ? doc.scrollHeight : 0,
        body ? body.scrollHeight : 0
      );
      return JSON.stringify({ y: window.scrollY, h: height, vh: window.innerHeight });
    })()
    """

    private static let readingAnchorHeightScript = """
    (() => {
      const doc = document.documentElement;
      const body = document.body;
      const height = Math.max(
        doc ? doc.scrollHeight : 0,
        body ? body.scrollHeight : 0
      );
      return JSON.stringify({ h: height, vh: window.innerHeight });
    })()
    """

    /// Remembers the reading position before the reader changes the column
    /// width. Called from the user action, before the SwiftUI layout change, so
    /// the script is queued while the old geometry is still on screen.
    func captureReadingAnchor() {
        guard !isReaderModeActive, loaded, failure == nil, let webView else {
            discardPendingReadingAnchor()
            return
        }
        // A new hold replaces any unfinished restore from an earlier action.
        readingAnchorTask?.cancel()
        readingAnchorTask = nil
        pendingReadingAnchor = nil
        anchorHoldToken &+= 1
        pendingAnchorCaptureToken = anchorHoldToken
        let script = Self.readingAnchorCaptureScript
        let documentURL = currentURL
        beginAnchorScrollMonitor()
        pendingAnchorCapture = Task { @MainActor [weak webView] in
            guard let webView else { return nil }
            guard let value = try? await webView.evaluateJavaScript(script),
                  let raw = value as? String,
                  let object = Self.anchorObject(from: raw),
                  let y = object["y"] as? NSNumber,
                  let h = object["h"] as? NSNumber,
                  let vh = object["vh"] as? NSNumber else { return nil }
            let maxOffset = max(0, h.doubleValue - vh.doubleValue)
            guard maxOffset > 1 else { return nil }
            return ReadingAnchorState(
                ratio: min(1, max(0, y.doubleValue / maxOffset)),
                maxOffset: CGFloat(maxOffset),
                documentURL: documentURL,
                capturedAt: ProcessInfo.processInfo.systemUptime
            )
        }
    }

    /// Applies a held ratio once the reflow has settled. A short bounded retry
    /// covers a slow layout without fighting the reader for the page.
    func restoreReadingAnchorSoon() {
        guard let capture = pendingAnchorCapture else { return }
        let token = pendingAnchorCaptureToken
        pendingAnchorCapture = nil
        readingAnchorTask?.cancel()
        readingAnchorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let anchor = await capture.value else {
                self.discardIfCurrentAnchorHold(token)
                return
            }
            guard Task.isCancelled == false, self.anchorHoldToken == token else {
                self.discardIfCurrentAnchorHold(token)
                return
            }
            self.pendingReadingAnchor = anchor
            for delay in [140, 200, 300, 420] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, self.anchorHoldToken == token else { return }
                if await self.applyHeldReadingAnchor() { return }
            }
            self.discardIfCurrentAnchorHold(token)
        }
    }

    /// A discard from a user scroll or navigation bumps the token, so a late
    /// capture result can never install an anchor behind it.
    private func discardIfCurrentAnchorHold(_ token: Int) {
        guard anchorHoldToken == token else { return }
        discardPendingReadingAnchor()
    }

    /// The reader scrolled or navigated on its own. A pending restore would
    /// move the page under the user, so it is dropped instead of forced.
    func discardPendingReadingAnchor() {
        anchorHoldToken &+= 1
        pendingAnchorCapture = nil
        pendingReadingAnchor = nil
        readingAnchorTask?.cancel()
        readingAnchorTask = nil
        removeAnchorScrollMonitor()
    }

    /// Watches only the moment a dock/zoom hold is pending, and only scrolls
    /// that land on the article. Scrolling the rail or another surface leaves
    /// the hold alone.
    private func beginAnchorScrollMonitor() {
        guard anchorScrollMonitor == nil else { return }
        anchorScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.isScrollInsideReader(event) else { return event }
            self.discardPendingReadingAnchor()
            return event
        }
    }

    private func removeAnchorScrollMonitor() {
        if let anchorScrollMonitor {
            NSEvent.removeMonitor(anchorScrollMonitor)
            self.anchorScrollMonitor = nil
        }
    }

    private func isScrollInsideReader(_ event: NSEvent) -> Bool {
        guard let webView, let window = webView.window, event.window === window else { return false }
        let point = webView.convert(event.locationInWindow, from: nil)
        return webView.bounds.contains(point)
    }

    /// Native reader mode has its own layout and no anchor hook, so the rail
    /// stays an overlay there instead of squeezing the page.
    var canDockAuxiliaryRail: Bool {
        guard webView != nil else { return true }
        return loaded && failure == nil && !isReaderModeActive
    }

    /// Returns `false` only while the page still reports its old height, so
    /// the caller can retry. A page that reflowed to the same height leaves the
    /// scroll position untouched.
    private func applyHeldReadingAnchor() async -> Bool {
        guard let anchor = pendingReadingAnchor, let webView else { return true }
        // The user navigated while the hold was pending; a restore would move
        // a different document.
        guard ReaderDocumentIdentity.isSameDocument(anchor.documentURL, currentURL) else {
            discardPendingReadingAnchor()
            return true
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - anchor.capturedAt
        guard elapsed < 3.5 else {
            discardPendingReadingAnchor()
            return true
        }
        guard let value = try? await webView.evaluateJavaScript(Self.readingAnchorHeightScript),
              let raw = value as? String,
              let object = Self.anchorObject(from: raw),
              let h = object["h"] as? NSNumber,
              let vh = object["vh"] as? NSNumber else { return false }
        let maxOffset = max(0, h.doubleValue - vh.doubleValue)
        guard maxOffset > 1 else { return false }
        // Wait for the reflow to actually change the document height. An
        // unchanged height on an early attempt means the layout has not
        // settled; after the last attempt the hold is dropped without moving.
        guard abs(maxOffset - Double(anchor.maxOffset)) > 1 else { return false }
        let target = anchor.ratio * maxOffset
        _ = try? await webView.evaluateJavaScript("window.scrollTo(0, \(target));")
        discardPendingReadingAnchor()
        return true
    }

    private static func anchorObject(from raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    private func scheduleWidthFit(forceMeasurement: Bool) {
        guard zoomMode == .fit, !stopped, webView != nil, readerViewportWidth > 0 else { return }
        zoomTask?.cancel()
        let needsMeasurement = forceMeasurement || naturalContentWidth == nil
        zoomTask = Task { @MainActor [weak self] in
            // Let first paint and late images settle before asking WebKit for
            // a document width; otherwise a loading page looks misleadingly
            // narrow and the first scale is wrong.
            try? await Task.sleep(for: .milliseconds(needsMeasurement ? 260 : 90))
            guard let self, !Task.isCancelled, self.zoomMode == .fit, !self.stopped,
                  let webView = self.webView else { return }

            if needsMeasurement {
                if abs(webView.pageZoom - 1) > 0.001 {
                    self.applyZoom(1)
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                }
                guard let metrics = await self.measurePageMetrics(includeLayout: true) else { return }
                self.naturalContentWidth = ReaderZoomPolicy.naturalContentWidth(
                    layoutWidth: metrics.layout,
                    viewportWidth: metrics.viewport
                )
            }
            guard !Task.isCancelled else { return }
            await self.applyFitAndVerify()
            guard !Task.isCancelled else { return }
            self.restoreReadingAnchorSoon()
        }
    }

    private func applyFitAndVerify() async {
        guard let natural = naturalContentWidth,
              natural > readerViewportWidth + ReaderZoomPolicy.overflowTolerance else {
            applyZoom(1)
            isPageWidthConstrained = false
            return
        }

        applyZoom(ReaderZoomPolicy.fitScale(panelWidth: readerViewportWidth, contentWidth: natural))
        // A fixed-width page can reflow wider once it is scaled. One or two
        // bounded corrections settle it without the shrink → overflow → grow
        // loop that a per-frame measurement would create.
        try? await Task.sleep(for: .milliseconds(240))
        guard !Task.isCancelled else { return }

        for _ in 0..<2 {
            guard let metrics = await measurePageMetrics() else { return }
            guard !Task.isCancelled else { return }
            guard metrics.content > metrics.viewport + ReaderZoomPolicy.overflowTolerance else {
                isPageWidthConstrained = false
                return
            }
            guard let next = ReaderZoomPolicy.correctiveScale(
                current: pageZoom,
                viewportWidth: metrics.viewport,
                contentWidth: metrics.content
            ) else {
                isPageWidthConstrained = pageZoom <= ReaderZoomPolicy.minimumScale + 0.005
                return
            }
            applyZoom(next)
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
        }

        if let metrics = await measurePageMetrics() {
            guard !Task.isCancelled else { return }
            isPageWidthConstrained = metrics.content > metrics.viewport + ReaderZoomPolicy.overflowTolerance
                && pageZoom <= ReaderZoomPolicy.minimumScale + 0.005
        }
    }

    private func applyZoom(_ scale: CGFloat) {
        let clamped = ReaderZoomPolicy.clamp(scale)
        guard let webView else {
            pageZoom = clamped
            return
        }
        if abs(webView.pageZoom - clamped) > 0.002 {
            webView.pageZoom = clamped
        }
        pageZoom = clamped
    }

    private struct PageMetrics {
        /// Widest non-replaced layout box on the page.
        let layout: CGFloat
        /// Full scrollable width, including images and other wide media.
        let content: CGFloat
        let viewport: CGFloat
    }

    private func measurePageMetrics(includeLayout: Bool = false) async -> PageMetrics? {
        guard let webView else { return nil }
        // `scrollWidth` alone would shrink an entire article just because one
        // image or code block is wider than the panel. The full walk only runs
        // while locking a document; overflow verification uses the cheap script.
        let script: String
        if includeLayout {
            // Walk the layout boxes instead: replaced elements and horizontal
            // scrollers keep their own overflow and must not decide the page
            // scale.
            script = """
            (() => {
              const doc = document.documentElement;
              const body = document.body;
              const viewport = window.innerWidth;
              const replaced = /^(IMG|VIDEO|IFRAME|CANVAS|SVG|OBJECT|EMBED|PICTURE|SOURCE|TRACK|AUDIO)$/;
              let layout = 0;
              let visited = 0;
              const visit = (element) => {
                if (!element || visited >= 2000) return;
                visited += 1;
                if (replaced.test(element.tagName)) return;
                const style = getComputedStyle(element);
                if (style.display === 'none' || style.visibility === 'hidden') return;
                if (style.position === 'fixed' || style.position === 'absolute') return;
                if (style.overflowX === 'auto' || style.overflowX === 'scroll') return;
                const width = element.getBoundingClientRect().width;
                if (width > layout) layout = width;
                const children = element.children;
                for (let index = 0; index < children.length; index += 1) {
                  visit(children[index]);
                }
              };
              visit(body || doc);
              const content = Math.max(
                doc ? doc.scrollWidth : 0,
                body ? body.scrollWidth : 0
              );
              if (layout <= 0) layout = content;
              return JSON.stringify({ layout: layout, content: content, viewport: viewport });
            })()
            """
        } else {
            script = """
            (() => {
              const doc = document.documentElement;
              const body = document.body;
              const content = Math.max(
                doc ? doc.scrollWidth : 0,
                body ? body.scrollWidth : 0
              );
              return JSON.stringify({ content: content, viewport: window.innerWidth });
            })()
            """
        }
        do {
            guard let raw = try await webView.evaluateJavaScript(script) as? String,
                  let data = raw.data(using: .utf8),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = object["content"] as? NSNumber,
                  let viewport = object["viewport"] as? NSNumber else { return nil }
            let contentWidth = CGFloat(content.doubleValue)
            let viewportWidth = CGFloat(viewport.doubleValue)
            guard contentWidth.isFinite, viewportWidth.isFinite,
                  contentWidth > 0, viewportWidth > 0 else { return nil }
            let layoutWidth = (object["layout"] as? NSNumber).map { CGFloat($0.doubleValue) } ?? contentWidth
            return PageMetrics(layout: layoutWidth, content: contentWidth, viewport: viewportWidth)
        } catch {
            return nil
        }
    }

    /// Links inside the native layout reuse the reader's own web session and
    /// leave reader mode, so the destination is checked by the same navigation
    /// policy as every other page.
    func openReaderModeLink(_ url: URL) {
        guard ReaderNavigationPolicy.allowedURL(url.absoluteString) != nil else { return }
        exitReaderMode()
        beginUserHistoryNavigation(to: url.absoluteString)
        webView?.load(URLRequest(url: url))
    }

    /// Marks an explicitly requested document. Fragment-only changes stay in
    /// the same document and are not a new history entry.
    private func beginUserHistoryNavigation(to rawURL: String) {
        guard !ReaderDocumentIdentity.isSameDocument(currentURL, rawURL) else {
            historyIntent = nil
            return
        }
        historyIntent = HistoryNavigationIntent(id: UUID(), url: rawURL)
    }

    /// True when the finished document really is the one the user opened.
    /// A server redirect on the same site may resolve a short link; anything
    /// else drops the intent instead of attributing an unrelated navigation.
    private func historyIntentConfirms(_ intent: HistoryNavigationIntent, finalURL: String) -> Bool {
        if ContentIdentity.canonicalURL(finalURL) == ContentIdentity.canonicalURL(intent.url) {
            return true
        }
        return intent.sawServerRedirect && ReaderCookieSiteScope.sameSite(finalURL, intent.url)
    }

    /// Plain text for the AI search panel's "current page" scope. It reuses the
    /// same extractor instead of a second text pipeline.
    func currentPagePlainText() async -> String? {
        if let readerModeDocument { return readerModeDocument.plainText }
        let extraction = await readerModeExtractor.extract()
        return extraction.document?.plainText
    }

    var initialHost: String? {
        ReaderCookieHost.normalize(URL(string: request.url)?.host)
    }

    var currentHost: String? {
        ReaderCookieHost.normalize(webView?.url?.host)
            ?? ReaderCookieHost.normalize(URL(string: currentURL)?.host)
            ?? initialHost
    }

    /// Records the reader's own reading history after a successful main-frame
    /// load: the item the reader opened, or a document the user explicitly
    /// opened from search or a citation. Ordinary links, forms, back/forward
    /// and popups keep the original behavior and are not recorded. A failed
    /// load, a private session, a background page before activation and an
    /// automatic redirect chain never create an entry. This is browser-style
    /// history only; it never grants interest attribution.
    private func recordHistoryIfNeeded() {
        guard sessionOptions.historyEnabled, !request.privateSession, loaded else { return }
        if let intent = historyIntent {
            historyIntent = nil
            guard historyIntentConfirms(intent, finalURL: currentURL) else { return }
        } else if !attributed {
            return
        }
        // Sign-in, challenge and account pages are navigation, not reading.
        let path = URL(string: currentURL)?.path.lowercased() ?? ""
        let excluded = ["login", "signin", "account", "passport", "captcha", "challenge"]
        guard !excluded.contains(where: path.contains) else { return }
        recordHistoryEntry(currentURL)
    }

    private func recordHistoryEntry(_ rawURL: String) {
        let canonical = ContentIdentity.canonicalURL(rawURL)
        guard !canonical.isEmpty, !recordedHistoryKeys.contains(canonical) else { return }
        guard let host = ReaderCookieHost.normalize(URL(string: rawURL)?.host) else { return }
        recordedHistoryKeys.insert(canonical)
        let title = pageTitle.isEmpty ? request.title : pageTitle
        let controller = browserDataController
        Task { await controller.recordOpen(url: rawURL, title: title, host: host) }
    }

    /// Captures the current page's first-party cookies. An explicit save still works
    /// when the global switch is off; the view turns the switch on for that case.
    /// - Parameter allowEmptyRemoval: only a capture made on the site's log-out
    ///   destination may clear a saved site when the jar comes back empty.
    func captureCurrentSite(force: Bool = false, allowEmptyRemoval: Bool = false) async -> Int {
        guard force || sessionOptions.cookieMemoryEnabled, !request.privateSession,
              let webView, let host = currentHost,
              let site = ReaderCookieSiteScope.site(for: host) else { return 0 }
        let controller = browserDataController
        guard let epoch = force ? controller.cookieCaptureEpoch : (cookieSiteSessionEpochs[site] ?? cookieSessionEpoch) else { return 0 }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let count = await controller.capture(
            cookies: cookies, host: host, title: pageTitle,
            allowEmptyRemoval: allowEmptyRemoval, epoch: epoch
        )
        if force, count > 0 {
            cookieSiteSessionEpochs[site] = epoch
        }
        readerCookieLogger.debug("capture host=\(host, privacy: .public) cookies=\(cookies.count, privacy: .public) stored=\(count, privacy: .public)")
        return count
    }

    /// Last-chance capture when the app is quitting.
    ///
    /// The reader already captures after every load and every cookie-store
    /// change; this only covers a sign-in that landed in the final moment
    /// before the process exits.
    func flushCookiesBeforeTermination() async {
        guard sessionOptions.cookieMemoryEnabled, !request.privateSession else { return }
        _ = await captureCurrentSite()
    }

    /// QR sign-in often writes cookies from JS/XHR without a new `didFinish`.
    /// Debounce cookie-store notifications so a burst of `Set-Cookie` writes
    /// produces one vault update.
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            self?.scheduleCookieCapture()
        }
    }

    private func scheduleCookieCapture() {
        guard !stopped, isTabActive, sessionOptions.cookieMemoryEnabled, !request.privateSession else { return }
        cookieCaptureTask?.cancel()
        cookieCaptureTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, !self.stopped else { return }
            _ = await self.captureCurrentSite(allowEmptyRemoval: self.isLogoutDestination)
        }
    }

    /// True once the reader is showing the current site's own log-out landing page.
    private var isLogoutDestination: Bool {
        ReaderNavigationPolicy.isLogoutDestination(webView?.url?.absoluteString ?? currentURL)
    }

    private func injectCookies(_ cookies: [HTTPCookie], into store: WKHTTPCookieStore) async {
        guard !cookies.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for cookie in cookies {
                group.enter()
                store.setCookie(cookie) { group.leave() }
            }
            group.notify(queue: .main) { continuation.resume() }
        }
    }

    private func verifyInjectedCookies(_ cookies: [HTTPCookie], in store: WKHTTPCookieStore, host: String) async {
        guard !cookies.isEmpty else { return }
        let installed = await store.allCookies()
        let installedIDs = Set(installed.map { "\($0.name)|\($0.domain)|\($0.path)" })
        let missing = cookies.filter { !installedIDs.contains("\($0.name)|\($0.domain)|\($0.path)") }
        readerCookieLogger.debug("inject host=\(host, privacy: .public) requested=\(cookies.count, privacy: .public) installed=\(installed.count, privacy: .public) missing=\(missing.count, privacy: .public)")
        for cookie in cookies.prefix(24) {
            readerCookieLogger.debug("inject cookie=\(cookie.name, privacy: .public) domain=\(cookie.domain, privacy: .public) path=\(cookie.path, privacy: .public) secure=\(cookie.isSecure, privacy: .public)")
        }
        for cookie in missing.prefix(12) {
            readerCookieLogger.debug("inject missing=\(cookie.name, privacy: .public) domain=\(cookie.domain, privacy: .public) path=\(cookie.path, privacy: .public)")
        }
    }

    private func installLifecycleObservers() {
        let proxyToken = NotificationCenter.default.addObserver(forName: .readerNetworkContextChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped, !self.networkContextIsCurrent else { return }
                self.fail(.proxyTrustRequired)
                self.stop(terminal: .error)
            }
        }
        observers.append((NotificationCenter.default, proxyToken))
        let distributed = DistributedNotificationCenter.default()
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name, paused) in [
            (distributed as NotificationCenter, Notification.Name("com.apple.screenIsLocked"), true),
            (distributed as NotificationCenter, Notification.Name("com.apple.screenIsUnlocked"), false),
            (workspace, NSWorkspace.willSleepNotification, true),
            (workspace, NSWorkspace.didWakeNotification, false)
        ] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.suspended = paused
                    self?.lastTick = ProcessInfo.processInfo.systemUptime
                }
            }
            observers.append((center, token))
        }
    }

    private func tick(final: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastTick
        lastTick = now
        guard !stopped, final || isTabActive, attributed, let webView, let item = request.item,
              !request.privateSession, !InterestController.shared.privateReading else { return }
        let window = webView.window
        let visible = window?.isVisible == true && window?.occlusionState.contains(.visible) == true && !webView.isHiddenOrHasHiddenAncestor
        let active = NSApp.isActive && window?.isKeyWindow == true && visible && !suspended
        let idle: TimeInterval
        if active {
            let mouseIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
            let keyboardIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            let scrollIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
            idle = min(mouseIdle, min(keyboardIdle, scrollIdle))
        } else {
            idle = .greatestFiniteMagnitude
        }
        evidence.tick(elapsed: elapsed, loaded: loaded, active: active,
                      visible: visible, unlocked: !suspended, idle: idle)
        // Aggregated evidence only; never persist per-frame trajectories.
        if evidence.shouldEmit(final: final), let kind = evidence.signal(articleAdapted: adapted) {
            InterestController.shared.record(
                item,
                kind: kind,
                epoch: request.consentEpoch,
                sessionID: request.id,
                surface: request.surface,
                contextID: request.contextID,
                position: request.position,
                readerSessionID: request.id,
                policyVersion: request.policyVersion,
                profileVersion: request.profileVersion
            )
        }
    }

    private func fail(_ reason: ReaderFailure, kind: InterestEventKind = .failed) {
        loading = false
        loaded = false
        attributed = false
        failure = reason
        // A failed destination is not a successful read; its intent must not
        // survive to a later document.
        historyIntent = nil
        discardPendingReadingAnchor()
        terminalState = kind == .blocked ? .blocked : .error
        if let item = request.item, !request.privateSession {
            InterestController.shared.record(
                item,
                kind: kind,
                epoch: request.consentEpoch,
                sessionID: request.id,
                surface: request.surface,
                contextID: request.contextID,
                position: request.position,
                readerSessionID: request.id,
                policyVersion: request.policyVersion,
                profileVersion: request.profileVersion
            )
        }
    }

    private func blockMainNavigation(_ reason: ReaderFailure) {
        historyIntent = nil
        if loaded {
            notice = reason
            loading = false
        } else { fail(reason, kind: reason.canRetry ? .failed : .blocked) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let isSubframe = navigationAction.targetFrame?.isMainFrame == false
        guard !stopped, networkContextIsCurrent else { return .cancel }
        let raw = navigationAction.request.url?.absoluteString ?? ""
        // Empty/srcdoc frames are browser-created documents, not external URL
        // exceptions. Never allow them as a top-level destination.
        if isSubframe && (raw == "about:blank" || raw == "about:srcdoc") { return .allow }
        if navigationAction.targetFrame == nil, navigationAction.navigationType != .linkActivated { return .cancel }
        if !isSubframe,
           [.linkActivated, .formSubmitted, .backForward].contains(navigationAction.navigationType) {
            documentAttribution.noteUserNavigation()
        }
        guard !navigationAction.shouldPerformDownload else {
            if !isSubframe { blockMainNavigation(.downloadBlocked) }
            return .cancel
        }
        guard let url = ReaderNavigationPolicy.allowedURL(raw) else {
            if !isSubframe { blockMainNavigation(.unsupportedURL) }
            return .cancel
        }
        // An explicitly trusted CONNECT proxy owns destination resolution.
        // Local Fake-IP is not evidence of its final destination; all URL and
        // download restrictions still apply. Strict sessions keep DNS checks.
        if proxySession == nil {
            if !isSubframe { blockedByFakeIPPolicy = false }
            let destination = await destinationResolver(url)
            switch destination {
            case .publicDestination:
                break
            case .fakeIPDestination:
                guard await proxyController.allowsFakeIPDestination() else {
                    if !isSubframe {
                        blockedByFakeIPPolicy = true
                        blockMainNavigation(.privateDestination)
                    }
                    return .cancel
                }
            case .privateDestination, .unresolved:
                if !isSubframe {
                    blockMainNavigation(destination == .privateDestination ? .privateDestination : .dnsUnavailable)
                }
                return .cancel
            }
        }
        guard !stopped, networkContextIsCurrent else { return .cancel }
        if navigationAction.targetFrame == nil {
            // User-clicked target=_blank links reuse the isolated reader, never a browser popup.
            webView.load(URLRequest(url: url))
            return .cancel
        }
        return .allow
    }

    /// Popups never get their own web view: a second `WKWebView` would escape
    /// the ephemeral store and the content rule list. A `window.open` target is
    /// loaded in place instead, and anything unloadable is dropped.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard !stopped, networkContextIsCurrent,
              let url = ReaderNavigationPolicy.popupDestination(
                  navigationAction.request.url?.absoluteString
              ) else { return nil }
        webView.load(URLRequest(url: url))
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard !stopped, networkContextIsCurrent else { return .cancel }
        guard navigationResponse.canShowMIMEType else {
            if navigationResponse.isForMainFrame {
                blockMainNavigation(.downloadBlocked)
            }
            return .cancel
        }
        if navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse,
           ReaderResponsePolicy.isRiskControlRejection(status: response.statusCode) {
            blockMainNavigation(.siteBlocked)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !stopped, networkContextIsCurrent else { webView.stopLoading(); return }
        // A new document has its own position; a hold captured for the old one
        // must not be applied.
        discardPendingReadingAnchor()
        tick()
        nonce = UUID().uuidString
        evidence = ReaderEvidence()
        loading = true
        progress = 0
        loaded = false
        attributed = false
        openAttribution.beginNavigation()
        adapted = false
        failure = nil
        notice = nil
        // A native re-layout belongs to exactly one document. Leaving it up
        // while the web view navigates would show text from another page.
        readerModeDocument = nil
        isReaderModeActive = false
        readerModeNotice = nil
        // A new document has its own natural width. Measuring with the old
        // scale still applied would bake the previous page's zoom into it.
        resetPageWidthFit()
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard !stopped, networkContextIsCurrent else { return }
        documentAttribution.noteServerRedirect()
        // A same-site server redirect may resolve a short search result link
        // (b23.tv → bilibili.com); remember it so the intent can still confirm.
        if historyIntent != nil {
            historyIntent?.sawServerRedirect = true
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !stopped, networkContextIsCurrent else { return }
        loading = false
        progress = 1
        loaded = true
        lastTick = ProcessInfo.processInfo.systemUptime
        currentURL = webView.url?.absoluteString ?? request.url
        pageTitle = webView.title?.isEmpty == false ? (webView.title ?? request.title) : request.title
        attributed = documentAttribution.evaluate(finalURL: currentURL, itemURL: request.url)
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if zoomMode == .fit {
            naturalContentWidth = nil
            scheduleWidthFit(forceMeasurement: true)
        } else {
            applyZoom(ReaderZoomPolicy.scale(for: zoomMode))
        }
        if isTabActive, sessionOptions.cookieMemoryEnabled, !request.privateSession {
            let allowEmptyRemoval = ReaderNavigationPolicy.isLogoutDestination(
                webView.url?.absoluteString ?? currentURL
            )
            Task { _ = await self.captureCurrentSite(allowEmptyRemoval: allowEmptyRemoval) }
        }
        let path = webView.url?.path.lowercased() ?? ""
        if ["login", "signin", "account", "passport", "captcha", "challenge"].contains(where: path.contains) { attributed = false }
        // Only a successfully loaded, attributed document counts as an open.
        // A tab that finished in the background records it on activation.
        if isTabActive {
            recordOpenIfNeeded()
            recordHistoryIfNeeded()
        }
        guard attributed, InterestController.shared.canLearn, !request.privateSession else { return }
        // Explicit site adapters only. Unknown sites receive weak native-time evidence.
        let host = webView.url?.host?.lowercased() ?? ""
        let adapters = ["ithome.com": "#paragraph", "sspai.com": "article", "arstechnica.com": "article", "bbc.com": "article", "theguardian.com": "article"]
        guard let adapter = adapters.first(where: { host == $0.key || host.hasSuffix("." + $0.key) }) else { return }
        let token = nonce
        let script = """
        (() => {
          const root = document.querySelector('\(adapter.value)');
          if (!root || document.querySelector('input[type=password]')) return;
          const originURL = location.href;
          const send = () => {
            if (location.href !== originURL) return;
            const rect = root.getBoundingClientRect();
            const length = Math.min(200000, (root.textContent || '').length);
            const scroll = Math.max(0, Math.min(1, (innerHeight - rect.top) / Math.max(1, rect.height)));
            window.webkit.messageHandlers.aggregate.postMessage({nonce:'\(token)', url:originURL, length:length, scroll:scroll});
          };
          send(); setInterval(send, 5000);
        })();
        """
        webView.evaluateJavaScript(script, in: nil, in: world) { _ in }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "selectionMenu" {
            handleSelectionMenu(message)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard !stopped, message.frameInfo.isMainFrame, loaded, attributed,
              InterestController.shared.canLearn, !request.privateSession,
              now - lastMessageAt >= 4,
              let body = message.body as? [String: Any], body["nonce"] as? String == nonce,
              let raw = body["url"] as? String, raw == webView?.url?.absoluteString,
              let length = body["length"] as? Int, (100...200_000).contains(length),
              let scroll = body["scroll"] as? Double, scroll.isFinite, (0...1).contains(scroll) else { return }
        lastMessageAt = now
        adapted = true
        evidence.estimatedReadingSeconds = max(30, min(1200, Double(length) / 8))
        evidence.setScroll(scroll)
    }

    // MARK: - Selected-text menu

    private static func selectionMenuScript(token: String) -> String {
        """
        (() => {
          if (window.__newsbarSelectionMenuInstalled) return;
          window.__newsbarSelectionMenuInstalled = true;
          const token = '\(token)';
          document.addEventListener('contextmenu', (event) => {
            const selection = window.getSelection();
            const text = (selection ? selection.toString() : '').trim();
            if (!text) return;
            const active = document.activeElement;
            if (active && (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA' || active.isContentEditable)) return;
            event.preventDefault();
            event.stopPropagation();
            window.webkit.messageHandlers.selectionMenu.postMessage({
              token: token,
              text: text.slice(0, 4000),
              url: location.href
            });
          }, true);
        })();
        """
    }

    private func handleSelectionMenu(_ message: WKScriptMessage) {
        guard !stopped, message.frameInfo.isMainFrame, loaded,
              let body = message.body as? [String: Any],
              body["token"] as? String == selectionToken,
              let raw = body["url"] as? String,
              ContentIdentity.canonicalURL(raw) == ContentIdentity.canonicalURL(webView?.url?.absoluteString ?? ""),
              let text = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 4_000,
              let web = webView, let window = web.window else { return }
        // The JS bridge carries no reliable view coordinate: WebKit delivers it
        // after hit testing. The pointer is still where the user right-clicked.
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = web.convert(inWindow, from: nil)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let english = L10n.currentLanguage == .en
        let explain = NSMenuItem(
            title: english ? "Explain with AI" : "用 AI 解释",
            action: #selector(explainSelection(_:)),
            keyEquivalent: ""
        )
        explain.target = self
        explain.representedObject = text
        explain.isEnabled = true
        menu.addItem(explain)
        menu.addItem(.separator())
        let copy = NSMenuItem(
            title: english ? "Copy" : "复制",
            action: #selector(copySelection(_:)),
            keyEquivalent: ""
        )
        copy.target = self
        copy.representedObject = text
        copy.isEnabled = true
        menu.addItem(copy)
        menu.popUp(positioning: nil, at: point, in: web)
    }

    @objc private func explainSelection(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        selectionExplainRequest = SelectionExplainRequest(text: text)
    }

    @objc private func copySelection(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !stopped else { return }
        if (error as NSError).code != NSURLErrorCancelled { fail(proxySession == nil ? ReaderFailure.networkError(error) : .proxyUnavailable) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !stopped else { return }
        if (error as NSError).code != NSURLErrorCancelled { fail(proxySession == nil ? ReaderFailure.networkError(error) : .proxyUnavailable) }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !stopped, networkContextIsCurrent else { return }
        fail(.processTerminated)
    }
}

private extension WKHTTPCookieStore {
    func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    func setCookie(_ cookie: HTTPCookie) async {
        await withCheckedContinuation { continuation in
            self.setCookie(cookie, completionHandler: {
                continuation.resume()
            })
        }
    }
}
