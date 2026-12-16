import Foundation

/// Local, conservative request guards per provider. Vendor limits change and
/// the keyless tiers do not publish their caps, so these are deliberately
/// lower than the documented ceilings: they exist to stop a research pass from
/// burning a free allowance before the provider has to answer 429.
struct SearchRateLimit: Sendable, Equatable {
    var perMinute: Int?
    var perHour: Int?
    var perDay: Int?
    var perMonth: Int?

    /// The window that governs a `402` (allowance exhausted) block. Daily
    /// allowances reset at midnight UTC; credit allowances reset monthly.
    func resetDate(after date: Date, calendar: Calendar) -> Date {
        if perDay != nil, perMonth == nil {
            return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date))
                ?? date.addingTimeInterval(24 * 3600)
        }
        let components = calendar.dateComponents([.year, .month], from: date)
        let monthStart = calendar.date(from: components) ?? date
        return calendar.date(byAdding: .month, value: 1, to: monthStart)
            ?? date.addingTimeInterval(30 * 24 * 3600)
    }
}

enum SearchRateLimits {
    /// `keyed` means the request will carry a credential, which selects the
    /// provider's larger allowance.
    static func limit(for provider: SearchProviderID, keyed: Bool) -> SearchRateLimit {
        switch provider {
        case .firecrawl:
            // Free plan: 10 /search per minute. Keyless is capped per IP per
            // day by request count and credits; the exact numbers are not
            // published, so the local guard stays well below a plausible cap.
            return keyed
                ? SearchRateLimit(perMinute: 10, perDay: 30, perMonth: 1_000)
                : SearchRateLimit(perMinute: 6, perDay: 40)
        case .tavily:
            // Free: 1,000 credits / month. Keyless allowance is unpublished.
            return keyed
                ? SearchRateLimit(perMinute: 60, perMonth: 1_000)
                : SearchRateLimit(perMinute: 20, perDay: 100)
        case .tinyfish:
            // Free: 30 requests / minute, 500 / hour (12,000 / day).
            return SearchRateLimit(perMinute: 30, perHour: 500, perDay: 1_000)
        case .exa:
            // Starter: $10 credits / month, 10 QPS.
            return SearchRateLimit(perMinute: 30, perMonth: 500)
        case .parallel:
            // Free: 5,000 requests / month, 600 / minute.
            return SearchRateLimit(perMinute: 60, perMonth: 5_000)
        case .parallelMCP:
            // Anonymous hosted MCP has no public numeric allowance. These are
            // deliberately conservative local request guards, not a vendor
            // quota or money estimate.
            return SearchRateLimit(perMinute: 2, perHour: 8, perDay: 20)
        case .brave:
            return SearchRateLimit(perMinute: 30, perMonth: 2_000)
        }
    }

}

/// Settings-facing usage. Counts are local dispatches, not vendor-reported
/// usage, so they can be lower than the provider's dashboard.
struct SearchQuotaSnapshot: Sendable, Equatable {
    var usedToday: Int
    var dailyLimit: Int?
    var usedThisMonth: Int
    var monthlyLimit: Int?
}

struct AutomaticSearchUsage: Sendable, Equatable {
    var usedToday: Int
    var dailyLimit: Int
}

/// Result of the short synchronous gate evaluated inside the quota actor's
/// commit critical section. The gate checks run/scope liveness, cancellation
/// and the attempt ticket without performing any await.
enum SearchRunGateDecision: Sendable, Equatable {
    case granted
    case unauthorized
    case cancelled
    case budgetExhausted
}

/// Outcome of the single runOnly transport-dispatch commit. Only `.committed`
/// means the caller may send; every denial leaves ticket and quota untouched.
enum SearchQuotaCommitResult: Sendable, Equatable {
    case committed
    case automaticDailyCap
    case quotaExhausted
    case unauthorized
    case cancelled
    case budgetExhausted
}

