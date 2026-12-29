import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import NewsBar

private final class StabilityMarkedEditor: NSTextView {
    override func hasMarkedText() -> Bool { true }
}

private final class StabilityLockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    private var highest: Int

    init(_ value: Int = 0) {
        self.value = value
        self.highest = value
    }

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        highest = max(highest, value)
        return value
    }

    @discardableResult
    func decrement() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value -= 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return highest
    }
}

@MainActor
private final class StabilityNetworkSource: ReaderAutoSearchNetworkSource {
    var isOnline: Bool
    private(set) var generation = 0
    private(set) var activeObservers = 0
    private(set) var peakObservers = 0
    private var observers: [UUID: @MainActor () -> Void] = [:]

    init(isOnline: Bool = true) {
        self.isOnline = isOnline
    }

    func setOnline(_ online: Bool) {
        guard isOnline != online else { return }
        isOnline = online
        generation &+= 1
        for handler in Array(observers.values) { handler() }
    }

    func observe(_ handler: @escaping @MainActor () -> Void) -> ReaderAutoSearchNetworkObservation {
        let id = UUID()
        observers[id] = handler
        activeObservers = observers.count
        peakObservers = max(peakObservers, activeObservers)
        return ReaderAutoSearchNetworkObservation(readerAutoSearchMainActorClosure { [weak self] in
            self?.observers.removeValue(forKey: id)
            self?.activeObservers = self?.observers.count ?? 0
        })
    }
}

private final class StabilitySettingsBox: @unchecked Sendable {
    let value: AppSettings
    init(_ value: AppSettings) { self.value = value }
}

private struct NativeTextLineLayout: Sendable {
    let baselineOrigin: CGPoint
    let typographicBounds: CGRect
    let characterCount: Int
    let runBounds: [CGRect]
    let markerLengths: [ReaderSearchInsightCard.CitationTarget: Int]
}

private struct NativeTextLayout: Sendable {
    let anchorOrigin: CGPoint
    let characterCount: Int
    let isTruncated: Bool
    let lines: [NativeTextLineLayout]

    var bounds: CGRect {
        let rects = lines.map { line -> CGRect in
            CGRect(
                x: anchorOrigin.x + line.typographicBounds.minX,
                y: anchorOrigin.y + line.typographicBounds.minY,
                width: line.typographicBounds.width,
                height: line.typographicBounds.height
            )
        }
        guard let first = rects.first else { return .zero }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }
}

private struct SuccessLayoutFixture: Sendable {
    let language: AppLanguage
    let query: String
    let quote: String
    let title1: String
    let title2: String
    let snippet: String
    let sharedPrefix: String
    let filler: String

    static func make(_ language: AppLanguage) -> SuccessLayoutFixture {
        if language == .zh {
            return SuccessLayoutFixture(
                language: language,
                query: "苹果 AI 语音功能延期",
                quote: "苹果 AI 语音功能延期，是因为多语言识别测试还没完成，研发团队仍在补充离线语料和噪声样本。",
                title1: "苹果 AI 语音功能延期公告：多语言识别测试尚未完成，团队正补充离线语料与噪声样本",
                title2: "苹果 AI 语音功能延期后的说明：语音入口继续灰度测试，文字工具仍按原计划开放并保留现有功能与入口",
                snippet: "苹果 AI 语音功能延期 数据",
                sharedPrefix: "苹果 AI 语音功能延期",
                filler: " 附：本文档索引列出公开资料的编排、栏目和版本记录，与上述事项无关。"
            )
        }
        return SuccessLayoutFixture(
            language: language,
            query: "Apple AI voice feature delay",
            quote: "Apple AI voice feature delay continues because multilingual recognition tests remain unfinished.",
            title1: "Apple AI voice feature delay update: testing team publishes new schedule",
            title2: "Apple AI voice feature delay update: speech input stays in limited testing",
            snippet: "Apple AI voice feature delay data",
            sharedPrefix: "Apple AI voice feature delay",
            filler: " Appendix: the document index lists public filing categories, archive dates and revision notes unrelated to the statement above. "
        )
    }

    func body(for hit: SearchHit) -> String {
        let suffix = hit.url.contains("/1") ? "" : (language == .zh ? " 补充页说明。" : " Additional page notes.")
        var text = quote + suffix + filler
        while text.count < 600 { text += filler }
        return text
    }
}

private final class NativeLayoutBox: @unchecked Sendable {
    private let lock = NSLock()
    private var layouts: [NativeTextLayout] = []

    func store(_ value: [NativeTextLayout]) {
        lock.lock()
        layouts = value
        lock.unlock()
    }

    var current: [NativeTextLayout] {
        lock.lock()
        defer { lock.unlock() }
        return layouts
    }
}

private struct NativeTextLayoutReader<Content: View>: View {
    let content: Content
    let box: NativeLayoutBox

    var body: some View {
        GeometryReader { proxy in
            content
                .onPreferenceChange(Text.LayoutKey.self) { anchoredLayouts in
                    let records = anchoredLayouts.map { anchored -> NativeTextLayout in
                        let anchorOrigin = proxy[anchored.origin]
                        var lines: [NativeTextLineLayout] = []
                        for line in anchored.layout {
                            var characterCount = 0
                            var runBounds: [CGRect] = []
                            var markers: [ReaderSearchInsightCard.CitationTarget: Int] = [:]
                            for run in line {
                                characterCount += run.characterIndices.count
                                runBounds.append(run.typographicBounds.rect)
                                if let target = run[ReaderSearchInsightCard.CitationTarget.self] {
                                    markers[target, default: 0] += run.characterIndices.count
                                }
                            }
                            lines.append(NativeTextLineLayout(
                                baselineOrigin: line.origin,
                                typographicBounds: line.typographicBounds.rect,
                                characterCount: characterCount,
                                runBounds: runBounds,
                                markerLengths: markers
                            ))
                        }
                        return NativeTextLayout(
                            anchorOrigin: anchorOrigin,
                            characterCount: lines.reduce(0) { $0 + $1.characterCount },
                            isTruncated: anchored.layout.isTruncated,
                            lines: lines
                        )
                    }
                    box.store(records)
                }
        }
    }
}

@MainActor @Observable private final class CitationRequest {
    var position = ScrollPosition(idType: String.self)
    let navigation = ReaderCitationNavigation()
}

