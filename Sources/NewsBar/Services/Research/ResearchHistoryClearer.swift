import Foundation

/// Executes the staged "clear research history" flow. Split from the
/// orchestrator so every failure point can be exercised without a live app.
///
/// Order is part of the contract:
/// 1. durable intent
/// 2. stop research
/// 3. withdraw research-owned pending notifications
/// 4. cache (search + pages)
/// 5. authoritative records
/// 6. workspace versions/state/links
/// 7. legacy artifacts (notification de-duplication and interest data stay)
/// 8. verify, then remove the intent last
@MainActor
struct ResearchHistoryClearer {
    let store: any ResearchPersisting
    let cache: ResearchCacheStore
    let intentStore: ResearchClearIntentStore
    var cancelResearch: () -> Void
    /// Returns `true` only when the cleared artifact set was durably written.
    var clearArtifacts: () async -> Bool
    var verifyArtifactsCleared: () -> Bool
    /// Removes research-owned pending system notifications and app queue rows
    /// without touching event/news dedup keys or the repeating daily schedule.
    /// Defaulted to failure so an unwired call site cannot claim a withdrawal.
    var withdrawResearchNotifications: () async -> Bool = { false }
    /// Clears the separate workspace version/index layer. `.cleared` and
    /// `.alreadyEmpty` are the only successful outcomes; a skip that was not
    /// verified empty fails the clear so the intent can retry. Defaulted to
    /// `.blocked` so an unwired call site fails closed.
    var clearWorkspace: () async -> WorkspaceHistoryClearOutcome = { .blocked }

    func run(existing: ResearchClearIntent?, generation: Int) async -> ResearchClearResult {
        var intent: ResearchClearIntent
        if let existing {
            // A replay keeps its operation identity. Only a damaged intent
            // (no generation) may adopt the caller's monotonic generation.
            intent = existing
            if intent.generation <= 0 {
                intent.generation = max(1, generation)
            }
        } else {
            intent = ResearchClearIntent.make(
                generation: max(1, generation),
                at: Date()
            )
        }
        intent.stage = .prepared
        do {
            try intentStore.save(intent)
        } catch {
            return ResearchClearResult(error: "clear intent could not be written")
        }

        cancelResearch()

        var result = ResearchClearResult()

        // Withdraw research-owned pending notifications before their source
        // records disappear. A failure keeps the intent pending and surfaces as
        // a retry instead of silently leaving stale research payloads queued.
        guard await withdrawResearchNotifications() else {
            result.error = "research notifications could not be withdrawn"
            return result
        }

        // Persist the one-time import marker before anything is deleted. If
        // this write fails, the flow stops here: artifacts are still intact
        // and the next launch may retry normally.
        guard await store.updateMeta({ $0.legacyImportVersion = 1 }) else {
            result.error = "legacy import marker could not be written"
            return result
        }

        // One cleanup path: the coordinator clears the on-disk store (bumping
        // the write epoch so an in-flight write cannot restore it) and the
        // in-memory hit layer, then reports whether anything survived.
        let receipt = await ResearchCacheCoordinator.clearAll(cache: cache)
        guard receipt.isComplete else {
            result.error = "search/pages cache still has files"
            return result
        }
        result.cacheCleared = true
        advance(&intent, to: .cacheCleared)

        do {
            try await store.deleteAll()
        } catch {
            result.error = "record deletion failed"
            return result
        }
        guard await store.index().isEmpty else {
            result.error = "records remain after deletion"
            return result
        }
        advance(&intent, to: .recordsDeleted)

        let workspace = await clearWorkspace()
        guard workspace.isSuccess else {
            result.error = "workspace versions/index were not cleared"
            return result
        }

        guard await clearArtifacts() else {
            result.error = "legacy artifacts were not persisted as cleared"
            return result
        }
        guard verifyArtifactsCleared() else {
            result.error = "legacy artifacts remain"
            return result
        }
        result.artifactsCleared = true
        advance(&intent, to: .artifactsCleared)

        let finalRecords = await store.index()
        guard finalRecords.isEmpty, verifyArtifactsCleared() else {
            result.error = "clear verification failed"
            return result
        }
        // Keep the operation identity on the final write so a crash after the
        // verification cannot start a different replay.
        intent.stage = .verified
        do {
            try intentStore.save(intent)
            try intentStore.clear()
        } catch {
            result.error = "clear intent could not be removed"
            return result
        }

        result.isComplete = true
        return result
    }

    private func advance(_ intent: inout ResearchClearIntent, to stage: ResearchClearIntent.Stage) {
        intent.stage = stage
        // A failed stage write is not fatal: the next launch replays the
        // idempotent stages from `prepared`. The final removal is strict.
        try? intentStore.save(intent)
    }
}