/// What the persisted ledger looked like when this process loaded it.
///
/// `missing` is a normal first launch: there is nothing to trust yet, so the
/// counters simply start at zero. `corrupt`, `ioUnavailable`, a newer version
/// and a failed write are different: the guard cannot be verified, so
/// automatic traffic fails closed instead of assuming a fresh allowance and
/// spending real money.
enum SearchQuotaLedgerState: Sendable, Equatable {
    case missing
    case available
    case corrupt
    case unsupportedVersion(Int)
    case ioUnavailable
    /// The counters could not be written back. An automatic dispatch that hit
    /// the failed write is refused and rolled back (nothing was sent); every
    /// later automatic dispatch stays closed until a write succeeds again.
    /// Manual traffic remains available and keeps its counters in memory.
    case persistenceFailed

    var isTrusted: Bool {
        switch self {
        case .missing, .available: return true
        case .corrupt, .unsupportedVersion, .ioUnavailable, .persistenceFailed: return false
        }
    }

    /// An unreadable ledger still has a valid "allow manual" escape hatch in
    /// the UI, but nothing may spend a provider allowance on its own.
    var blocksAutomaticTraffic: Bool { !isTrusted }

    /// A failed write may be retried; bytes this build could not read may not
    /// be replaced.
    var allowsRewrite: Bool {
        switch self {
        case .missing, .available, .persistenceFailed: return true
        case .corrupt, .unsupportedVersion, .ioUnavailable: return false
        }
    }
}

