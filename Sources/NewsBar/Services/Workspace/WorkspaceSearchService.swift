import Foundation

/// Local-first workspace search. `searchLocal` never constructs or calls a
/// search provider; `searchWeb` is only for an explicit user action and uses
/// the shared `ManualSearchGateway`.
@MainActor
final class WorkspaceSearchService {
    private let store: any WorkspacePersisting
    private let index: WorkspaceSearchIndex
    private let researchStore: any ResearchPersisting
    private let eventStore: any NewsEventPersisting
    private let archiveStore: AISearchArchiveStore
    private let gateway: ManualSearchGateway
    private var subjectsByID: [String: WorkspaceSubject] = [:]
    private var subjectsByRecordID: [String: String] = [:]
    /// Light read-state projection. The full `ResearchRecord` (report,
    /// evidence, prose) is never retained for the search surface.
    private var readStateByRecordID: [String: Bool] = [:]
    /// Per-record searchable version, used by the single-record fast path to
    /// tell a progress/read-only write from a publication, rename or link.
    private var recordSearchVersions: [String: String] = [:]
    /// Aliases and seed title are indexed as body text but are not in the light
    /// projection digest. This fingerprint is captured whenever a full record
    /// is read, so a same-count alias swap or seed-title fill is not missed on
    /// the record-scoped fast path.
    private var recordDetailFingerprints: [String: String] = [:]
    private var activeResearchRunsBySubjectID: [String: [WorkspaceSearchRunSnapshot]] = [:]
    private var recordChangeInFlight: Set<String> = []
    private var recordChangePending: Set<String> = []
    /// Set when a change is searchable but not visible to the light digest
    /// (currently alias/seed-title body text). Forces the next reload to build
    /// even when the digest matches.
    private var rebuildRequested = false
    /// Thread-safe mailbox filled synchronously by NotificationCenter on the
    /// posting thread. Reload reads it before publishing; nothing here assumes
    /// the service executor.
    private let changeMailbox = ChangeMailbox()
    private var handledStructuralEpoch: UInt64 = 0
    private var didLoadIndex = false
    /// Monotonic dirty counter. A reload captures it and refuses to publish if
    /// anything changed (especially a history clear) while it was reading.
    private var revision = 0
    private var reloadTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(
        store: any WorkspacePersisting = WorkspaceSubjectStore.shared,
        index: WorkspaceSearchIndex = .shared,
        researchStore: any ResearchPersisting = ResearchStore.shared,
        eventStore: any NewsEventPersisting = NewsEventStore.shared,
        archiveStore: AISearchArchiveStore = AISearchArchiveStore(),
        gateway: ManualSearchGateway = ManualSearchGateway()
    ) {
        self.store = store
        self.index = index
        self.researchStore = researchStore
        self.eventStore = eventStore
        self.archiveStore = archiveStore
        self.gateway = gateway
        observeChanges()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func observeChanges() {
        let names: [Notification.Name] = [
            .researchWorkspaceChanged,
            .researchRecordsChanged,
            .newsEventsChanged,
            .aiSearchArchiveChanged,
        ]
        let mailbox = changeMailbox
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                // Delivered synchronously on the posting thread. Only the
                // lock-protected mailbox is touched here; the actor hop below
                // reads it. A clear therefore fences an in-flight rebuild
                // immediately, without assuming this callback is on the main
                // actor.
                mailbox.enqueue(
                    name: notification.name,
                    recordID: notification.userInfo?[ResearchChangeKey.recordID] as? String
                )
                Task { @MainActor [weak self] in
                    self?.drainMailbox()
                }
            }
            observers.append(token)
        }
    }

    private func drainMailbox() {
        let epoch = changeMailbox.epoch
        if epoch != handledStructuralEpoch {
            handledStructuralEpoch = epoch
            markDirty()
        }
        // While a reload is reading, records stay queued for its validation
        // step instead of forcing a retry on every progress tick.
        guard didLoadIndex else { return }
        let recordIDs = changeMailbox.takeRecordIDs()
        guard !recordIDs.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for recordID in recordIDs {
                await self.recordDidChange(recordID: recordID)
            }
        }
    }

    /// Invalidates immediately and drops the old subject snapshot so a reader
    /// cannot show pre-clear follow state.
    func markDirty() {
        revision += 1
        didLoadIndex = false
        subjectsByID.removeAll()
        subjectsByRecordID.removeAll()
        readStateByRecordID.removeAll()
        activeResearchRunsBySubjectID.removeAll()
        // `recordSearchVersions`, `recordDetailFingerprints`, the record
        // mailbox and `rebuildRequested` survive: they are the baseline that
        // lets the next reload classify a mid-read progress tick as
        // non-searchable instead of restarting the build.
    }

    func reloadIndex() async {
        markDirty()
        await reloadIfNeeded()
    }

    private func reloadIfNeeded() async {
        // A clear or another change can invalidate the reload while it is
        // reading. Retry a bounded number of times instead of returning a
        // half-built index to the reader.
        var attempts = 0
        while !didLoadIndex, attempts < 3 {
            attempts += 1
            if let existing = reloadTask {
                await existing.value
                continue
            }
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.performReload()
            }
            reloadTask = task
            await task.value
            reloadTask = nil
        }
    }

    private func performReload() async {
        let expectedRevision = revision
        let expectedEpoch = changeMailbox.epoch
        // Any structural change already reflected in `revision` is accounted
        // for by this reload; later epochs must fence it.
        handledStructuralEpoch = expectedEpoch
        let expectedGeneration = await index.beginRebuild()

        _ = await store.bootstrap()
        let subjects = await store.subjects()
        // The light projection is enough to tell whether searchable record
        // content changed. Full records (reports, evidence, prose) are read
        // only when a rebuild is actually required.
        let entries = await researchStore.index()

        // Search is a read path. The lazily-created baseline report version is
        // written by the workbench when it opens a subject and by the research
        // launcher when it starts a run, not by a query. Keeping that write out
        // of `performReload` means typing in the reader's search box can never
        // modify the workspace store.
        let events = (try? await eventStore.events()) ?? []
        await archiveStore.prepare()
        let answers = await archiveStore.all()

        guard revision == expectedRevision else { return }

        let sourceDigest = Self.sourceDigest(
            subjects: subjects,
            records: entries,
            events: events,
            answers: answers
        )
        let digestRequiresRebuild = await index.needsRebuild(sourceDigest: sourceDigest)
        let requiresRebuild = rebuildRequested || digestRequiresRebuild
        guard revision == expectedRevision else { return }

        var activeRecords: [ResearchRecord] = []
        if requiresRebuild {
            let records = await researchStore.records()
            guard revision == expectedRevision else { return }
            let committed = await index.rebuild(
                subjects: subjects,
                records: records,
                events: events,
                answers: answers,
                now: Date(),
                sourceDigest: sourceDigest,
                generation: expectedGeneration
            )
            guard committed, revision == expectedRevision else { return }
            // The rebuild read every authoritative record, so this is the
            // strongest baseline for body-only fields (aliases, seed title)
            // that the light projection does not expose.
            recordDetailFingerprints = Dictionary(
                uniqueKeysWithValues: records.map { ($0.id, Self.detailFingerprint(for: $0)) }
            )
            activeRecords = records.filter { $0.status.isActive }
        } else {
            // The searchable snapshot already matches. Only active runs need
            // their heavier record body so their progress stays current.
            for entry in entries where entry.status.isActive {
                if let record = await researchStore.record(id: entry.id) {
                    activeRecords.append(record)
                }
            }
            guard revision == expectedRevision else { return }
        }

        // Record writes may have arrived while this reload was reading. They
        // were queued instead of invalidating the read (progress ticks would
        // otherwise starve a cold rebuild). Each one is classified against the
        // projection this snapshot was built from and the previous baseline;
        // only a searchable difference drops the snapshot.
        guard let validatedRecordIDs = await validatePendingRecordChanges(
            against: entries,
            expectedRevision: expectedRevision,
            expectedEpoch: expectedEpoch
        ) else { return }

        guard revision == expectedRevision,
              changeMailbox.epoch == expectedEpoch else { return }

        let recordSubjects = Dictionary(
            subjects.flatMap { subject in
                subject.researchRecordIDs.map { ($0, subject.id) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        subjectsByID = Dictionary(
            uniqueKeysWithValues: subjects.map { ($0.id, $0) }
        )
        subjectsByRecordID = recordSubjects
        readStateByRecordID = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.id, $0.isRead) }
        )
        recordSearchVersions = Dictionary(
            uniqueKeysWithValues: entries.map {
                ($0.id, Self.searchVersion(for: $0))
            }
        )
        activeResearchRunsBySubjectID = Dictionary(grouping: activeRecords.compactMap { record in
            guard let subjectID = recordSubjects[record.id] else { return nil }
            return Self.snapshot(record: record, subjectID: subjectID)
        }, by: \.subjectID)
        didLoadIndex = true
        rebuildRequested = false

        // Apply queued progress/read writes to the fresh projections. A write
        // that slipped in after validation is classified here; if it is a
        // publication, recordDidChange invalidates before the next search.
        let deferredRecordIDs = validatedRecordIDs.union(changeMailbox.takeRecordIDs())
        guard !deferredRecordIDs.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for recordID in deferredRecordIDs {
                await self.recordDidChange(recordID: recordID)
            }
        }
    }

    /// Classifies record notifications that arrived during a reload. A record
    /// whose searchable version still matches the projection this snapshot was
    /// built from (and the last full-record baseline) is progress or a read
    /// flip, so it does not invalidate the read. Publication, rename, seed or
    /// body-only changes abort the attempt and the retry builds from them.
    private func validatePendingRecordChanges(
        against entries: [ResearchIndexEntry],
        expectedRevision: Int,
        expectedEpoch: UInt64
    ) async -> Set<String>? {
        let entryVersions = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.id, Self.searchVersion(for: $0)) }
        )
        var validatedIDs: Set<String> = []

        while true {
            guard changeMailbox.epoch == expectedEpoch else { return nil }
            let pending = changeMailbox.takeRecordIDs()
            guard !pending.isEmpty else { return validatedIDs }

            for recordID in pending {
                guard let record = await researchStore.record(id: recordID) else {
                    // Deleted records must drop their documents.
                    return nil
                }
                guard revision == expectedRevision,
                      changeMailbox.epoch == expectedEpoch else { return nil }

                let version = Self.searchVersion(for: record)
                guard entryVersions[recordID] == version else { return nil }
                if let baseline = recordSearchVersions[recordID],
                   baseline != version {
                    return nil
                }
                if let detail = recordDetailFingerprints[recordID],
                   detail != Self.detailFingerprint(for: record) {
                    // Body-only text is invisible to the light digest, so the
                    // retry must build even though the digest will match.
                    rebuildRequested = true
                    return nil
                }
            }
            validatedIDs.formUnion(pending)
        }
    }

    func searchLocal(
        _ text: String,
        scopes: WorkspaceSearchScope,
        limit: Int = 20
    ) async -> WorkspaceSearchResponse {
        if !didLoadIndex {
            await reloadIfNeeded()
        }
        guard didLoadIndex else {
            return WorkspaceSearchResponse(results: [], isLocalOnly: true, truncated: false)
        }
        let response = await index.search(text: text, scopes: scopes, limit: limit)
        let enriched = response.results.map { result -> WorkspaceSearchResult in
            guard case let .subject(id, title, snippet, _) = result else { return result }
            return .subject(
                id: id,
                title: title,
                snippet: snippet,
                isFollowed: subjectsByID[id]?.isFollowed ?? false
            )
        }
        let enrichedPartial = response.partialResults.map { result -> WorkspaceSearchResult in
            guard case let .subject(id, title, snippet, _) = result else { return result }
            return .subject(
                id: id,
                title: title,
                snippet: snippet,
                isFollowed: subjectsByID[id]?.isFollowed ?? false
            )
        }
        let metadata = response.metadata.mapValues { item -> WorkspaceSearchResultMetadata in
            WorkspaceSearchResultMetadata(
                resultID: item.resultID,
                snippet: item.snippet,
                sourceName: item.sourceName,
                publishedAt: item.publishedAt,
                isRead: isRead(for: item.resultID) ?? item.isRead,
                quality: item.quality,
                identityKey: item.identityKey
            )
        }
        let subjectIDs = Set((enriched + enrichedPartial).compactMap(\.associatedSubjectID))
        return WorkspaceSearchResponse(
            results: enriched,
            isLocalOnly: true,
            truncated: response.truncated,
            subjectTitles: Dictionary(uniqueKeysWithValues: subjectIDs.compactMap { id in
                guard let subject = subjectsByID[id] else { return nil }
                return (id, subject.title)
            }),
            activeResearchRuns: subjectIDs.sorted().flatMap { activeResearchRunsBySubjectID[$0] ?? [] },
            partialResults: enrichedPartial,
            metadata: metadata
        )
    }

    /// Read state only where the source really has one. A report owns an
    /// `isRead` flag; an evidence row or an answer has no independent read
    /// state, so it stays `nil` instead of being guessed.
    private func isRead(for resultID: String) -> Bool? {
        guard resultID.hasPrefix("report:") else { return nil }
        let recordID = String(resultID.dropFirst("report:".count))
        return readStateByRecordID[recordID]
    }

    /// One record write arrived. Progress ticks and read flips only refresh the
    /// light projections; a publication, rename or seed change invalidates the
    /// index instead of rebuilding it synchronously for every tick.
    func recordDidChange(recordID: String) async {
        guard didLoadIndex else { return }
        // The model and the search service both observe the same notification,
        // and a running record can notify faster than one record read. Coalesce
        // per record instead of stacking duplicate reads.
        if recordChangeInFlight.contains(recordID) {
            recordChangePending.insert(recordID)
            return
        }
        recordChangeInFlight.insert(recordID)
        defer {
            recordChangeInFlight.remove(recordID)
            if recordChangePending.remove(recordID) != nil {
                Task { @MainActor [weak self] in
                    await self?.recordDidChange(recordID: recordID)
                }
            }
        }

        let expectedRevision = revision
        guard let record = await researchStore.record(id: recordID) else {
            guard revision == expectedRevision, didLoadIndex else { return }
            // The record disappeared: its documents must not survive.
            markDirty()
            return
        }
        guard revision == expectedRevision, didLoadIndex else { return }

        let version = Self.searchVersion(for: record)
        let detail = Self.detailFingerprint(for: record)
        let previousVersion = recordSearchVersions[recordID]
        let previousDetail = recordDetailFingerprints[recordID]
        recordSearchVersions[recordID] = version
        recordDetailFingerprints[recordID] = detail
        readStateByRecordID[recordID] = record.isRead

        let versionChanged = previousVersion != version
        // A missing baseline is treated conservatively only when the record
        // actually carries body-only text, so a single rebuild establishes it.
        let detailChanged = previousDetail.map { $0 != detail }
            ?? (!record.aliases.isEmpty || !record.seed.title.isEmpty)

        guard !versionChanged, !detailChanged else {
            // The light digest cannot see a same-count alias swap or a
            // seed-title fill, so ask for a build even when the digest will
            // match afterwards.
            if detailChanged, !versionChanged {
                rebuildRequested = true
            }
            markDirty()
            return
        }
        applyActiveRun(record)
    }

    private func applyActiveRun(_ record: ResearchRecord) {
        guard record.status.isActive, let subjectID = subjectsByRecordID[record.id] else {
            removeActiveRun(recordID: record.id)
            return
        }
        let snapshot = Self.snapshot(record: record, subjectID: subjectID)
        var runs = activeResearchRunsBySubjectID[subjectID] ?? []
        if let index = runs.firstIndex(where: { $0.recordID == record.id }) {
            runs[index] = snapshot
        } else {
            runs.append(snapshot)
        }
        activeResearchRunsBySubjectID[subjectID] = runs
    }

    private func removeActiveRun(recordID: String) {
        for subjectID in Array(activeResearchRunsBySubjectID.keys) {
            guard let runs = activeResearchRunsBySubjectID[subjectID] else { continue }
            let filtered = runs.filter { $0.recordID != recordID }
            if filtered.isEmpty {
                activeResearchRunsBySubjectID.removeValue(forKey: subjectID)
            } else if filtered.count != runs.count {
                activeResearchRunsBySubjectID[subjectID] = filtered
            }
        }
    }

    /// Re-reads only the active records for one already-confirmed subject.
    /// Search disclosures call this on expansion so progress is current at the
    /// moment the reader asks to see it.
    func refreshActiveResearchRuns(subjectID: String) async -> [WorkspaceSearchRunSnapshot] {
        if !didLoadIndex { await reloadIfNeeded() }
        guard didLoadIndex else { return [] }
        let expectedRevision = revision
        let recordIDs = subjectsByRecordID.compactMap { entry in
            entry.value == subjectID ? entry.key : nil
        }.sorted()
        var snapshots: [WorkspaceSearchRunSnapshot] = []
        for recordID in recordIDs {
            guard let record = await researchStore.record(id: recordID), record.status.isActive else { continue }
            snapshots.append(Self.snapshot(record: record, subjectID: subjectID))
        }
        guard revision == expectedRevision, didLoadIndex else { return [] }
        if snapshots.isEmpty { activeResearchRunsBySubjectID.removeValue(forKey: subjectID) }
        else { activeResearchRunsBySubjectID[subjectID] = snapshots }
        return snapshots
    }

    private static func snapshot(
        record: ResearchRecord,
        subjectID: String
    ) -> WorkspaceSearchRunSnapshot {
        WorkspaceSearchRunSnapshot(
            recordID: record.id,
            subjectID: subjectID,
            topic: record.topic,
            status: record.status,
            phase: record.run.phase,
            queriesCompleted: record.run.queriesCompleted,
            queriesPlanned: record.run.queriesPlanned,
            pagesRead: record.run.pagesRead,
            progressFacts: record.run.progressFacts
        )
    }

    // MARK: - Semantic versions

    /// Fields that can change what a search can find. Read state, run
    /// progress, access time and notification bookkeeping are deliberately
    /// absent, so those writes do not force a rebuild.
    private static func searchVersion(for record: ResearchRecord) -> String {
        searchVersion(
            recordID: record.id,
            updatedAt: record.updatedAt,
            hasReport: record.report != nil,
            topic: record.topic,
            seedURL: record.seed.url,
            aliasCount: record.aliases.count,
            reportVersion: record.reportVersion,
            strength: record.strength,
            verdict: record.report?.verification?.verdict
        )
    }

    private static func searchVersion(for entry: ResearchIndexEntry) -> String {
        searchVersion(
            recordID: entry.id,
            updatedAt: entry.updatedAt,
            hasReport: entry.hasReport,
            topic: entry.topic,
            seedURL: entry.seedURL,
            aliasCount: entry.aliasCount,
            reportVersion: entry.reportVersion,
            strength: entry.strength,
            verdict: entry.verdict
        )
    }

    private static func searchVersion(
        recordID: String,
        updatedAt: Date,
        hasReport: Bool,
        topic: String,
        seedURL: String?,
        aliasCount: Int,
        reportVersion: Int,
        strength: Int,
        verdict: VerificationReport.Verdict?
    ) -> String {
        [
            "r1",
            recordID,
            topic,
            seedURL ?? "",
            String(updatedAt.timeIntervalSince1970.bitPattern),
            hasReport ? "1" : "0",
            String(aliasCount),
            String(reportVersion),
            String(strength),
            verdict?.rawValue ?? "",
        ].joined(separator: "\u{1F}")
    }

    /// Body-only fields the light projection does not expose. Order is kept
    /// because the indexed snippet preserves alias order.
    private static func detailFingerprint(for record: ResearchRecord) -> String {
        [
            record.seed.title,
            record.aliases
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: "\u{1F}"),
        ].joined(separator: "\u{1E}")
    }

    /// Digest of every field the index documents are built from. It is
    /// computed from the light record projection, so an unchanged digest means
    /// neither a rebuild nor an index file write is needed.
    private static func sourceDigest(
        subjects: [WorkspaceSubject],
        records: [ResearchIndexEntry],
        events: [NewsEvent],
        answers: [AISearchArchiveEntry]
    ) -> String {
        var parts: [String] = ["workspace-search-v1"]

        for subject in subjects.sorted(by: { $0.id < $1.id }) {
            parts.append([
                "s",
                subject.id,
                subject.title,
                subject.normalizedAliases.joined(separator: "\u{1F}"),
                String(subject.lastActivityAt.timeIntervalSince1970.bitPattern),
                subject.researchRecordIDs.sorted().joined(separator: ","),
                subject.eventIDs.sorted().joined(separator: ","),
            ].joined(separator: "\u{1E}"))
        }

        for entry in records.sorted(by: { $0.id < $1.id }) {
            parts.append("r" + searchVersion(for: entry))
        }

        // Only linked events can produce a document. Link changes are already
        // covered by the subject entries above.
        let linkedEventIDs = Set(subjects.flatMap(\.eventIDs))
        let linkedEvents = events
            .filter { linkedEventIDs.contains($0.id) }
            .sorted { $0.id < $1.id }
        for event in linkedEvents {
            var fields = ["e", event.id]
            for item in event.evidence {
                fields.append([
                    item.url,
                    item.title,
                    item.excerpt,
                    item.sourceName,
                    stamp(item.publishedAt),
                    stamp(item.fetchedAt),
                ].joined(separator: "\u{1F}"))
            }
            parts.append(fields.joined(separator: "\u{1E}"))
        }

        for entry in answers where entry.origin == .readerSearch {
            // Archive entries are immutable once recorded; identity and
            // creation time are enough to notice add/prune/clear.
            parts.append([
                "a",
                entry.id.uuidString,
                entry.origin.rawValue,
                stamp(entry.createdAt),
            ].joined(separator: "\u{1E}"))
        }

        return ContentIdentity.digest(parts.joined(separator: "\u{1D}"))
    }

    private static func stamp(_ date: Date?) -> String {
        date.map { String($0.timeIntervalSince1970.bitPattern) } ?? ""
    }

    /// Explicit `在网页中查找` only. Never called by `searchLocal`.
    func searchWeb(
        _ text: String,
        language: AppLanguage,
        settings: AppSettings
    ) async throws -> SearchBatch {
        let keys = await SearchKeyStore.loadAll()
        return try await gateway.search(
            text: text,
            language: language,
            enabledProviders: settings.enabledSearchProviders,
            keys: keys
        )
    }

    /// Stage 3 hook: an explicit web result can become a review lead for the
    /// current subject. It is stored with `origin: .research` and stays
    /// unverified; it never enters a report's evidence array.
    @discardableResult
    func saveWebHitAsCandidate(
        _ hit: SearchHit,
        subjectID: String,
        now: Date = Date()
    ) async -> WorkspaceUpdateCandidate? {
        guard await store.subject(id: subjectID) != nil else { return nil }
        let candidate = WorkspaceUpdateCandidate(
            id: WorkspaceUpdateCandidate.identity(subjectID: subjectID, url: hit.url),
            subjectID: subjectID,
            title: hit.title,
            url: hit.url,
            sourceName: hit.provider.displayName,
            publishedAt: hit.publishedAt,
            discoveredAt: now,
            origin: .research
        )
        let existing = await store.updates(subjectID: subjectID)
        guard !existing.contains(where: { $0.id == candidate.id }) else {
            return candidate
        }
        do {
            try await store.saveUpdates(existing + [candidate], for: subjectID)
            return candidate
        } catch {
            return nil
        }
    }
}

/// Lock-protected notification mailbox. NotificationCenter calls this
/// synchronously on the posting thread, so it must never touch main-actor
/// state; only `NSLock` and value types are used here.
private final class ChangeMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var structuralEpoch: UInt64 = 0
    private var recordIDs: Set<String> = []

    func enqueue(name: Notification.Name, recordID: String?) {
        lock.lock()
        defer { lock.unlock() }
        if name == .researchRecordsChanged, let recordID {
            recordIDs.insert(recordID)
        } else {
            structuralEpoch &+= 1
        }
    }

    var epoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return structuralEpoch
    }

    func takeRecordIDs() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        let current = recordIDs
        recordIDs.removeAll()
        return current
    }
}
