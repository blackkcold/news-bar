import SwiftUI

/// 隐私与数据 → 研究数据. History and temp-cache limits are enforced immediately; a
/// lower limit asks for confirmation with the exact deletion count first.
struct ResearchDataSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.cacheClearAction) private var cacheClearAction
    @Environment(\.researchHistoryClearAction) private var researchHistoryClearAction

    @State private var recordsBytes: Int64 = 0
    @State private var cacheBytes: Int64 = 0
    @State private var quotaLedgerState: SearchQuotaLedgerState = .missing
    @State private var pendingLimit: PendingLimit?
    @State private var showsClearHistory = false
    @State private var showsClearCache = false
    @State private var showsClearAll = false
    @State private var message: String?

    private enum PendingLimit: Identifiable {
        case history(limit: Int, removals: Int)
        case retention(days: Int, removals: Int)
        case cache(megabytes: Int, files: Int)

        var id: String {
            switch self {
            case .history: return "history"
            case .retention: return "retention"
            case .cache: return "cache"
            }
        }
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        Group {
            Section {
                storageRow(recordsStorageLabel, bytes: recordsBytes)
                storageRow("research.data.cache".localized, bytes: cacheBytes)
            } header: {
                Text("research.data.storage".localized)
            } footer: {
                Text(
                    localized(
                        "「研究记录」包含报告版本、分析状态与本地搜索索引；临时缓存单独计算。",
                        "Research records include archived versions, analysis state and the local search index; temp cache is counted separately."
                    )
                )
            }

            if let diagnostic = quotaLedgerDiagnostic {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(diagnostic.title)
                                .font(.system(size: 11, weight: .medium))
                            Text(diagnostic.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(localized("自动检索配额", "Automatic research quota"))
                }
            }

            Section {
                Picker("research.data.historyLimit".localized, selection: historyLimitBinding) {
                    ForEach(Array(AppSettings.validResearchHistoryLimits).sorted(), id: \.self) { value in
                        Text(L10n.string("research.data.items", language: settings.appLanguage, value))
                            .tag(value)
                    }
                }
                Picker("research.data.retention".localized, selection: retentionBinding) {
                    ForEach(Array(AppSettings.validResearchRetentionDays).sorted(), id: \.self) { value in
                        Text(
                            value == 0
                                ? L10n.string("research.data.retentionForever", language: settings.appLanguage)
                                : L10n.string("research.data.days", language: settings.appLanguage, value)
                        )
                        .tag(value)
                    }
                }
            } header: {
                Text("research.data.history".localized)
            } footer: {
                Text("research.data.history.footer".localized)
            }

            Section {
                Picker("research.data.cacheSize".localized, selection: cacheSizeBinding) {
                    ForEach(Array(AppSettings.validResearchTempCacheMB).sorted(), id: \.self) { value in
                        Text(L10n.string("research.data.megabytes", language: settings.appLanguage, value))
                            .tag(value)
                    }
                }
                Picker("research.data.cacheTTL".localized, selection: cacheTTLBinding) {
                    ForEach(Array(AppSettings.validResearchTempCacheTTL).sorted(), id: \.self) { value in
                        Text(L10n.string("research.data.hours", language: settings.appLanguage, value))
                            .tag(value)
                    }
                }
            } header: {
                Text("research.data.cache".localized)
            } footer: {
                Text("research.data.cache.footer".localized)
            }

            Section {
                Button("research.data.clearHistory".localized, role: .destructive) {
                    showsClearHistory = true
                }
                Button("research.data.clearCache".localized, role: .destructive) {
                    showsClearCache = true
                }
                Button("research.data.clearAll".localized, role: .destructive) {
                    showsClearAll = true
                }
            } header: {
                Text("research.data.actions".localized)
            } footer: {
                Text("research.data.actions.footer".localized)
            }

            if let message {
                Section {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task { await refreshStorage() }
        .onReceive(NotificationCenter.default.publisher(for: .researchRecordsChanged)) { _ in
            Task { await refreshStorage() }
        }
        .confirmationDialog(
            "research.data.clearHistory.title".localized,
            isPresented: $showsClearHistory,
            titleVisibility: .visible
        ) {
            Button("research.data.clear".localized, role: .destructive) {
                clearHistory()
            }
            Button("research.data.cancel".localized, role: .cancel) {}
        } message: {
            Text("research.data.clearHistory.message".localized)
        }
        .confirmationDialog(
            "research.data.clearCache.title".localized,
            isPresented: $showsClearCache,
            titleVisibility: .visible
        ) {
            Button("research.data.clear".localized, role: .destructive) {
                clearCache()
            }
            Button("research.data.cancel".localized, role: .cancel) {}
        } message: {
            Text("research.data.clearCache.message".localized)
        }
        .confirmationDialog(
            "research.data.clearAll.title".localized,
            isPresented: $showsClearAll,
            titleVisibility: .visible
        ) {
            Button("research.data.clear".localized, role: .destructive) {
                clearAllCaches()
            }
            Button("research.data.cancel".localized, role: .cancel) {}
        } message: {
            Text("research.data.clearAll.message".localized)
        }
        .alert(item: $pendingLimit) { pending in
            Alert(
                title: Text("research.data.confirm.title".localized),
                message: Text(confirmationMessage(pending)),
                primaryButton: .destructive(Text("research.data.confirm.apply".localized)) {
                    apply(pending)
                },
                secondaryButton: .cancel(Text("research.data.cancel".localized))
            )
        }
    }

    // MARK: - Bindings

    private var historyLimitBinding: Binding<Int> {
        Binding(
            get: { settings.researchHistoryLimit },
            set: { newValue in
                guard newValue < settings.researchHistoryLimit else {
                    applyImmediately { settings.researchHistoryLimit = newValue }
                    return
                }
                Task { @MainActor in
                    let removals = await ResearchMaintenance.shared.previewHistoryRemoval(
                        settings: settings,
                        historyLimit: newValue,
                        retentionDays: settings.researchRetentionDays
                    )
                    if removals > 0 {
                        pendingLimit = .history(limit: newValue, removals: removals)
                    } else {
                        applyImmediately { settings.researchHistoryLimit = newValue }
                    }
                }
            }
        )
    }

    private var retentionBinding: Binding<Int> {
        Binding(
            get: { settings.researchRetentionDays },
            set: { newValue in
                guard newValue > 0,
                      settings.researchRetentionDays == 0 || newValue < settings.researchRetentionDays else {
                    applyImmediately { settings.researchRetentionDays = newValue }
                    return
                }
                Task { @MainActor in
                    let removals = await ResearchMaintenance.shared.previewHistoryRemoval(
                        settings: settings,
                        historyLimit: settings.researchHistoryLimit,
                        retentionDays: newValue
                    )
                    if removals > 0 {
                        pendingLimit = .retention(days: newValue, removals: removals)
                    } else {
                        applyImmediately { settings.researchRetentionDays = newValue }
                    }
                }
            }
        )
    }

    private var cacheSizeBinding: Binding<Int> {
        Binding(
            get: { settings.researchTempCacheMB },
            set: { newValue in
                guard newValue < settings.researchTempCacheMB else {
                    applyImmediately { settings.researchTempCacheMB = newValue }
                    return
                }
                Task { @MainActor in
                    let stats = await ResearchMaintenance.shared.previewCacheRemoval(
                        maxBytes: Int64(newValue) * 1024 * 1024
                    )
                    if stats.removedFiles > 0 {
                        pendingLimit = .cache(megabytes: newValue, files: stats.removedFiles)
                    } else {
                        applyImmediately { settings.researchTempCacheMB = newValue }
                    }
                }
            }
        )
    }

    private var cacheTTLBinding: Binding<Int> {
        Binding(
            get: { settings.researchTempCacheTTLHours },
            set: { newValue in
                settings.researchTempCacheTTLHours = newValue
                Task { @MainActor in
                    await ResearchCacheStore.shared.setPagesTTL(hours: newValue)
                }
            }
        )
    }

    // MARK: - Actions

    private func applyImmediately(_ change: () -> Void) {
        change()
        Task { @MainActor in
            await runMaintenance()
        }
    }

    private func apply(_ pending: PendingLimit) {
        switch pending {
        case .history(let limit, _):
            settings.researchHistoryLimit = limit
        case .retention(let days, _):
            settings.researchRetentionDays = days
        case .cache(let megabytes, _):
            settings.researchTempCacheMB = megabytes
        }
        pendingLimit = nil
        Task { @MainActor in
            await runMaintenance()
        }
    }

    private func runMaintenance() async {
        var excluding = ResearchCoordinator.shared.activeRecordIDs()
        if let selected = ResearchSelectionTracker.shared.selectedID {
            excluding.insert(selected)
        }
        await ResearchMaintenance.shared.runEnforcement(
            settings: settings,
            excluding: excluding
        )
        NotificationCenter.default.post(name: .researchRecordsChanged, object: nil)
        await refreshStorage()
    }

    private func clearHistory() {
        Task { @MainActor in
            guard let clear = researchHistoryClearAction else {
                message = "research.data.clearFailed".localized
                return
            }
            let result = await clear()
            message = result.isComplete
                ? "research.data.clearedHistory".localized
                : "research.data.clearFailed".localized
            NotificationCenter.default.post(name: .researchRecordsChanged, object: nil)
            await refreshStorage()
        }
    }

    private func clearCache() {
        Task { @MainActor in
            let receipt = await ResearchCacheCoordinator.clearAll()
            message = receipt.isComplete
                ? "research.data.clearedCache".localized
                : "research.data.clearFailed".localized
            await refreshStorage()
        }
    }

    private func clearAllCaches() {
        cacheClearAction?()
        Task { @MainActor in
            let receipt = await ResearchCacheCoordinator.clearAll()
            message = receipt.isComplete
                ? "research.data.clearedAll".localized
                : "research.data.clearFailed".localized
            await refreshStorage()
        }
    }

    private func refreshStorage() async {
        let records = await ResearchStore.shared.storageFootprint()
        let cache = await ResearchCacheStore.shared.totalBytes()
        quotaLedgerState = await SearchQuotaStore.shared.ledgerAvailability()
        recordsBytes = records
        cacheBytes = cache
    }

    // MARK: - Helpers

    /// The storage row now covers the workbench layer too (archived report
    /// versions, analysis state, local search index), so the label says so
    /// instead of implying only `records/` is counted.
    private var recordsStorageLabel: String {
        localized("研究记录、报告版本与工作台数据", "Research records, report versions & workbench data")
    }

    /// Inline bilingual copy for this narrow diagnostic. Shared localization
    /// files are owned elsewhere; the repo already uses inline `zh/en` strings
    /// in views for one-off text.
    private func localized(_ chinese: String, _ english: String) -> String {
        settings.appLanguage == .en ? english : chinese
    }

    private struct QuotaLedgerDiagnostic {
        let title: String
        let detail: String
    }

    /// A ledger that cannot be verified is **not** an exhausted allowance.
    /// The copy says so explicitly and keeps manual search available.
    private var quotaLedgerDiagnostic: QuotaLedgerDiagnostic? {
        switch quotaLedgerState {
        case .missing, .available:
            return nil
        case .corrupt:
            return QuotaLedgerDiagnostic(
                title: localized("本地配额账本已损坏", "Local quota ledger is damaged"),
                detail: localized(
                    "自动检索已暂停以避免超额花费——这不是额度用尽。手动检索仍可使用；修复或移除损坏的账本文件后重启应用即可恢复。",
                    "Automatic research is paused to avoid overspending — this is not an exhausted allowance. Manual searches still work; repair or remove the damaged ledger file and relaunch to recover."
                )
            )
        case .ioUnavailable:
            return QuotaLedgerDiagnostic(
                title: localized("本地配额账本暂时无法读取", "Local quota ledger cannot be read"),
                detail: localized(
                    "自动检索已暂停（不是额度用尽）；手动检索仍可使用。请检查磁盘权限或剩余空间，修复后重试；必要时重启应用。",
                    "Automatic research is paused (this is not an exhausted allowance); manual searches still work. Check disk permissions or free space and retry — a relaunch may be needed."
                )
            )
        case .persistenceFailed:
            return QuotaLedgerDiagnostic(
                title: localized("本地配额账本无法写入", "Local quota ledger cannot be written"),
                detail: localized(
                    "自动检索已暂停（不是额度用尽），以免重启后重复花费；计数保留在内存中，写入恢复后自动继续。手动检索仍可使用。",
                    "Automatic research is paused (this is not an exhausted allowance) so a relaunch cannot replay unrecorded spending. Counters stay in memory and resume once writing recovers; manual searches still work."
                )
            )
        case .unsupportedVersion:
            return QuotaLedgerDiagnostic(
                title: localized("配额账本来自更新版本", "Quota ledger comes from a newer version"),
                detail: localized(
                    "自动检索已暂停以免误判额度；手动检索仍可使用。请升级 NewsBar 后恢复。",
                    "Automatic research is paused to avoid misreading the allowance; manual searches still work. Upgrade NewsBar to recover."
                )
            )
        }
    }

    private func storageRow(_ title: String, bytes: Int64) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(Self.byteFormatter.string(fromByteCount: bytes))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private func confirmationMessage(_ pending: PendingLimit) -> String {
        switch pending {
        case .history(_, let removals), .retention(_, let removals):
            return L10n.string(
                "research.data.confirm.records",
                language: settings.appLanguage,
                removals
            )
        case .cache(_, let files):
            return L10n.string(
                "research.data.confirm.cacheFiles",
                language: settings.appLanguage,
                files
            )
        }
    }
}