/// Persisted per-provider request counters. This is a guardrail, not billing:
/// it never stores queries, keys or responses, and a corrupt file resets the
/// counters rather than bricking search.
actor SearchQuotaStore {
    private struct Window: Codable, Sendable, Equatable {
        var minuteStart: Date
        var minuteCount: Int
        var hourStart: Date
        var hourCount: Int
        var dayStart: Date
        var dayCount: Int
        var automaticDayCount: Int
        var manualDayCount: Int
        var monthStart: Date
        var monthCount: Int

        init(
            minuteStart: Date,
            minuteCount: Int,
            hourStart: Date,
            hourCount: Int,
            dayStart: Date,
            dayCount: Int,
            automaticDayCount: Int,
            manualDayCount: Int,
            monthStart: Date,
            monthCount: Int
        ) {
            self.minuteStart = minuteStart
            self.minuteCount = minuteCount
            self.hourStart = hourStart
            self.hourCount = hourCount
            self.dayStart = dayStart
            self.dayCount = dayCount
            self.automaticDayCount = automaticDayCount
            self.manualDayCount = manualDayCount
            self.monthStart = monthStart
            self.monthCount = monthCount
        }

        static func empty(at date: Date, calendar: Calendar) -> Window {
            Window(
                minuteStart: Self.minuteStart(date),
                minuteCount: 0,
                hourStart: Self.hourStart(date),
                hourCount: 0,
                dayStart: calendar.startOfDay(for: date),
                dayCount: 0,
                automaticDayCount: 0,
                manualDayCount: 0,
                monthStart: Self.monthStart(date, calendar: calendar),
                monthCount: 0
            )
        }

        mutating func roll(to date: Date, calendar: Calendar) {
            let minute = Self.minuteStart(date)
            if minute != minuteStart {
                minuteStart = minute
                minuteCount = 0
            }
            let hour = Self.hourStart(date)
            if hour != hourStart {
                hourStart = hour
                hourCount = 0
            }
            let day = calendar.startOfDay(for: date)
            if day != dayStart {
                dayStart = day
                dayCount = 0
                automaticDayCount = 0
                manualDayCount = 0
            }
            let month = Self.monthStart(date, calendar: calendar)
            if month != monthStart {
                monthStart = month
                monthCount = 0
            }
        }

        private static func minuteStart(_ date: Date) -> Date {
            Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
        }

        private static func hourStart(_ date: Date) -> Date {
            Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        }

        private static func monthStart(_ date: Date, calendar: Calendar) -> Date {
            var components = calendar.dateComponents([.year, .month], from: date)
            components.day = 1
            components.hour = 0
            components.minute = 0
            components.second = 0
            return calendar.date(from: components) ?? calendar.startOfDay(for: date)
        }

        private enum CodingKeys: String, CodingKey {
            case minuteStart, minuteCount, hourStart, hourCount
            case dayStart, dayCount, automaticDayCount, manualDayCount
            case monthStart, monthCount
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            minuteStart = try container.decode(Date.self, forKey: .minuteStart)
            minuteCount = try container.decode(Int.self, forKey: .minuteCount)
            hourStart = try container.decode(Date.self, forKey: .hourStart)
            hourCount = try container.decode(Int.self, forKey: .hourCount)
            dayStart = try container.decode(Date.self, forKey: .dayStart)
            dayCount = try container.decode(Int.self, forKey: .dayCount)
            // Existing totals came from manual and automatic requests mixed;
            // conservatively keep them in the manual bucket during migration.
            automaticDayCount = try container.decodeIfPresent(Int.self, forKey: .automaticDayCount) ?? 0
            manualDayCount = try container.decodeIfPresent(Int.self, forKey: .manualDayCount) ?? dayCount
            monthStart = try container.decode(Date.self, forKey: .monthStart)
            monthCount = try container.decode(Int.self, forKey: .monthCount)
        }
    }

    private struct FileState: Codable {
        var version: Int
        var providers: [String: Window]
        var automaticDayStart: Date?
        var automaticSearchCount: Int

        enum CodingKeys: String, CodingKey {
            case version, providers, automaticDayStart, automaticSearchCount
        }

        init(version: Int, providers: [String: Window], automaticDayStart: Date?, automaticSearchCount: Int) {
            self.version = version
            self.providers = providers
            self.automaticDayStart = automaticDayStart
            self.automaticSearchCount = automaticSearchCount
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            providers = try container.decode([String: Window].self, forKey: .providers)
            automaticDayStart = try container.decodeIfPresent(Date.self, forKey: .automaticDayStart)
            automaticSearchCount = try container.decodeIfPresent(Int.self, forKey: .automaticSearchCount) ?? 0
        }
    }

    // v1 was only produced by pre-release builds whose counters could be
    // inflated by test fixtures; v2 starts counting from zero so a stale file
    // cannot park a provider for a month.
    private static let currentVersion = 2

    /// One shared store for the app so two routers cannot double-spend the
    /// same local allowance. Tests inject their own or pass nil.
    static let shared = SearchQuotaStore()

    private let fileURL: URL?
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private var windows: [SearchProviderID: Window] = [:]
    private var automaticDayStart: Date?
    private var automaticSearchCount = 0
    private var loaded = false
    private var ledgerState: SearchQuotaLedgerState = .missing
    /// True once manual traffic has been counted while the file could not be
    /// read. Re-reading the file would then replace those counts with older
    /// on-disk numbers, so the session keeps them and asks for a relaunch
    /// instead of silently undercounting.
    private var countedWhileReadFailed = false

    init(
        fileURL: URL? = ResearchPaths.searchQuotaFile,
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar? = nil
    ) {
        self.fileURL = fileURL
        self.now = now
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        self.calendar = calendar ?? utc
    }

    /// `false` means a local window is already full; nothing should be sent.
    func consume(
        for provider: SearchProviderID,
        keyed: Bool,
        trafficClass: SearchTrafficClass = .manual,
        automaticDailyLimit: Int? = nil
    ) -> Bool {
        let date = now()
        loadIfNeeded()
        retryLedgerIfPossible()
        // An unreadable ledger cannot prove that an automatic pass still has
        // allowance. Manual traffic stays available; only unattended spend is
        // refused. The router turns this into its existing `.automaticDailyCap`
        // failure reason.
        if trafficClass.isAutomatic, ledgerState.blocksAutomaticTraffic {
            return false
        }
        rollAutomaticDay(to: date)
        if trafficClass.countsTowardAutomaticSearchCap,
           let automaticDailyLimit,
           automaticSearchCount >= automaticDailyLimit {
            return false
        }
        var window = windows[provider] ?? .empty(at: date, calendar: calendar)
        window.roll(to: date, calendar: calendar)
        let limit = SearchRateLimits.limit(for: provider, keyed: keyed)
        if let perMinute = limit.perMinute, window.minuteCount >= perMinute { return false }
        if let perHour = limit.perHour, window.hourCount >= perHour { return false }
        if let perDay = limit.perDay {
            if trafficClass.isAutomatic {
                let manualReserve = perDay / 2
                let unspentManualReserve = max(0, manualReserve - window.manualDayCount)
                if window.dayCount + 1 + unspentManualReserve > perDay { return false }
            } else if window.dayCount >= perDay {
                return false
            }
        }
        if let perMonth = limit.perMonth, window.monthCount >= perMonth { return false }
        let previousWindow = windows[provider]
        let previousAutomaticSearchCount = automaticSearchCount
        window.minuteCount += 1
        window.hourCount += 1
        window.dayCount += 1
        if trafficClass.isAutomatic { window.automaticDayCount += 1 }
        else { window.manualDayCount += 1 }
        window.monthCount += 1
        windows[provider] = window
        if trafficClass.countsTowardAutomaticSearchCap { automaticSearchCount += 1 }
        if !persist(), trafficClass.isAutomatic {
            // Nothing has been dispatched yet. A failed durable write means a
            // relaunch could replay this allowance, so automatic traffic
            // fails closed and the tentative count is rolled back instead of
            // charging a request that never went out. The file is unchanged
            // (the private writer only renames after a successful write).
            if let previousWindow {
                windows[provider] = previousWindow
            } else {
                windows.removeValue(forKey: provider)
            }
            automaticSearchCount = previousAutomaticSearchCount
            return false
        }
        if ledgerState == .ioUnavailable {
            countedWhileReadFailed = true
        }
        return true
    }

    /// Single atomic dispatch commit for `.runOnly` search traffic.
    ///
    /// All quota windows, the automatic daily counter and the attempt ticket
    /// are committed only after authorization/cancellation checks have passed
    /// and immediately before the real transport send. Quota preconditions and
    /// the short synchronous `gate` run in one actor-isolated critical section
    /// with no `await`: a quota refusal, cancellation, revocation or ticket
    /// exhaustion returns before any mutation. A durable automatic write
    /// failure rolls back both the counters and the ticket via `rollback()`.
    /// The historical `consume` path used by `.shared` callers is unchanged.
    func commitTransportDispatch(
        for provider: SearchProviderID,
        keyed: Bool,
        trafficClass: SearchTrafficClass = .manual,
        automaticDailyLimit: Int? = nil,
        gate: @escaping @Sendable () -> SearchRunGateDecision,
        rollback: @escaping @Sendable () -> Void
    ) -> SearchQuotaCommitResult {
        let date = now()
        loadIfNeeded()
        retryLedgerIfPossible()
        if trafficClass.isAutomatic, ledgerState.blocksAutomaticTraffic {
            return automaticCommitDenial(
                trafficClass: trafficClass,
                automaticDailyLimit: automaticDailyLimit
            )
        }
        rollAutomaticDay(to: date)
        if trafficClass.countsTowardAutomaticSearchCap,
           let automaticDailyLimit,
           automaticSearchCount >= automaticDailyLimit {
            return .automaticDailyCap
        }
        var window = windows[provider] ?? .empty(at: date, calendar: calendar)
        window.roll(to: date, calendar: calendar)
        let limit = SearchRateLimits.limit(for: provider, keyed: keyed)
        if let perMinute = limit.perMinute, window.minuteCount >= perMinute {
            return .quotaExhausted
        }
        if let perHour = limit.perHour, window.hourCount >= perHour {
            return .quotaExhausted
        }
        if let perDay = limit.perDay {
            if trafficClass.isAutomatic {
                let manualReserve = perDay / 2
                let unspentManualReserve = max(0, manualReserve - window.manualDayCount)
                if window.dayCount + 1 + unspentManualReserve > perDay {
                    return .quotaExhausted
                }
            } else if window.dayCount >= perDay {
                return .quotaExhausted
            }
        }
        if let perMonth = limit.perMonth, window.monthCount >= perMonth {
            return .quotaExhausted
        }

        switch gate() {
        case .granted:
            break
        case .unauthorized:
            return .unauthorized
        case .cancelled:
            return .cancelled
        case .budgetExhausted:
            return .budgetExhausted
        }

        let previousWindow = windows[provider]
        let previousAutomaticSearchCount = automaticSearchCount
        window.minuteCount += 1
        window.hourCount += 1
        window.dayCount += 1
        if trafficClass.isAutomatic { window.automaticDayCount += 1 }
        else { window.manualDayCount += 1 }
        window.monthCount += 1
        windows[provider] = window
        if trafficClass.countsTowardAutomaticSearchCap { automaticSearchCount += 1 }
        if !persist(), trafficClass.isAutomatic {
            if let previousWindow {
                windows[provider] = previousWindow
            } else {
                windows.removeValue(forKey: provider)
            }
            automaticSearchCount = previousAutomaticSearchCount
            rollback()
            return automaticCommitDenial(
                trafficClass: trafficClass,
                automaticDailyLimit: automaticDailyLimit
            )
        }
        if ledgerState == .ioUnavailable {
            countedWhileReadFailed = true
        }
        return .committed
    }

    private func automaticCommitDenial(
        trafficClass: SearchTrafficClass,
        automaticDailyLimit: Int?
    ) -> SearchQuotaCommitResult {
        if trafficClass.countsTowardAutomaticSearchCap, automaticDailyLimit != nil {
            return .automaticDailyCap
        }
        return .quotaExhausted
    }

    func automaticSearchUsage(limit: Int) -> AutomaticSearchUsage {
        let date = now()
        loadIfNeeded()
        rollAutomaticDay(to: date)
        return AutomaticSearchUsage(usedToday: automaticSearchCount, dailyLimit: limit)
    }

    func automaticSearchLimitReached(limit: Int, at date: Date? = nil) -> Bool {
        let current = date ?? now()
        loadIfNeeded()
        retryLedgerIfPossible()
        guard !ledgerState.blocksAutomaticTraffic else { return true }
        rollAutomaticDay(to: current)
        return automaticSearchCount >= limit
    }

    /// Settings/diagnostics view of the local ledger. `missing` and
    /// `available` both permit automatic traffic; every other value means the
    /// counters could not be verified. A transient read/write problem is
    /// retried once so opening the pane can recover without a relaunch.
    func ledgerAvailability() -> SearchQuotaLedgerState {
        loadIfNeeded()
        retryLedgerIfPossible()
        return ledgerState
    }

    func snapshot(
        for provider: SearchProviderID,
        keyed: Bool,
        at date: Date? = nil
    ) -> SearchQuotaSnapshot {
        let current = date ?? now()
        loadIfNeeded()
        var window = windows[provider] ?? .empty(at: current, calendar: calendar)
        window.roll(to: current, calendar: calendar)
        let limit = SearchRateLimits.limit(for: provider, keyed: keyed)
        return SearchQuotaSnapshot(
            usedToday: window.dayCount,
            dailyLimit: limit.perDay,
            usedThisMonth: window.monthCount,
            monthlyLimit: limit.perMonth
        )
    }

    /// Used when a `402` proves the vendor allowance is gone. The local
    /// counters jump to the limit so the provider is skipped until the window
    /// rolls over, even if the vendor's counter and ours disagree.
    func exhaust(for provider: SearchProviderID, keyed: Bool) {
        let date = now()
        loadIfNeeded()
        var window = windows[provider] ?? .empty(at: date, calendar: calendar)
        window.roll(to: date, calendar: calendar)
        let limit = SearchRateLimits.limit(for: provider, keyed: keyed)
        if let perDay = limit.perDay { window.dayCount = max(window.dayCount, perDay) }
        if let perMonth = limit.perMonth { window.monthCount = max(window.monthCount, perMonth) }
        if let perHour = limit.perHour { window.hourCount = max(window.hourCount, perHour) }
        if let perMinute = limit.perMinute { window.minuteCount = max(window.minuteCount, perMinute) }
        windows[provider] = window
        persist()
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL else {
            ledgerState = .missing
            return
        }
        // Read directly instead of treating `fileExists` as authority: a
        // permission error must not look like a first launch and silently
        // reopen automatic spending. Only a real "no such file" is missing.
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            ledgerState = .missing
            return
        } catch {
            ledgerState = .ioUnavailable
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? Int else {
            ledgerState = .corrupt
            return
        }
        guard version <= Self.currentVersion else {
            // Newer build's file. Keep the bytes; this build must not rewrite
            // a shape it does not understand.
            ledgerState = .unsupportedVersion(version)
            return
        }
        guard version == Self.currentVersion else {
            // Older formats are our own pre-release counters. Resetting them
            // is intentional (a stale file must not park a provider for a
            // month); the next persist heals the file to the current version.
            ledgerState = .available
            return
        }
        guard let state = try? JSONDecoder().decode(FileState.self, from: data) else {
            ledgerState = .corrupt
            return
        }
        windows = Dictionary(
            uniqueKeysWithValues: state.providers.compactMap { raw, window in
                guard let provider = SearchProviderID(rawValue: raw) else { return nil }
                return (provider, window)
            }
        )
        automaticDayStart = state.automaticDayStart
        automaticSearchCount = state.automaticSearchCount
        ledgerState = .available
        rollAutomaticDay(to: now())
    }

    /// Recovers a transient ledger problem without a relaunch. A read failure
    /// is re-read; a failed write is retried with the counters already held in
    /// memory, so a retry never double-counts a dispatch.
    private func retryLedgerIfPossible() {
        switch ledgerState {
        case .ioUnavailable:
            // Re-reading is safe only before manual traffic has been counted
            // in memory; otherwise it would replace those counts with older
            // on-disk numbers. A relaunch starts from the file again.
            guard !countedWhileReadFailed else { return }
            loaded = false
            loadIfNeeded()
        case .persistenceFailed:
            _ = persist()
        case .missing, .available, .corrupt, .unsupportedVersion:
            break
        }
    }

    private func rollAutomaticDay(to date: Date) {
        let day = calendar.startOfDay(for: date)
        guard automaticDayStart != day else { return }
        automaticDayStart = day
        automaticSearchCount = 0
    }

    @discardableResult
    private func persist() -> Bool {
        guard let fileURL else { return true }
        // Never replace bytes this build could not read: a corrupt file is
        // evidence for a later repair, and a newer version belongs to a newer
        // build. The in-memory counters still guard this session.
        guard ledgerState.allowsRewrite else { return false }
        let state = FileState(
            version: Self.currentVersion,
            providers: Dictionary(uniqueKeysWithValues: windows.map { ($0.key.rawValue, $0.value) }),
            automaticDayStart: automaticDayStart,
            automaticSearchCount: automaticSearchCount
        )
        guard let data = try? JSONEncoder().encode(state) else { return false }
        do {
            try PrivateFile.write(data, to: fileURL, durable: false)
            ledgerState = .available
            countedWhileReadFailed = false
            return true
        } catch {
            // The private writer renames last, so a failure leaves the previous
            // counters intact. Automatic dispatch is refused and rolled back
            // by the caller; manual traffic stays available and its next write
            // retries this one.
            ledgerState = .persistenceFailed
            return false
        }
    }
}