@MainActor
final class ReaderSearchStabilityTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)

    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(ceil(fraction * Double(sorted.count))) - 1))
        return sorted[index]
    }

    private func elapsedMs(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    private func processResidentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    $0,
                    &count
                )
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }

    private func processCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    func testLocalSnapshotPublishesWith1000LocalAnd24Web() async {
        let query = "合成本机新闻 关键词"
        let localItems = (0..<1000).map { index in
            NewsItem(
                title: "合成本机新闻 \(index) 关键词",
                url: "https://local\(index % 20).example/item/\(index)",
                source: .weibo
            )
        }
        let model = QuickSearchModel()
        var localDurations: [Double] = []
        var lastRows = 0
        for iteration in 0..<55 {
            let revisionBefore = model.presentationRevision
            let start = DispatchTime.now().uptimeNanoseconds
            model.searchLocal(query: query, newsItems: localItems, readingHistory: [], archiveEntries: [])
            let deadline = Date().addingTimeInterval(5)
            while !(model.presentationRevision > revisionBefore
                && model.localSnapshotIsCurrent && !model.isLocalBuildPending
                && model.publishedLocalQuery == query), Date() < deadline {
                await Task.yield()
            }
            let elapsed = elapsedMs(since: start)
            XCTAssertGreaterThan(model.presentationRevision, revisionBefore,
                                 "local snapshot did not publish a new generation on iteration \(iteration)")
            XCTAssertTrue(model.localSnapshotIsCurrent && !model.isLocalBuildPending,
                          "local snapshot did not settle on iteration \(iteration)")
            lastRows = model.localSnapshot.primaryRows.count
            XCTAssertEqual(lastRows, 30, "local row count changed on iteration \(iteration)")
            if iteration >= 5 { localDurations.append(elapsed) }
        }
        let localP50 = percentile(localDurations, 0.50)
        let localP95 = percentile(localDurations, 0.95)

        let webHits = (0..<24).map { index in
            SearchHit(
                url: "https://web\(index).example/article",
                title: "合成本机新闻 关键词 网页 \(index)",
                snippet: "合成本机新闻 关键词 数据",
                publishedAt: fixedNow,
                provider: .tavily,
                providerRank: index + 1
            )
        }
        let expectedWebURLs = webHits.map(\.url)
        let fixedLocal = model.localSnapshot
        var webDurations: [Double] = []
        var lastRankedCount = 0
        var lastComposedPrimary = 0
        for iteration in 0..<55 {
            let start = DispatchTime.now().uptimeNanoseconds
            let policy = ReaderAutoSearchRelevance(query: query)
            let ranked = QuickSearchRanker.rankWebHits(
                webHits, query: query, now: fixedNow, admission: .automatic(policy)
            )
            let rows = ReaderSearchRows.compose(
                local: fixedLocal,
                web: ranked,
                expanded: true,
                researchOpen: false,
                partialOpen: false
            )
            let elapsed = elapsedMs(since: start)
            XCTAssertEqual(ranked.map(\.hit.url), expectedWebURLs,
                           "web ranking order changed on iteration \(iteration)")
            XCTAssertEqual(ranked.count, 24, "web row count changed on iteration \(iteration)")
            XCTAssertEqual(rows.primary.count, 54,
                           "composed primary row count changed on iteration \(iteration)")
            lastRankedCount = ranked.count
            lastComposedPrimary = rows.primary.count
            if iteration >= 5 { webDurations.append(elapsed) }
        }
        let webP50 = percentile(webDurations, 0.50)
        let webP95 = percentile(webDurations, 0.95)
        print("STABILITY local-snapshot localWarmup=5 localSamples=\(localDurations.count) "
            + "localP50ms=\(String(format: "%.3f", localP50)) localP95ms=\(String(format: "%.3f", localP95)) "
            + "localRows=\(lastRows) webWarmup=5 webSamples=\(webDurations.count) "
            + "webP50ms=\(String(format: "%.3f", webP50)) webP95ms=\(String(format: "%.3f", webP95)) "
            + "webHits=24 ranked=\(lastRankedCount) composedPrimary=\(lastComposedPrimary)")
        XCTAssertEqual(localDurations.count, 50)
        XCTAssertEqual(webDurations.count, 50)
        XCTAssertEqual(lastRows, 30)
        XCTAssertEqual(lastRankedCount, 24)
        XCTAssertEqual(lastComposedPrimary, 54)
    }

    private func makeSettings() -> AppSettings {
        let settings = AppSettings()
        settings.aiProvider = "deepseek"
        settings.aiModel = "test-model"
        settings.aiSearchModel = "test-model"
        settings.aiSearchEnabled = true
        settings.aiSearchUseWeb = true
        settings.readerAutoSearchConsent = .granted
        settings.cachedAPIKey = nil
        return settings
    }

    private func waitSettled(_ session: ReaderAutoSearchSessionModel, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if session.phase != .running && session.phase != .idle && !session.isRetryingSummary {
                return true
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    private func waitPortsDrained(_ ports: StabilityLockedInt, timeout: TimeInterval = 1) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ports.current == 0 { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return ports.current == 0
    }

    func testSessionFeedbackAnd100RoundsWithFakePortsAndObservers() async {
        let rounds = 100
        var submitTimes: [Double] = []
        var cancelTimes: [Double] = []
        var oldPublications = 0
        var closedRetryAllowed = 0
        var leftoverPorts = 0
        var leftoverObservers = 0
        var cancelPhaseFailures = 0
        var completedRounds = 0
        var expectedCompletions = 0
        var expectedInvalidations = 0
        var roundFailures = 0
        var drainFailures = 0
        var modeCounts = [Int](repeating: 0, count: 4)
        var peakObservers = 0
        var peakActivePorts = 0
        let network = StabilityNetworkSource(isOnline: true)
        let center = ReaderAutoSearchAuthorizationCenter(networkSource: network)
        let baselineObservers = network.activeObservers
        var peakAboveBaseline = 0
        let baselineRSS = processResidentBytes()
        let baselineCPU = processCPUSeconds()
        struct ResourceSample {
            let round: Int
            let rssBytes: UInt64
            let cpuSeconds: Double
            let rssDeltaBytes: Int64
            let cpuDeltaMs: Double
            let observersResidual: Int
            let portsResidual: Int
        }
        var resourceSamples: [ResourceSample] = []

        for round in 0..<rounds {
            let settings = makeSettings()
            let box = StabilitySettingsBox(settings)
            let activePorts = StabilityLockedInt()
            let mode = round % 4
            modeCounts[mode] += 1
            let blocking = (mode == 1 || mode == 3)
            let baseTag = "T\(round)"
            let query = "合成查询 \(baseTag)"
            let fixedNow = self.fixedNow

            let service = ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies(
                authorize: {
                    await MainActor.run { center.authorization(settings: box.value) }
                },
                networkAvailable: { await MainActor.run { network.isOnline } },
                localSearch: { _ in [] },
                search: { query, _, ticket in
                    activePorts.increment()
                    defer { activePorts.decrement() }
                    if blocking {
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 2_000_000)
                        }
                        throw CancellationError()
                    }
                    _ = ticket.consume()
                    let text = query.text
                    let hits = (0..<24).map { index in
                        SearchHit(
                            url: "https://web\(index).example/article",
                            title: "\(text) 网页 \(index)",
                            snippet: "\(text) 数据",
                            publishedAt: fixedNow,
                            provider: .tavily,
                            providerRank: index + 1
                        )
                    }
                    return SearchBatch(
                        hits: hits, providers: [.tavily], attempts: 1,
                        failovers: 0, fetchedAt: fixedNow
                    )
                },
                read: { hit in
                    .document(ResearchDocument(
                        url: hit.url,
                        title: hit.title,
                        text: hit.title + " 数据说明。" + String(repeating: "中性附录内容。", count: 70),
                        publishedAt: fixedNow,
                        fetchedAt: fixedNow,
                        source: .direct
                    ))
                },
                summarize: { _ in throw AIChatError.timeout },
                canDispatchSummary: { true },
                searchSettings: ReaderAutoSearchSearchSettings(
                    enabledProviders: [.tavily], automaticDailyLimit: 20
                ),
                language: .zh,
                model: "test-model",
                now: { fixedNow }
            ))
            var session: ReaderAutoSearchSessionModel? = ReaderAutoSearchSessionModel(
                networkSource: network,
                authorizationCenter: center
            )
            session?.makeService = { _, _, _ in service }

            let submitStart = DispatchTime.now().uptimeNanoseconds
            session?.submit(query: query, settings: settings, isPrivate: false, localResults: [])
            submitTimes.append(elapsedMs(since: submitStart))
            let running = session?.phase == .running
            if !running { cancelPhaseFailures += 1 }

            switch mode {
            case 0:
                let next = "合成查询 N\(round)"
                let nextStart = DispatchTime.now().uptimeNanoseconds
                session?.submit(query: next, settings: settings, isPrivate: false, localResults: [])
                submitTimes.append(elapsedMs(since: nextStart))
                expectedCompletions += 1
                let settled = await waitSettled(session!)
                if settled { completedRounds += 1 } else { roundFailures += 1 }
                if session?.phase != .completed || session?.query != next
                    || session?.summaryOutcome != .timeout {
                    roundFailures += 1
                }
                if session?.summary != nil || session?.showsResults(for: query) == true
                    || !(session?.candidates.allSatisfy { $0.hit.title.contains("N\(round)") } ?? false) {
                    oldPublications += 1
                }
                let cancelStart = DispatchTime.now().uptimeNanoseconds
                session?.cancel(preserveResults: true)
                cancelTimes.append(elapsedMs(since: cancelStart))
                if session?.phase != .completed || session?.summary != nil {
                    roundFailures += 1
                }
                if session?.canRetrySummary == true { closedRetryAllowed += 1 }
                if session?.retrySummary(settings: settings, isPrivate: false) == true {
                    closedRetryAllowed += 1
                }

            case 1:
                let cancelStart = DispatchTime.now().uptimeNanoseconds
                session?.cancel(preserveResults: true)
                cancelTimes.append(elapsedMs(since: cancelStart))
                if session?.phase != .cancelled || session?.readingProgress != nil {
                    cancelPhaseFailures += 1
                }
                if session?.phase != .cancelled || session?.summary != nil
                    || !(session?.candidates.isEmpty ?? false)
                    || !(session?.pages.isEmpty ?? false) {
                    roundFailures += 1
                }
                if session?.summary != nil { oldPublications += 1 }
                if session?.canRetrySummary == true { closedRetryAllowed += 1 }
                if session?.retrySummary(settings: settings, isPrivate: false) == true {
                    closedRetryAllowed += 1
                }

            case 2:
                expectedCompletions += 1
                let firstSettled = await waitSettled(session!)
                if firstSettled { completedRounds += 1 } else { roundFailures += 1 }
                if session?.phase != .completed || session?.query != query
                    || session?.summaryOutcome != .timeout {
                    roundFailures += 1
                }
                if session?.summary != nil { oldPublications += 1 }
                let cancelStart = DispatchTime.now().uptimeNanoseconds
                session?.cancel(preserveResults: true)
                cancelTimes.append(elapsedMs(since: cancelStart))
                if session?.phase != .completed || session?.summary != nil {
                    roundFailures += 1
                }
                if session?.canRetrySummary == true { closedRetryAllowed += 1 }
                if session?.retrySummary(settings: settings, isPrivate: false) == true {
                    closedRetryAllowed += 1
                }
                let reopened = "合成查询 R\(round)"
                let reopenStart = DispatchTime.now().uptimeNanoseconds
                session?.submit(query: reopened, settings: settings, isPrivate: false, localResults: [])
                submitTimes.append(elapsedMs(since: reopenStart))
                expectedCompletions += 1
                let reopenedSettled = await waitSettled(session!)
                if reopenedSettled { completedRounds += 1 } else { roundFailures += 1 }
                if session?.phase != .completed || session?.query != reopened
                    || session?.summaryOutcome != .timeout {
                    roundFailures += 1
                }
                if session?.summary != nil || session?.showsResults(for: query) == true
                    || session?.showsResults(for: reopened) != true {
                    oldPublications += 1
                }
                let closeStart = DispatchTime.now().uptimeNanoseconds
                session?.cancel(preserveResults: true)
                cancelTimes.append(elapsedMs(since: closeStart))
                if session?.phase != .completed || session?.summary != nil {
                    roundFailures += 1
                }

            default:
                session?.updatePagePrivacy(true)
                let cancelStart = DispatchTime.now().uptimeNanoseconds
                session?.cancel(preserveResults: true)
                cancelTimes.append(elapsedMs(since: cancelStart))
                expectedInvalidations += 1
                if session?.phase != .invalidated || session?.summary != nil
                    || !(session?.pages.isEmpty ?? false) || session?.summaryEvidence != nil
                    || !(session?.candidates.isEmpty ?? false)
                    || !(session?.verifiedPoints.isEmpty ?? false) {
                    oldPublications += 1
                }
            }

            if !(await waitPortsDrained(activePorts)) {
                leftoverPorts += max(1, activePorts.current)
                drainFailures += 1
            }
            if activePorts.current != 0 { drainFailures += 1 }
            peakActivePorts = max(peakActivePorts, activePorts.peak)
            session = nil
            let releaseDeadline = Date().addingTimeInterval(0.5)
            while network.activeObservers > baselineObservers, Date() < releaseDeadline {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 500_000)
            }
            if network.activeObservers > baselineObservers {
                leftoverObservers += network.activeObservers - baselineObservers
            }
            peakAboveBaseline = max(peakAboveBaseline, network.peakObservers - baselineObservers)
            peakObservers = max(peakObservers, network.peakObservers)

            if (round + 1) % 20 == 0 {
                let rss = processResidentBytes()
                let cpu = processCPUSeconds()
                let rssDelta = Int64(bitPattern: rss) - Int64(bitPattern: baselineRSS)
                let cpuDeltaMs = (cpu - baselineCPU) * 1_000
                let sample = ResourceSample(
                    round: round + 1,
                    rssBytes: rss,
                    cpuSeconds: cpu,
                    rssDeltaBytes: rssDelta,
                    cpuDeltaMs: cpuDeltaMs,
                    observersResidual: network.activeObservers - baselineObservers,
                    portsResidual: activePorts.current
                )
                resourceSamples.append(sample)
                print("STABILITY sample round=\(sample.round) rssBytes=\(sample.rssBytes) "
                    + "rssDeltaBytes=\(sample.rssDeltaBytes) "
                    + "cpuSeconds=\(String(format: "%.3f", sample.cpuSeconds)) "
                    + "cpuDeltaMs=\(String(format: "%.3f", sample.cpuDeltaMs)) "
                    + "observersResidual=\(sample.observersResidual) "
                    + "portsResidual=\(sample.portsResidual)")
            }
        }

        let submitP50 = percentile(submitTimes, 0.50)
        let submitP95 = percentile(submitTimes, 0.95)
        let cancelP50 = percentile(cancelTimes, 0.50)
        let cancelP95 = percentile(cancelTimes, 0.95)
        print("STABILITY session rounds=\(rounds) submitSamples=\(submitTimes.count) "
            + "submitP50ms=\(String(format: "%.3f", submitP50)) submitP95ms=\(String(format: "%.3f", submitP95)) "
            + "cancelSamples=\(cancelTimes.count) cancelP50ms=\(String(format: "%.3f", cancelP50)) "
            + "cancelP95ms=\(String(format: "%.3f", cancelP95)) oldPublications=\(oldPublications) "
            + "closedRetryAllowed=\(closedRetryAllowed) leftoverPorts=\(leftoverPorts) "
            + "leftoverObservers=\(leftoverObservers) baselineObservers=\(baselineObservers) "
            + "peakObservers=\(peakObservers) peakAboveBaseline=\(peakAboveBaseline) "
            + "peakActivePorts=\(peakActivePorts) completedRounds=\(completedRounds) "
            + "expectedCompletions=\(expectedCompletions) expectedInvalidations=\(expectedInvalidations) "
            + "cancelPhaseFailures=\(cancelPhaseFailures) roundFailures=\(roundFailures) "
            + "drainFailures=\(drainFailures) modeCounts=\(modeCounts) samples=\(resourceSamples.count)")
        XCTAssertLessThanOrEqual(submitP95, 100, "submit to running p95 exceeds 100ms")
        XCTAssertLessThanOrEqual(cancelP95, 100, "cancel to feedback p95 exceeds 100ms")
        XCTAssertEqual(oldPublications, 0, "stale or closed session published old content")
        XCTAssertEqual(closedRetryAllowed, 0, "a closed session allowed retry")
        XCTAssertEqual(leftoverPorts, 0, "fake port stayed active after cancel/close")
        XCTAssertEqual(leftoverObservers, 0, "network observers leaked after session release")
        XCTAssertEqual(cancelPhaseFailures, 0, "cancel/submit feedback state mismatch")
        XCTAssertEqual(modeCounts, [25, 25, 25, 25])
        XCTAssertEqual(expectedCompletions, 75)
        XCTAssertEqual(completedRounds, 75)
        XCTAssertEqual(expectedInvalidations, 25)
        XCTAssertEqual(roundFailures, 0)
        XCTAssertEqual(drainFailures, 0)
        XCTAssertEqual(resourceSamples.count, 5)
        for sample in resourceSamples {
            XCTAssertGreaterThan(sample.rssBytes, 0)
            XCTAssertGreaterThanOrEqual(sample.cpuSeconds, baselineCPU)
            XCTAssertEqual(sample.observersResidual, 0)
            XCTAssertEqual(sample.portsResidual, 0)
        }
    }

    func testOffscreenCitationScrollReachesFirstMatchingQuoteAndReturns() async throws {
        for width: CGFloat in [340, 360] {
            try await checkCitationScroll(width: width, language: .en)
            try await checkCitationScroll(width: width, language: .zh)
        }
    }

    func testCitationDragReleasesResultAnchoringWithoutLosingReturn() throws {
        let navigation = ReaderCitationNavigation()
        let target = ReaderSearchInsightCard.CitationTarget(pointID: 10, sourceIndex: 22)
        let answer = ReaderCitationNavigation.Answer(query: "q", points: [], sources: [])
        navigation.reveal(target, at: 34, in: answer)
        let jump = try XCTUnwrap(navigation.pending)
        XCTAssertTrue(navigation.ownsScroll)
        navigation.laidOut(jump)
        navigation.perform(jump, show: { XCTAssertEqual($0, target.scrollID) }, restore: { _ in XCTFail() })
        XCTAssertEqual(navigation.focus?.destination, .quote(target))
        navigation.interrupt()
        XCTAssertFalse(navigation.ownsScroll)
        XCTAssertEqual(navigation.selected, target)
        navigation.laidOut(jump)
        XCTAssertNil(navigation.ready)
        XCTAssertTrue(navigation.handleEscape())
        XCTAssertTrue(navigation.ownsScroll)
        let back = try XCTUnwrap(navigation.pending)
        navigation.laidOut(back)
        navigation.perform(back, show: { _ in XCTFail() }, restore: { XCTAssertEqual($0, 34) })
        XCTAssertEqual(navigation.focus?.destination, .marker(target))
        XCTAssertFalse(navigation.ownsScroll)
        XCTAssertFalse(navigation.handleEscape())
        navigation.perform(back, show: { _ in XCTFail() }, restore: { _ in XCTFail() })
        navigation.reveal(target, at: 12, in: answer)
        let again = try XCTUnwrap(navigation.pending)
        navigation.laidOut(again)
        navigation.perform(again, show: { _ in }, restore: { _ in XCTFail() })
        navigation.interrupt()
        XCTAssertTrue(navigation.returnToMarker())
        let interrupted = try XCTUnwrap(navigation.pending)
        navigation.interrupt()
        navigation.laidOut(interrupted)
        navigation.perform(interrupted, show: { _ in XCTFail() }, restore: { _ in XCTFail() })
        XCTAssertNil(navigation.focus)
        XCTAssertFalse(navigation.ownsScroll)
    }

    func testCitationScrollRejectsStaleLayoutAndInterruptedReturn() throws {
        let navigation = ReaderCitationNavigation()
        let answer = ReaderCitationNavigation.Answer(query: "one", points: [], sources: [])
        let first = ReaderSearchInsightCard.CitationTarget(pointID: 10, sourceIndex: 22)
        let second = ReaderSearchInsightCard.CitationTarget(pointID: 20, sourceIndex: 22)
        XCTAssertFalse(navigation.returnToMarker())
        navigation.reveal(first, at: 10, in: answer)
        let stale = try XCTUnwrap(navigation.pending)
        navigation.reveal(second, at: 52, in: answer)
        let current = try XCTUnwrap(navigation.pending)
        navigation.laidOut(stale)
        XCTAssertNil(navigation.ready)
        navigation.perform(current, show: { _ in XCTFail() }, restore: { _ in XCTFail() })
        XCTAssertNil(navigation.focus)
        navigation.laidOut(current)
        navigation.interrupt()
        navigation.perform(current, show: { _ in XCTFail() }, restore: { _ in XCTFail() })
        XCTAssertNil(navigation.focus)
        XCTAssertFalse(navigation.ownsScroll)
        navigation.reveal(second, at: 55, in: answer)
        XCTAssertTrue(navigation.returnToMarker())
        let back = try XCTUnwrap(navigation.pending)
        navigation.cancel()
        navigation.laidOut(back)
        navigation.perform(back, show: { _ in XCTFail() }, restore: { _ in XCTFail() })
        XCTAssertNil(navigation.focus)
        XCTAssertNil(navigation.ready)
        XCTAssertFalse(navigation.returnToMarker())
        navigation.reveal(first, at: 12, in: answer)
        navigation.validate(.init(query: "two", points: [], sources: []))
        XCTAssertFalse(navigation.ownsScroll)
        navigation.reveal(first, at: 12, in: answer)
        navigation.validate(nil)
        XCTAssertNil(navigation.pending)
        navigation.reveal(first, at: 12, in: answer)
        let folding = try XCTUnwrap(navigation.pending)
        navigation.expanded = false
        navigation.laidOut(folding)
        XCTAssertFalse(navigation.ownsScroll)
        XCTAssertNil(navigation.ready)
        navigation.expanded = true
        XCTAssertTrue(navigation.handleEscape())
        XCTAssertFalse(navigation.expanded)
        XCTAssertFalse(navigation.handleEscape())
    }

    func testCitationActivationRejectsWrongPointHiddenSingleAndUnfinishedAnswers() throws {
        typealias Target = ReaderSearchInsightCard.CitationTarget
        let points: [ReaderAutoSearchSummary.Point] = [
            .init(id: 10, text: "第一句", evidence: [1, 22, 22], quotes: ["甲", "乙", "丙"], support: .direct),
            .init(id: 20, text: "第二句", evidence: [1], quotes: ["甲"], support: .direct),
            .init(id: 30, text: "第三句", evidence: [22], quotes: ["乙"], support: .direct)
        ]
        let sources = [
            AISearchSource(index: 22, url: "http://invalid.example", title: "同名", text: "乙丙"),
            AISearchSource(index: 1, url: "https://valid.example", title: "同名", text: "甲")
        ]
        let navigation = ReaderCitationNavigation()
        var selected: [Target] = []
        func card(_ delivery: ReaderSearchInsightCard.Delivery, single: Bool = false) -> ReaderSearchInsightCard {
            ReaderSearchInsightCard(
                points: points, sources: single ? [sources[1]] : sources, language: .zh,
                expanded: false, onToggleQuotes: { XCTFail() }, onOpenSource: { _ in XCTFail() },
                delivery: delivery, navigation: navigation, onCitation: { selected.append($0) }
            )
        }
        let first = Target(pointID: 10, sourceIndex: 1)
        let second = Target(pointID: 10, sourceIndex: 22)
        let markers = Target.markers(for: 10, citations: .make(points: points, sources: sources))
        XCTAssertEqual(markers, [first, second])
        XCTAssertTrue(Target.markers(for: 10, citations: .make(points: points, sources: [sources[1]])).isEmpty)
        XCTAssertEqual(first.command(for: .rightArrow, in: markers), .select(second))
        XCTAssertEqual(second.command(for: .leftArrow, in: markers), .select(first))
        XCTAssertEqual(second.command(for: .return, in: markers), .activate(second))
        XCTAssertEqual(first.command(for: .space, in: markers), .activate(first))
        XCTAssertNil(first.command(for: .downArrow, in: markers))
        XCTAssertNil(first.command(for: .escape, in: markers))
        let url = try XCTUnwrap(second.label.link)
        XCTAssertTrue(card(.complete).activateCitation(url, in: 10))
        XCTAssertTrue(card(.complete).activateCitation(try XCTUnwrap(first.label.link), in: 10))
        XCTAssertFalse(card(.complete).activateCitation(url, in: 20))
        XCTAssertFalse(card(.complete).activateCitation(try XCTUnwrap(Target(pointID: 30, sourceIndex: 22).link), in: 30))
        XCTAssertFalse(card(.complete).activateCitation(try XCTUnwrap(URL(string: sources[1].url)), in: 10))
        XCTAssertFalse(card(.complete, single: true).activateCitation(try XCTUnwrap(first.link), in: 10))
        XCTAssertFalse(card(.verifiedPrefix(points)).activateCitation(url, in: 10))
        XCTAssertFalse(card(.progress(.generating)).activateCitation(url, in: 10))
        XCTAssertEqual(selected, [second, first])
        navigation.reveal(first, at: 10, in: .init(query: "q", points: points, sources: sources))
        let old = try XCTUnwrap(navigation.pending)
        navigation.laidOut(old)
        var changed = points
        changed[0] = .init(id: 10, text: "改写", evidence: [1, 22, 22], quotes: ["甲", "乙", "丙"], support: .direct)
        navigation.validate(.init(query: "q", points: changed, sources: sources))
        navigation.perform(old, show: { _ in XCTFail() }, restore: { _ in XCTFail() })
        XCTAssertNil(navigation.focus)
        XCTAssertFalse(navigation.ownsScroll)
    }

    private func checkCitationScroll(width: CGFloat, language: AppLanguage) async throws {
        let quote = language == .zh ? "第二句对应的这条引文来自同名来源，网址不可用但仍可在此核对原文内容。" : "The exact excerpt from the second point."
        let sentenceText = language == .zh ? "第二句有两处不同的引用。" : "Second point."
        let filler = String(repeating: "Earlier evidence. ", count: 30)
        let points: [ReaderAutoSearchSummary.Point] = [
            .init(id: 10, text: "Earlier point.", evidence: [22], quotes: [filler], support: .direct),
            .init(id: 20, text: sentenceText, evidence: [1, 22, 22],
                  quotes: [filler, quote, "A further excerpt from this shared source is preserved."], support: .direct)
        ]
        let sources = [
            AISearchSource(index: 22, url: "http://mirror.example/story", title: "Shared", text: quote),
            AISearchSource(index: 1, url: "https://paper.example/story", title: "Shared", text: filler)
        ]
        let citations = ReaderSearchCitations.make(points: points, sources: sources)
        let target = try XCTUnwrap(citations.entries(for: 20).first { $0.sourceIndex == 22 })
        XCTAssertNil(target.sourceURL)
        XCTAssertEqual(target.quote, quote)
        let request = CitationRequest()
        let box = NativeLayoutBox()
        let size = CGSize(width: width, height: 190)
        let navigation = request.navigation
        let answer = ReaderCitationNavigation.Answer(query: "test", points: points, sources: sources)
        var readY: CGFloat = 0
        func card() -> ReaderSearchInsightCard {
            ReaderSearchInsightCard(
                points: points, sources: sources, language: language, expanded: navigation.expanded,
                onToggleQuotes: { XCTFail() }, onOpenSource: { _ in XCTFail() },
                navigation: navigation,
                onCitation: { navigation.reveal($0, at: readY, in: answer) }
            )
        }
        let root = GeometryReader { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    card()
                    Color.clear.frame(height: 400)
                }
                .padding(.vertical, 2)
                .scrollTargetLayout()
            }
            .coordinateSpace(name: "reader.search.scroll")
            .scrollPosition(Bindable(request).position)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in readY = y }
            .modifier(ReaderCitationScroll(navigation: navigation, answer: answer, position: Bindable(request).position))
            .padding(.horizontal, ReaderSearchMetrics.horizontalInset)
        }
        let frame = CGRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: NativeTextLayoutReader(content: root, box: box)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }
        func settle(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < deadline
        }
        try await settle { !hostingScrollViews(in: host).isEmpty && !box.current.isEmpty }
        let scroll = try XCTUnwrap(hostingScrollViews(in: host).first)
        let viewport = scroll.convert(scroll.bounds, to: host)
        XCTAssertEqual(viewport.minX, 16, accuracy: 0.5)
        XCTAssertEqual(viewport.width, width == 340 ? 308 : 328, accuracy: 0.5)
        let clip = scroll.contentView.convert(scroll.contentView.bounds, to: host)
        let gutter = scroll.scrollerStyle == .legacy ? (scroll.verticalScroller?.frame.width ?? 0) : 0
        XCTAssertEqual(clip.width, viewport.width - gutter, accuracy: 0.5)
        XCTAssertEqual(scroll.documentVisibleRect.width, clip.width, accuracy: 0.5)
        print("rail=\(width) viewport=\(viewport.width) clip=\(clip.width) gutter=\(gutter)")
        request.position.scrollTo(y: 24)
        try await settle { abs(scroll.documentVisibleRect.minY - 24) < 1 }
        let saved = scroll.documentVisibleRect.minY
        XCTAssertEqual(saved, 24, accuracy: 1)
        let sentence = try XCTUnwrap(box.current.first { $0.characterCount == "\(sentenceText) [1][22]".count })
        XCTAssertEqual(sentence.lines.first?.markerLengths, [
            .init(pointID: 20, sourceIndex: 1): 3, .init(pointID: 20, sourceIndex: 22): 4
        ])
        navigation.expanded = true
        func excerpt() -> CGRect? { box.current.first { $0.characterCount == quote.count }?.bounds }
        try await settle { excerpt() != nil }
        let before = try XCTUnwrap(excerpt())
        XCTAssertGreaterThan(before.minY, size.height)
        let documentY = before.minY + scroll.documentVisibleRect.minY
        navigation.expanded = false
        try await settle { excerpt() == nil }
        XCTAssertNil(excerpt())
        let marker = ReaderSearchInsightCard.CitationTarget(pointID: 20, sourceIndex: 22)
        let link = try XCTUnwrap(marker.label.link)
        XCTAssertTrue(card().activateCitation(link, in: 20))
        try await settle { abs(scroll.documentVisibleRect.minY - documentY) < 5 }
        let reached = scroll.documentVisibleRect.minY
        XCTAssertEqual(reached, documentY, accuracy: 5)
        XCTAssertEqual(navigation.focus?.destination, .quote(marker))
        let shown = try XCTUnwrap(excerpt())
        XCTAssertGreaterThanOrEqual(shown.minY, 7, "Stay below the results fade")
        XCTAssertLessThan(shown.maxY, size.height)
        let backText = language == .zh ? "返回原句" : "Back to sentence"
        let back = try XCTUnwrap(box.current.first { $0.characterCount == backText.count && $0.bounds.minY >= 0 })
        XCTAssertTrue(rectContained(back.bounds, in: frame))
        XCTAssertTrue(rectContained(back.bounds, in: viewport))
        XCTAssertTrue(rectContained(shown, in: viewport))
        XCTAssertTrue(rectContained(back.bounds, in: clip))
        XCTAssertTrue(rectContained(shown, in: clip))
        XCTAssertFalse(back.isTruncated)
        XCTAssertLessThanOrEqual(shown.maxX, back.bounds.minX)
        XCTAssertEqual(box.current.filter {
            $0.characterCount == "A further excerpt from this shared source is preserved.".count
        }.count, 1)
        XCTAssertTrue(navigation.returnToMarker())
        try await settle { excerpt() == nil && abs(scroll.documentVisibleRect.minY - saved) < 1 }
        XCTAssertNil(excerpt())
        XCTAssertEqual(scroll.documentVisibleRect.minY, saved, accuracy: 1)
        XCTAssertEqual(navigation.focus?.destination, .marker(marker))
        XCTAssertFalse(navigation.expanded)
        XCTAssertFalse(navigation.ownsScroll)
        navigation.expanded = true
        try await settle { excerpt() != nil }
        XCTAssertTrue(card().activateCitation(link, in: 20))
        try await settle { navigation.focus?.destination == .quote(marker) }
        XCTAssertEqual(navigation.focus?.destination, .quote(marker))
        XCTAssertEqual(scroll.documentVisibleRect.minY, documentY, accuracy: 5)
        XCTAssertTrue(navigation.handleEscape())
        try await settle { navigation.focus?.destination == .marker(marker) && abs(scroll.documentVisibleRect.minY - saved) < 1 }
        XCTAssertTrue(navigation.expanded)
        XCTAssertNotNil(excerpt())
        XCTAssertEqual(scroll.documentVisibleRect.minY, saved, accuracy: 1)
        XCTAssertEqual(navigation.focus?.destination, .marker(marker))
        print("citation viewport: width=\(width) lang=\(language.rawValue) saved=\(saved) target=\(documentY) reached=\(reached) returned=\(scroll.documentVisibleRect.minY)")
        func secondSentence() -> CGRect? {
            box.current.first { $0.lines.contains { $0.markerLengths[marker] == 4 } }?.bounds
        }
        func firstQuote() -> CGRect? {
            box.current.filter { $0.characterCount == filler.trimmingCharacters(in: .whitespaces).count }
                .map(\.bounds).min { $0.minY < $1.minY }
        }
        let first = ReaderSearchInsightCard.CitationTarget(pointID: 10, sourceIndex: 22)
        let normal = try XCTUnwrap(firstQuote())
        let normalSecond = try XCTUnwrap(secondSentence()).minY + scroll.documentVisibleRect.minY
        XCTAssertTrue(card().activateCitation(try XCTUnwrap(first.link), in: 10))
        try await settle { navigation.focus?.destination == .quote(first) && (firstQuote()?.minY ?? 999) < 30 }
        XCTAssertEqual(navigation.focus?.destination, .quote(first))
        let highlighted = try XCTUnwrap(firstQuote())
        let expandedSecond = try XCTUnwrap(secondSentence()).minY + scroll.documentVisibleRect.minY
        XCTAssertGreaterThan(highlighted.height, normal.height)
        let desiredY = expandedSecond - 45
        navigation.interrupt()
        XCTAssertFalse(navigation.ownsScroll)
        XCTAssertEqual(navigation.selected, first)
        request.position.scrollTo(y: desiredY)
        try await settle { abs(readY - desiredY) < 1 && abs((secondSentence()?.minY ?? 999) - 45) < 1 }
        let origin = try XCTUnwrap(secondSentence())
        XCTAssertEqual(origin.minY, 45, accuracy: 1)
        XCTAssertTrue(rectContained(origin, in: viewport))
        XCTAssertTrue(card().activateCitation(link, in: 20))
        XCTAssertTrue(navigation.ownsScroll)
        try await settle { navigation.focus?.destination == .quote(marker) && abs(scroll.documentVisibleRect.minY - documentY) < 5 }
        XCTAssertEqual(navigation.focus?.destination, .quote(marker))
        XCTAssertEqual(scroll.documentVisibleRect.minY, documentY, accuracy: 5)
        XCTAssertTrue(navigation.handleEscape())
        try await settle { navigation.focus?.destination == .marker(marker) && abs((secondSentence()?.minY ?? 999) - origin.minY) < 1 }
        let returned = try XCTUnwrap(secondSentence())
        print("reflow width=\(viewport.width) lang=\(language.rawValue) heights=\(normal.height)/\(highlighted.height) documentShift=\(expandedSecond - normalSecond) sentence=\(origin.minY)/\(returned.minY)")
        XCTAssertEqual(returned.minY, origin.minY, accuracy: 1)
        XCTAssertTrue(rectContained(returned, in: viewport))
        XCTAssertTrue(navigation.expanded)
        XCTAssertEqual(navigation.focus?.destination, .marker(marker))
        XCTAssertFalse(navigation.ownsScroll)
        request.position.scrollTo(y: saved)
        try await settle { abs(readY - saved) < 1 }
        // No matching row will ever publish geometry. Leave ordinary disclosure
        // usable without taking focus or holding the host's anchor correction.
        navigation.reveal(.init(pointID: 999, sourceIndex: 22), at: saved, in: answer)
        try await settle { !navigation.ownsScroll }
        XCTAssertFalse(navigation.ownsScroll)
        XCTAssertNil(navigation.focus)
        XCTAssertTrue(navigation.expanded)
        XCTAssertEqual(scroll.documentVisibleRect.minY, saved, accuracy: 1)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testOffscreenInsightCardKeepsQuotesWithTheirPointsWhenExpanded() async throws {
        let first = "The relay resumed shortly after the outage."
        let second = "Independent logs put the restart just before midnight."
        let third = "The second station confirmed successful recovery."
        let unsupported = "This unsupported claim must not make it into the finished card even when expanded."
        let later = "A later cited claim must never jump past the unsupported point in the finished answer."
        let originalQuote = "Engineers recovered the original signal after resetting the southern receiver in the field."
        let mirrorQuote = "The offline mirror logged the final timestamp without a secure address."
        let missingQuote = "This excerpt has no corresponding source in the search results and cannot belong to any displayed citation."
        let points = [
            ReaderAutoSearchSummary.Point(
                id: 10, text: first, evidence: [1, 1], quotes: [originalQuote, originalQuote], support: .direct
            ),
            .init(id: 20, text: second, evidence: [22, 99], quotes: [mirrorQuote, missingQuote], support: .direct),
            .init(id: 30, text: third, evidence: [1], quotes: [originalQuote], support: .direct),
            .init(id: 40, text: unsupported, evidence: [99], quotes: [missingQuote], support: .direct),
            .init(id: 50, text: later, evidence: [1], quotes: [originalQuote], support: .direct),
        ]
        // Reverse source order to catch accidental pairing by array position.
        let sources = [
            AISearchSource(
                index: 22, url: "http://mirror.example/transcript",
                title: "Mirror Transcript", text: mirrorQuote
            ),
            AISearchSource(
                index: 1, url: "https://bulletin.example/log",
                title: "Northern Operations Bulletin Archive", text: originalQuote
            ),
        ]

        // Text.Layout exposes glyph counts and bounds, not the source strings.
        // Distinct lengths identify these fixture strings in the native layout.
        let firstLine = "\(first) [1]"
        let secondLine = "\(second) [22]"
        let thirdLine = "\(third) [1]"
        let originalSource = "[1] Open original · Northern Operations Bulletin Archive"
        let mirrorSource = "[22] Mirror Transcript"
        let incorrectMirrorLink = "[22] Open original · Mirror Transcript"
        let expandedOrder = [
            firstLine, originalQuote, originalSource,
            secondLine, mirrorQuote, mirrorSource,
            thirdLine, originalQuote, originalSource,
        ]
        let trackedStrings = Set(expandedOrder + [
            incorrectMirrorLink, missingQuote, unsupported, "\(later) [1]",
        ])
        let trackedCounts = Set(trackedStrings.map(\.count))
        XCTAssertEqual(trackedCounts.count, trackedStrings.count, "Fixture lengths must stay unique")
        let swappedMarkerCounts = ["\(first) [22]", "\(second) [1]", "\(third) [22]"].map(\.count)
        XCTAssertTrue(
            trackedCounts.isDisjoint(with: swappedMarkerCounts),
            "Swapped markers must not match any tracked layout length"
        )

        for expanded in [false, true] {
            let expected = expanded ? expandedOrder : [firstLine, secondLine]
            let lastRow = try XCTUnwrap(expected.last)
            let layouts = try await offscreenInsightLayouts(
                ReaderSearchInsightCard(
                    points: points, sources: sources, language: .en, expanded: expanded,
                    onToggleQuotes: { XCTFail("Rendering must not toggle disclosure") },
                    onOpenSource: { _ in XCTFail("Rendering must not open a source") }
                ),
                completingTextLength: lastRow.count,
                expectedOccurrences: expected.filter { $0 == lastRow }.count
            )
            let rows = layouts.filter { trackedCounts.contains($0.characterCount) }
                .sorted { $0.bounds.midY < $1.bounds.midY }

            XCTAssertEqual(rows.map(\.characterCount), expected.map(\.count), "expanded=\(expanded)")
            for row in rows {
                XCTAssertFalse(row.isTruncated)
                XCTAssertFalse(row.bounds.isEmpty)
                XCTAssertTrue(rectContained(row.bounds, in: CGRect(x: 0, y: 0, width: 540, height: 620)))
            }
            for (above, below) in zip(rows, rows.dropFirst()) {
                XCTAssertLessThanOrEqual(above.bounds.maxY, below.bounds.minY + 0.5)
            }
        }
    }

    private func offscreenInsightLayouts(
        _ card: ReaderSearchInsightCard,
        completingTextLength: Int,
        expectedOccurrences: Int
    ) async throws -> [NativeTextLayout] {
        let size = CGSize(width: 540, height: 620)
        let frame = CGRect(origin: .zero, size: size)
        let box = NativeLayoutBox()
        let root = NativeTextLayoutReader(
            content: card
                .environment(\.newsBarTheme, AppTheme.modern)
                .frame(maxHeight: .infinity, alignment: .top),
            box: box
        )
        .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }

        let deadline = ContinuousClock.now + .seconds(2)
        var captured: [NativeTextLayout]
        repeat {
            host.layoutSubtreeIfNeeded()
            captured = box.current
            let completeRows = captured.filter {
                $0.characterCount == completingTextLength && !$0.isTruncated && !$0.bounds.isEmpty
            }
            if completeRows.count >= expectedOccurrences {
                return captured
            }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        XCTFail(
            "Timed out waiting for \(expectedOccurrences) complete row(s) of length \(completingTextLength) "
                + "(expanded=\(card.expanded)); observed lengths: \(captured.map(\.characterCount))"
        )
        return captured
    }

    func testOffscreenSuccessStateAt450ShowsRealSummaryAndTwoResultRows() async throws {
        let zh = SuccessLayoutFixture.make(.zh)
        let legacyMatches: (String, String) -> Bool = { candidate, target in
            let compact = candidate.filter { !$0.isWhitespace }
            let normalized = compact.replacingOccurrences(of: "，", with: "")
            let compactTarget = target.filter { !$0.isWhitespace }
            let normalizedTarget = compactTarget.replacingOccurrences(of: "，", with: "")
            return compact.contains(compactTarget) || normalized.contains(normalizedTarget)
                || compactTarget.contains(compact) && compact.count >= 6
        }
        let residual = String(zh.quote.prefix(8))
        XCTAssertTrue(legacyMatches(residual, zh.quote),
                      "legacy OCR predicate accepted a residual fragment as complete text")
        XCTAssertTrue(legacyMatches(zh.sharedPrefix, zh.title1)
                        && legacyMatches(zh.sharedPrefix, zh.title2),
                      "legacy OCR predicate accepted the shared prefix for both titles")
        XCTAssertTrue(zh.title1.hasPrefix(zh.sharedPrefix))
        XCTAssertTrue(zh.title2.hasPrefix(zh.sharedPrefix))
        XCTAssertTrue(zh.quote.hasPrefix(zh.sharedPrefix))
        print("MATCHER-COUNTEREXAMPLE legacyResidualAccepted=true legacySharedPrefixAcceptedForBothTitles=true")

        let monitor = ReaderAutoSearchNetworkMonitor.shared
        let previousOnline = monitor.isOnline
        monitor.updateOnline(true)
        defer { monitor.updateOnline(previousOnline) }

        for language in [AppLanguage.zh, .en] {
            for width in [CGFloat(340), 360] {
                try await verifySuccessLayout(language: language, width: width, height: 450)
            }
        }
    }

    func testOffscreenMultiSourceRailRoutesCommandsAroundComposition() async throws {
        let monitor = ReaderAutoSearchNetworkMonitor.shared
        let previousOnline = monitor.isOnline
        monitor.updateOnline(true)
        defer { monitor.updateOnline(previousOnline) }
        try await verifySuccessLayout(language: .zh, width: 340, height: 720, multipleSources: true)
        try await verifySuccessLayout(language: .en, width: 360, height: 720, multipleSources: true)
    }

    private func hostingScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scroll = view as? NSScrollView { result.append(scroll) }
        for subview in view.subviews {
            result.append(contentsOf: hostingScrollViews(in: subview))
        }
        return result
    }

    private func rectContained(
        _ rect: CGRect,
        in container: CGRect,
        tolerance: CGFloat = 0.5
    ) -> Bool {
        rect.width > 0 && rect.height > 0
            && rect.minX >= container.minX - tolerance
            && rect.maxX <= container.maxX + tolerance
            && rect.minY >= container.minY - tolerance
            && rect.maxY <= container.maxY + tolerance
    }

    private func verifySuccessLayout(
        language: AppLanguage,
        width: CGFloat,
        height: CGFloat,
        multipleSources: Bool = false
    ) async throws {
        let fixture = SuccessLayoutFixture.make(language)
        let secondQuote = language == .zh
            ? "苹果 AI 语音功能延期后，语音入口继续灰度测试，文字工具仍按原计划向用户开放。"
            : "Apple AI voice feature delay leaves speech input in limited testing while text tools remain available."
        let opens = StabilityLockedInt()
        let closes = StabilityLockedInt()
        let services = StabilityLockedInt()
        let fixedNow = self.fixedNow
        let searchCalls = StabilityLockedInt()
        let readCalls = StabilityLockedInt()
        let modelCalls = StabilityLockedInt()
        let settings = makeSettings()
        settings.appLanguage = language
        let network = StabilityNetworkSource(isOnline: true)
        let center = ReaderAutoSearchAuthorizationCenter(networkSource: network)
        let box = StabilitySettingsBox(settings)
        let hit1 = SearchHit(
            url: "https://layout-a.example/story/1",
            title: fixture.title1,
            snippet: fixture.snippet,
            publishedAt: fixedNow,
            provider: .tavily,
            providerRank: 1
        )
        let hit2 = SearchHit(
            url: "https://layout-longer-b.example/story/2",
            title: fixture.title2,
            snippet: fixture.snippet,
            publishedAt: fixedNow,
            provider: .tavily,
            providerRank: 2
        )
        let service = ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies(
            authorize: {
                await MainActor.run { center.authorization(settings: box.value) }
            },
            networkAvailable: { await MainActor.run { network.isOnline } },
            localSearch: { _ in [] },
            search: { _, _, ticket in
                searchCalls.increment()
                _ = ticket.consume()
                return SearchBatch(
                    hits: [hit1, hit2],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: fixedNow
                )
            },
            read: { hit in
                readCalls.increment()
                return .document(ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: (multipleSources && hit.url == hit2.url ? secondQuote + "\n" : "") + fixture.body(for: hit),
                    publishedAt: fixedNow,
                    fetchedAt: fixedNow,
                    source: .direct
                ))
            },
            summarize: { _ in
                modelCalls.increment()
                if multipleSources {
                    return AIChatResponse(text: """
                    {"points":[
                    {"text":"\(fixture.quote)","evidence":[{"index":2,"quote":"\(fixture.quote)"},{"index":1,"quote":"\(fixture.quote)"}]},
                    {"text":"\(secondQuote)","evidence":[{"index":2,"quote":"\(secondQuote)"}]}
                    ],"conflicts":[]}
                    """, truncated: false)
                }
                let payload = """
                {"points":[{"text":"\(fixture.quote)","evidence":[{"index":1,"quote":"\(fixture.quote)"}]}],"conflicts":[]}
                """
                return AIChatResponse(text: payload, truncated: false)
            },
            canDispatchSummary: { true },
            searchSettings: ReaderAutoSearchSearchSettings(
                enabledProviders: [.tavily], automaticDailyLimit: 20
            ),
            language: language,
            model: "test-model",
            thinking: .medium,
            now: { fixedNow }
        ))
        let session = ReaderAutoSearchSessionModel(
            networkSource: network,
            authorizationCenter: center
        )
        session.makeService = { _, _, _ in
            services.increment()
            return service
        }
        defer { session.reset() }
        session.submit(query: fixture.query, settings: settings, isPrivate: false, localResults: [])
        let settled = await waitSettled(session)
        XCTAssertTrue(settled, "\(language.rawValue) \(Int(width)): success session did not settle")
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.summaryOutcome, .success)
        let summary = try XCTUnwrap(session.summary)
        if multipleSources {
            XCTAssertEqual(summary.points.map(\.id), [1, 2])
            XCTAssertEqual(summary.points.map(\.text), [fixture.quote, secondQuote])
            XCTAssertEqual(summary.points.map(\.quotes), [[fixture.quote, fixture.quote], [secondQuote]])
            XCTAssertEqual(summary.points.map(\.evidence), [[2, 1], [2]])
            XCTAssertEqual(session.verifiedPoints, summary.points)
        } else {
            XCTAssertEqual(summary.points.count, 1)
            XCTAssertEqual(summary.points.first?.quotes, [fixture.quote])
            XCTAssertEqual(summary.points.first?.evidence, [1])
            XCTAssertEqual(session.verifiedPoints.count, 1)
        }
        XCTAssertEqual(summary.points.first?.text, fixture.quote)
        XCTAssertEqual(session.verifiedPoints.first?.text, fixture.quote)
        XCTAssertEqual(session.candidates.count, 2)
        XCTAssertEqual(session.candidates.map(\.hit.title), [fixture.title1, fixture.title2])
        XCTAssertEqual(searchCalls.current, 2)
        XCTAssertEqual(readCalls.current, 2)
        XCTAssertEqual(modelCalls.current, 1)

        let quick = QuickSearchModel()
        quick.searchLocal(query: fixture.query, newsItems: [], readingHistory: [], archiveEntries: [])
        let quickDeadline = Date().addingTimeInterval(2)
        while !(quick.localSnapshotIsCurrent && !quick.isLocalBuildPending
            && quick.publishedLocalQuery == fixture.query), Date() < quickDeadline {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(quick.publishedLocalQuery, fixture.query)

        let dateText = QuickSearchContent.dateLabel(
            fixedNow,
            kind: .published,
            language: language
        )
        let meta1 = "\(hit1.domain) · \(dateText)"
        let meta2 = "\(hit2.domain) · \(dateText)"
        let summaryText = multipleSources ? fixture.quote + " [2][1]" : fixture.quote
        let targetTexts = [summaryText, fixture.title1, fixture.title2, meta1, meta2]
            + (multipleSources ? [secondQuote + " [2]"] : [])
        let expectedCounts = targetTexts.map(\.count)
        XCTAssertEqual(
            Set(expectedCounts).count,
            expectedCounts.count,
            "\(language.rawValue) \(Int(width)): target fixture lengths must stay unique"
        )
        let targetCountSet = Set(expectedCounts)

        let auxiliary = ReaderAuxiliaryModel()
        auxiliary.open(.search)
        let rail = ReaderAuxiliaryRail(
            auxiliary: auxiliary,
            searchModel: AISearchPanelModel(privacyAcknowledged: false),
            quickSearchModel: quick,
            autoSearchModel: session,
            archiveController: AISearchArchiveController(),
            activeNewsItems: [],
            readingHistory: [],
            pageContext: PageSummaryPanelContext(
                title: "Layout success \(language.rawValue)",
                url: "https://example.com/story",
                isPrivate: false,
                language: language
            ),
            language: language,
            isActiveTab: true,
            onOpenResult: { _ in opens.increment() },
            onOpenSource: { _ in opens.increment() },
            onConfigureAI: {},
            onClose: { closes.increment() },
            onOpenCitation: { _ in opens.increment() },
            onSwitchToReaderMode: {},
            width: width
        )
        .environment(settings)
        .environment(\.newsBarTheme, AppTheme.modern)
        .preferredColorScheme(.light)
        .frame(width: width, height: height)
        let size = CGSize(width: width, height: height)
        let layoutBox = NativeLayoutBox()
        let root = NativeTextLayoutReader(
            content: AnyView(ZStack {
                Color(nsColor: .windowBackgroundColor)
                rail
            }),
            box: layoutBox
        )
        .frame(width: width, height: height)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        defer { window.contentView = nil }
        let expectedViewportWidth = width - ReaderSearchMetrics.horizontalInset * 2
        func resultScrollViews() -> [NSScrollView] {
            hostingScrollViews(in: host).filter { scroll in
                let rect = scroll.convert(scroll.bounds, to: host)
                return !scroll.isHidden
                    && abs(rect.minX - ReaderSearchMetrics.horizontalInset) <= 1.0
                    && abs(rect.width - expectedViewportWidth) <= 1.0
                    && rect.height > 0
            }
        }
        let deadline = Date().addingTimeInterval(3)
        var captured: [NativeTextLayout] = []
        while Date() < deadline {
            host.layoutSubtreeIfNeeded()
            captured = layoutBox.current
            let counts = Set(captured.map(\.characterCount))
            if targetCountSet.isSubset(of: counts), !resultScrollViews().isEmpty {
                let scrolls = resultScrollViews()
                let rect = scrolls[0].convert(scrolls[0].bounds, to: host)
                if rect.height > 0 { break }
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        host.layoutSubtreeIfNeeded()
        captured = layoutBox.current
        let scrolls = resultScrollViews()
        XCTAssertEqual(scrolls.count, 1, "\(language.rawValue) \(Int(width)): expected one results scroll viewport")
        let scroll = try XCTUnwrap(scrolls.first)
        let viewport = scroll.convert(scroll.bounds, to: host)
        XCTAssertFalse(scroll.isHidden)
        XCTAssertTrue(rectContained(viewport, in: host.bounds),
                      "\(language.rawValue) \(Int(width)): viewport \(viewport) must stay inside window \(host.bounds)")
        XCTAssertFalse(captured.isEmpty, "native Text.LayoutKey produced no layouts")
        XCTAssertFalse(captured.contains { layout in
            layout.isTruncated && targetCountSet.contains(layout.characterCount)
        }, "no target text may be truncated")

        var seenIndices = Set<Int>()
        var verifiedRoles: [String] = []
        func verifyTarget(
            _ role: String,
            text: String
        ) -> NativeTextLayout? {
            let matches = captured.enumerated().filter { $0.element.characterCount == text.count }
            guard matches.count == 1 else {
                let observed = captured.map { "chars=\($0.characterCount)/lines=\($0.lines.count)/trunc=\($0.isTruncated)/bounds=\($0.bounds)" }
                XCTFail("\(language.rawValue) \(Int(width)): \(role) expected exactly one complete Text.Layout with \(text.count) characters, got \(matches.count); observed=\(observed)")
                return nil
            }
            let index = matches[0].offset
            let layout = matches[0].element
            guard seenIndices.insert(index).inserted else {
                XCTFail("\(language.rawValue) \(Int(width)): \(role) reused the same native layout element")
                return nil
            }
            guard !layout.isTruncated else {
                XCTFail("\(language.rawValue) \(Int(width)): \(role) is truncated")
                return nil
            }
            let lineCharacterCount = layout.lines.reduce(0) { $0 + $1.characterCount }
            guard lineCharacterCount == text.count else {
                XCTFail("\(language.rawValue) \(Int(width)): \(role) visible character count \(lineCharacterCount) != \(text.count)")
                return nil
            }
            guard layout.lines.allSatisfy({
                $0.typographicBounds.width > 0 && $0.typographicBounds.height > 0
            }) else {
                XCTFail("\(language.rawValue) \(Int(width)): \(role) has an empty line box")
                return nil
            }
            guard rectContained(layout.bounds, in: viewport) else {
                XCTFail("\(language.rawValue) \(Int(width)): \(role) bounds \(layout.bounds) not fully inside results viewport \(viewport)")
                return nil
            }
            guard rectContained(layout.bounds, in: host.bounds) else {
                XCTFail("\(language.rawValue) \(Int(width)): \(role) bounds \(layout.bounds) not fully inside window \(host.bounds)")
                return nil
            }
            verifiedRoles.append(role)
            return layout
        }

        let summaryLayout = verifyTarget("summary", text: summaryText)
        if multipleSources {
            let first = try XCTUnwrap(summaryLayout)
            let second = try XCTUnwrap(verifyTarget("second", text: secondQuote + " [2]"))
            XCTAssertLessThanOrEqual(first.bounds.maxY, second.bounds.minY + 0.5)
            typealias Marker = ReaderSearchInsightCard.CitationTarget
            func markers(_ layout: NativeTextLayout) -> [Marker: Int] {
                layout.lines.reduce(into: [:]) { $0.merge($1.markerLengths, uniquingKeysWith: +) }
            }
            XCTAssertEqual(markers(first), [Marker(pointID: 1, sourceIndex: 2): 3, Marker(pointID: 1, sourceIndex: 1): 3])
            XCTAssertEqual(markers(second), [Marker(pointID: 2, sourceIndex: 2): 3])
            XCTAssertEqual(captured.filter { !markers($0).isEmpty }.count, 2)
            let field = try XCTUnwrap(searchField(in: host))
            let delegate = try XCTUnwrap(field.delegate)
            func command(_ selector: Selector, _ editor: NSTextView) throws -> Bool {
                try XCTUnwrap(delegate.control?(field, textView: editor, doCommandBy: selector))
            }
            let cancel = #selector(NSResponder.cancelOperation(_:))
            let down = #selector(NSResponder.moveDown(_:))
            let marked = StabilityMarkedEditor(frame: .zero)
            let plain = NSTextView(frame: .zero)
            XCTAssertTrue(marked.hasMarkedText())
            XCTAssertFalse(plain.hasMarkedText())
            XCTAssertEqual(field.stringValue, fixture.query)
            XCTAssertEqual(services.current, 1)
            let revision = session.revision
            for selector in [cancel, down, #selector(NSResponder.moveUp(_:)),
                             #selector(NSResponder.insertNewline(_:)),
                             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))] {
                XCTAssertFalse(try command(selector, marked), "\(selector)")
                XCTAssertEqual(quick.query, fixture.query)
                XCTAssertEqual(session.summary, summary)
                XCTAssertEqual(session.phase, .completed)
                XCTAssertEqual(session.revision, revision)
                XCTAssertEqual(services.current, 1)
            }
            // With no selection, one plain Escape must clear the query. A
            // marked arrow leaking into selection would consume it instead.
            if language == .en {
                XCTAssertTrue(try command(down, plain))
                XCTAssertTrue(try command(cancel, plain))
                XCTAssertEqual(quick.query, fixture.query)
                XCTAssertEqual(session.summary, summary)
            }
            XCTAssertTrue(try command(cancel, plain))
            XCTAssertEqual(quick.query, "")
            XCTAssertNil(session.summary)
            XCTAssertTrue(session.verifiedPoints.isEmpty)
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertEqual(opens.current, 0)
            XCTAssertEqual(closes.current, 0)
            XCTAssertEqual(services.current, 1)
            XCTAssertEqual(searchCalls.current, 2)
            XCTAssertEqual(readCalls.current, 2)
            XCTAssertEqual(modelCalls.current, 1)
            print("RAIL multi lang=\(language.rawValue) viewport=\(viewport.width) markers=\(markers(first))/\(markers(second)) "
                + "queryCleared=\(quick.query.isEmpty) opens=\(opens.current) closes=\(closes.current) "
                + "search=\(searchCalls.current) read=\(readCalls.current) summary=\(modelCalls.current)")
            return
        }
        XCTAssertFalse(captured.contains { $0.lines.contains { !$0.markerLengths.isEmpty } })
        if let layout = summaryLayout {
            XCTAssertGreaterThanOrEqual(layout.lines.count, 2,
                                        "\(language.rawValue) \(Int(width)): summary must be multi-line")
            XCTAssertLessThanOrEqual(layout.lines.count, 4,
                                     "\(language.rawValue) \(Int(width)): summary must fit the 4-line default")
        }
        let title1Layout = verifyTarget("title1", text: fixture.title1)
        if let layout = title1Layout {
            XCTAssertEqual(layout.lines.count, 2,
                           "\(language.rawValue) \(Int(width)): title1 actual lines \(layout.lines.count)")
        }
        let meta1Layout = verifyTarget("meta1", text: meta1)
        if let layout = meta1Layout {
            XCTAssertEqual(layout.lines.count, 1,
                           "\(language.rawValue) \(Int(width)): meta1 must be one complete line")
        }
        let title2Layout = verifyTarget("title2", text: fixture.title2)
        if let layout = title2Layout {
            XCTAssertEqual(layout.lines.count, 2,
                           "\(language.rawValue) \(Int(width)): title2 actual lines \(layout.lines.count)")
        }
        let meta2Layout = verifyTarget("meta2", text: meta2)
        if let layout = meta2Layout {
            XCTAssertEqual(layout.lines.count, 1,
                           "\(language.rawValue) \(Int(width)): meta2 must be one complete line")
        }

        if let summaryLayout, let title1Layout, let meta1Layout,
           let title2Layout, let meta2Layout {
            XCTAssertLessThanOrEqual(summaryLayout.bounds.maxY, title1Layout.bounds.minY + 0.5)
            XCTAssertLessThanOrEqual(title1Layout.bounds.maxY, meta1Layout.bounds.minY + 0.5)
            XCTAssertLessThanOrEqual(meta1Layout.bounds.maxY, title2Layout.bounds.minY + 0.5)
            XCTAssertLessThanOrEqual(title2Layout.bounds.maxY, meta2Layout.bounds.minY + 0.5)
        }
        XCTAssertEqual(verifiedRoles.count, 5, "all five target native layouts must verify")
        XCTAssertEqual(Set(verifiedRoles), Set(["summary", "title1", "meta1", "title2", "meta2"]))
        let summaryLineSummary = (summaryLayout?.lines ?? []).map {
            "\($0.characterCount)ch/\(String(format: "%.1f", $0.typographicBounds.width))w"
        }.joined(separator: ",")
        print("STABILITY success-layout lang=\(language.rawValue) width=\(Int(width)) height=\(Int(height)) "
            + "viewport=\(viewport) window=\(host.bounds) phase=\(String(describing: session.phase)) "
            + "outcome=\(session.summaryOutcome.rawValue) candidates=\(session.candidates.count) "
            + "searchCalls=\(searchCalls.current) readCalls=\(readCalls.current) modelCalls=\(modelCalls.current) "
            + "summaryLines=\(summaryLayout?.lines.count ?? -1)[\(summaryLineSummary)] summaryBounds=\(summaryLayout?.bounds ?? .zero) "
            + "title1Lines=\(title1Layout?.lines.count ?? -1) title1Bounds=\(title1Layout?.bounds ?? .zero) "
            + "meta1Lines=\(meta1Layout?.lines.count ?? -1) meta1Bounds=\(meta1Layout?.bounds ?? .zero) "
            + "title2Lines=\(title2Layout?.lines.count ?? -1) title2Bounds=\(title2Layout?.bounds ?? .zero) "
            + "meta2Lines=\(meta2Layout?.lines.count ?? -1) meta2Bounds=\(meta2Layout?.bounds ?? .zero)")
    }

    private func searchField(in root: NSView) -> NSSearchField? {
        if let field = root as? NSSearchField { return field }
        for subview in root.subviews {
            if let found = searchField(in: subview) { return found }
        }
        return nil
    }

    func testOffscreenLayoutGapMatrix340And360At450And720() throws {
        let themes: [(name: String, theme: AppTheme, scheme: ColorScheme)] = [
            ("modern-light", .modern, .light),
            ("modern-dark", .modern, .dark),
            ("paper", .retroEditorial, .light),
        ]
        struct Combination {
            let width: CGFloat
            let height: CGFloat
            let language: AppLanguage
            let themeName: String
            let theme: AppTheme
            let scheme: ColorScheme
        }
        var combinations: [Combination] = []
        // zh was not covered at 340/360 x 450/720; en at 720 was also missing.
        for width in [CGFloat(340), 360] {
            for height in [CGFloat(450), 720] {
                for (name, theme, scheme) in themes {
                    combinations.append(Combination(
                        width: width, height: height, language: .zh,
                        themeName: name, theme: theme, scheme: scheme
                    ))
                }
            }
            for (name, theme, scheme) in themes {
                combinations.append(Combination(
                    width: width, height: 720, language: .en,
                    themeName: name, theme: theme, scheme: scheme
                ))
            }
        }

        var rendered = 0
        for combo in combinations {
            let settings = AppSettings()
            settings.appTheme = combo.theme
            settings.appLanguage = combo.language
            let auxiliary = ReaderAuxiliaryModel()
            auxiliary.open(.search)
            let quickModel = QuickSearchModel()
            quickModel.searchLocal(
                query: "苹果 AI",
                newsItems: [NewsItem(
                    title: combo.language == .zh ? "苹果 AI 语音功能延期" : "Apple AI voice delay",
                    url: "https://local.example/story",
                    source: .weibo
                )],
                readingHistory: [],
                archiveEntries: []
            )
            let rail = ReaderAuxiliaryRail(
                auxiliary: auxiliary,
                searchModel: AISearchPanelModel(privacyAcknowledged: false),
                quickSearchModel: quickModel,
                autoSearchModel: ReaderAutoSearchSessionModel(),
                archiveController: AISearchArchiveController(),
                activeNewsItems: [],
                readingHistory: [],
                pageContext: PageSummaryPanelContext(
                    title: "Layout matrix", url: "https://example.com/story",
                    isPrivate: false, language: combo.language
                ),
                language: combo.language,
                isActiveTab: true,
                onOpenResult: { _ in },
                onOpenSource: { _ in },
                onConfigureAI: {},
                onClose: {},
                onOpenCitation: { _ in },
                onSwitchToReaderMode: {},
                width: combo.width
            )
            .environment(settings)
            .environment(\.newsBarTheme, combo.theme)
            .preferredColorScheme(combo.scheme)
            .frame(width: combo.width, height: combo.height)

            let size = CGSize(width: combo.width, height: combo.height)
            let host = NSHostingView(rootView: AnyView(ZStack {
                Color(nsColor: .windowBackgroundColor)
                rail
            }))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(searchField(in: host), "missing search field for \(combo)")
            let windowRect = field.convert(field.bounds, to: nil)
            let rect = host.convert(windowRect, from: nil)
            let submit = ReaderSearchMetrics.submitRect(railWidth: combo.width)
            let tolerance: CGFloat = 1.0
            XCTAssertEqual(rect.minX, ReaderSearchMetrics.horizontalInset, accuracy: tolerance)
            XCTAssertEqual(
                rect.width,
                ReaderSearchMetrics.searchFieldInputWidth(railWidth: combo.width),
                accuracy: tolerance
            )
            XCTAssertLessThanOrEqual(
                rect.maxX,
                submit.minX - ReaderSearchMetrics.searchFieldControlGap + 0.5
            )
            XCTAssertLessThanOrEqual(host.fittingSize.width, combo.width + 0.5)
            XCTAssertTrue((field.placeholderString ?? "").isEmpty == false)

            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 3000, "render should not be nearly empty for \(combo)")
            rendered += 1
            print("LAYOUT gap width=\(Int(combo.width)) height=\(Int(combo.height)) "
                + "lang=\(combo.language.rawValue) theme=\(combo.themeName) "
                + "fieldX=\(String(format: "%.1f", rect.minX)) fieldW=\(String(format: "%.1f", rect.width)) "
                + "pngBytes=\(png.count)")
            window.contentView = nil
        }
        print("LAYOUT-GAP total=\(rendered) widthSet=340/360 heightSet=450/720 "
            + "languages=zh/en themes=modern-light/modern-dark/paper")
        XCTAssertEqual(rendered, combinations.count)
    }
}
