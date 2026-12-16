import Foundation

struct ReaderAutoSearchReadResult: Sendable, Equatable {
    var pages: [AISearchSource]
    var statuses: [ReadStatus]
    var dispatches: Int
    var successes: Int
    var reachedDeadline: Bool
    var aborted: Bool
}

struct ReaderAutoSearchSupplementReadResult: Sendable, Equatable {
    var status: ReadStatus
    var document: ResearchDocument?
    var source: AISearchSource?
    var dispatches: Int
    var successes: Int
    var reachedDeadline: Bool
    var aborted: Bool
}

enum ReaderAutoSearchReadOperationResult: Sendable, Equatable {
    case completed(ReaderAutoSearchSupplementReadResult)
    case denied(ReaderAutoSearchRunDenial)
}

struct ReaderAutoSearchReadStats: Sendable, Equatable {
    let dispatches: Int
    let successes: Int
    let remainingDispatches: Int
    let remainingSuccesses: Int
    /// One bounded extra success slot is reserved for a model-requested
    /// supplement read; the initial batch can never spend it.
    let remainingSupplementSuccesses: Int
    let reachedDeadline: Bool
    let aborted: Bool
    let busy: Bool
    let inFlight: Int
}

/// Bounded page reader for the side window.
///
/// `EvidenceReader` reads sequentially and has no deadline. Automatic expansion
/// needs a tighter shape: at most five fetch dispatches, at most two in flight,
/// at most three successful pages, and a hard 15-second session deadline.
/// This keeps the same evidence rules as the shared reader (normalized text,
/// the 200-character floor, duplicate marking) and reuses its helpers, but
/// schedules the attempts itself. Each fetch races the same absolute deadline
/// as the rest of the session, so one hung page cannot keep the stream open or
/// let a later fetch start.
enum ReaderAutoSearchPageReader {
    typealias ReadHandler = @Sendable (SearchHit) async throws -> PageReadOutcome

    static func read(
        candidates: [SearchHit],
        read: @escaping ReadHandler,
        limits: ReaderAutoSearchLimits,
        deadline: Date,
        now: @escaping @Sendable () -> Date,
        isAllowed: @escaping @Sendable () async -> Bool,
        onDispatch: @escaping @Sendable (Int, Int) async -> Void
    ) async -> ReaderAutoSearchReadResult {
        let ledger = ReaderAutoSearchReadLedger(
            limits: limits,
            deadline: deadline,
            now: now,
            isAllowed: isAllowed
        )
        return await ledger.readBatch(
            candidates: candidates,
            read: read,
            onDispatch: onDispatch
        )
    }

    /// Shared-ledger entry for the service run. The ledger owns dispatch,
    /// success, concurrency and candidate-attempt state across any later
    /// adapter supplement read.
    static func read(
        candidates: [SearchHit],
        read: @escaping ReadHandler,
        ledger: ReaderAutoSearchReadLedger,
        onDispatch: @escaping @Sendable (Int, Int) async -> Void
    ) async -> ReaderAutoSearchReadResult {
        await ledger.readBatch(
            candidates: candidates,
            read: read,
            onDispatch: onDispatch
        )
    }

    /// Deadline race for one page. Returns ordinary Sendable data so no error
    /// crosses the continuation.
    static func readOne(
        _ hit: SearchHit,
        read: @escaping ReadHandler,
        deadline: Date,
        now: @escaping @Sendable () -> Date
    ) async -> ReaderAutoSearchDeadline.Outcome<PageReadOutcome> {
        await ReaderAutoSearchDeadline.run(deadline: deadline, now: now) {
            do {
                return try await read(hit)
            } catch is CancellationError {
                return .failed(.unknown)
            } catch {
                return .failed(PageReader.failure(from: error))
            }
        }
    }
}

/// One reusable, bounded read ledger for a run.
///
/// The initial read batch and any later H2/adapter supplement share the same
/// five logical dispatches, three success slots, two in-flight workers and
/// attempted-candidate set. A successful read (body >= 200 characters) spends
/// a success slot even when later adoption rejects the page. Failed or short
/// attempts spend a dispatch slot only. Nothing here resets those counters.
actor ReaderAutoSearchReadLedger {
    private struct DocumentEntry: Sendable {
        let document: ResearchDocument
    }

    private enum Acceptance: Sendable {
        case accept
        case cancelled
        case unauthorized
        case deadline
    }

    private let limits: ReaderAutoSearchLimits
    private let deadline: Date
    private var supplementDeadline: Date
    private let now: @Sendable () -> Date
    private let isAllowed: @Sendable () async -> Bool
    private let gate: ReaderAutoSearchRunGate?

    private var dispatched = 0
    private var successes = 0
    private var inFlight = 0
    private var reachedDeadline = false
    private var aborted = false
    private var invalidated = false
    private var stopped = false
    private var activeOperation = false
    private var operationGeneration: UInt64 = 1
    private var attemptedKeys: Set<String> = []
    private var statusByKey: [String: ReadStatus] = [:]

    // Active batch state (at most one batch/supplement operation at a time).
    private var batchCandidates: [SearchHit] = []
    private var batchStatuses: [Int: ReadStatus] = [:]
    private var batchDocuments: [Int: DocumentEntry] = [:]
    private var cursor = 0

    init(
        limits: ReaderAutoSearchLimits,
        deadline: Date,
        now: @escaping @Sendable () -> Date,
        isAllowed: @escaping @Sendable () async -> Bool,
        gate: ReaderAutoSearchRunGate? = nil
    ) {
        self.limits = limits.normalized
        self.deadline = deadline
        self.supplementDeadline = deadline
        self.now = now
        self.isAllowed = isAllowed
        self.gate = gate
    }

    /// The summary stage owns a separate bounded window, so a model-requested
    /// supplement read may continue after the search/read phase cutoff while
    /// the initial batch deadline stays untouched.
    func setSupplementDeadline(_ deadline: Date) {
        supplementDeadline = max(supplementDeadline, deadline)
    }

    private var supplementSuccessCap: Int {
        guard limits.targetReadPages > 0 else { return 0 }
        return min(4, limits.targetReadPages + 1)
    }

    // MARK: - Initial batch

    func readBatch(
        candidates: [SearchHit],
        read: @escaping ReaderAutoSearchPageReader.ReadHandler,
        onDispatch: @escaping @Sendable (Int, Int) async -> Void
    ) async -> ReaderAutoSearchReadResult {
        let limits = self.limits
        let target = limits.targetReadPages
        let maxDispatches = limits.maxReadDispatches
        guard target > 0, maxDispatches > 0, !candidates.isEmpty else {
            return ReaderAutoSearchReadResult(
                pages: [],
                statuses: Array(repeating: .skipped, count: candidates.count),
                dispatches: 0,
                successes: 0,
                reachedDeadline: false,
                aborted: false
            )
        }
        if Task.isCancelled || invalidated || !gateAllows(nil) || activeOperation {
            if invalidated || !gateAllows(nil) { markInvalidated() }
            return ReaderAutoSearchReadResult(
                pages: [],
                statuses: Array(repeating: .skipped, count: candidates.count),
                dispatches: dispatched,
                successes: successes,
                reachedDeadline: reachedDeadline,
                aborted: true
            )
        }

        activeOperation = true
        operationGeneration = gate?.currentGeneration ?? 1
        batchCandidates = candidates
        batchStatuses = [:]
        batchDocuments = [:]
        cursor = 0
        stopped = false
        defer {
            activeOperation = false
            batchCandidates = []
            batchStatuses = [:]
            batchDocuments = [:]
            cursor = 0
        }

        let total = min(candidates.count, maxDispatches)
        let workerCount = max(1, min(limits.readConcurrency, maxDispatches))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask { [self] in
                    await worker(
                        read: read,
                        totalDispatches: total,
                        onDispatch: onDispatch
                    )
                }
            }
            await group.waitForAll()
        }

        let documents = batchDocuments.sorted { $0.key < $1.key }
        var pages: [AISearchSource] = []
        for (offset, entry) in documents.enumerated() {
            let document = entry.value.document
            guard candidates.indices.contains(entry.key) else { continue }
            let hit = candidates[entry.key]
            pages.append(
                AISearchSource(
                    index: offset + 1,
                    url: document.url,
                    title: document.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? hit.title
                        : document.title,
                    text: document.text,
                    textLimit: limits.pageTextCharacters,
                    publishedAt: document.publishedAt ?? hit.publishedAt,
                    fetchedAt: document.fetchedAt,
                    origin: .web,
                    provider: hit.provider
                )
            )
        }
        let statuses = candidates.indices.map { index in
            batchStatuses[index] ?? .skipped
        }
        return ReaderAutoSearchReadResult(
            pages: invalidated ? [] : EvidenceDeduplicator.markDuplicates(pages),
            statuses: statuses,
            dispatches: dispatched,
            successes: successes,
            reachedDeadline: reachedDeadline,
            aborted: aborted
        )
    }

    // MARK: - Batch workers

    private func worker(
        read: @escaping ReaderAutoSearchPageReader.ReadHandler,
        totalDispatches: Int,
        onDispatch: @escaping @Sendable (Int, Int) async -> Void
    ) async {
        while !Task.isCancelled {
            guard await verifyAuthorizationForNext() else {
                markInvalidated()
                return
            }
            guard let index = next() else { return }
            let key = ReaderAutoSearchAggregator.automaticURLKey(batchCandidates[index].url)
            await onDispatch(index + 1, totalDispatches)
            if Task.isCancelled {
                complete(index: index, key: key, status: .failed(.unknown), document: nil)
                return
            }
            let outcome = await ReaderAutoSearchPageReader.readOne(
                batchCandidates[index],
                read: read,
                deadline: deadline,
                now: now
            )
            switch outcome {
            case .deadline:
                markDeadline()
                complete(index: index, key: key, status: .failed(.timeout), document: nil)
                return
            case .cancelled:
                complete(index: index, key: key, status: .failed(.unknown), document: nil)
                return
            case .value(let value):
                if Task.isCancelled {
                    complete(index: index, key: key, status: .failed(.unknown), document: nil)
                    return
                }
                let acceptance = await verifyAcceptance(key: key)
                switch acceptance {
                case .cancelled:
                    complete(index: index, key: key, status: .failed(.unknown), document: nil)
                    return
                case .unauthorized:
                    markInvalidated()
                    complete(index: index, key: key, status: .failed(.unknown), document: nil)
                    return
                case .deadline:
                    markDeadline()
                    complete(index: index, key: key, status: .failed(.timeout), document: nil)
                    return
                case .accept:
                    if Task.isCancelled {
                        complete(index: index, key: key, status: .failed(.unknown), document: nil)
                        return
                    }
                    switch value {
                    case .document(let document):
                        let text = EvidenceReader.normalizedText(document.text)
                        guard text.count >= PageReader.minScrapedCharacters else {
                            complete(
                                index: index,
                                key: key,
                                status: .tooShort(characters: text.count),
                                document: nil
                            )
                            continue
                        }
                        let trimmed = ResearchDocument(
                            url: document.url,
                            title: document.title,
                            text: text,
                            publishedAt: document.publishedAt,
                            fetchedAt: document.fetchedAt,
                            source: document.source
                        )
                        complete(
                            index: index,
                            key: key,
                            status: .read(characters: text.count),
                            document: trimmed
                        )
                    case .tooShort(let characters):
                        complete(
                            index: index,
                            key: key,
                            status: .tooShort(characters: characters),
                            document: nil
                        )
                    case .failed(let failure):
                        complete(
                            index: index,
                            key: key,
                            status: .failed(failure),
                            document: nil
                        )
                    }
                }
            }
        }
    }

    /// `nil` means this worker should exit. It never sets `stopped` just
    /// because the success target is full: an in-flight failure frees a
    /// slot and the worker that observed it may still take the next one.
    private func next() -> Int? {
        guard !stopped, !aborted, !invalidated else { return nil }
        if now() >= deadline {
            reachedDeadline = true
            stopped = true
            return nil
        }
        guard dispatched < limits.maxReadDispatches else { return nil }
        guard successes + inFlight < limits.targetReadPages else { return nil }
        while cursor < batchCandidates.count {
            let index = cursor
            cursor += 1
            let hit = batchCandidates[index]
            let key = ReaderAutoSearchAggregator.automaticURLKey(hit.url)
            if attemptedKeys.contains(key) {
                batchStatuses[index] = .skipped
                continue
            }
            attemptedKeys.insert(key)
            statusByKey[key] = .skipped
            dispatched += 1
            inFlight += 1
            return index
        }
        return nil
    }

    private func complete(index: Int, key: String, status: ReadStatus, document: ResearchDocument?) {
        inFlight = max(0, inFlight - 1)
        guard !invalidated else { return }
        if batchCandidates.indices.contains(index) {
            batchStatuses[index] = status
            if let document {
                successes += 1
                batchDocuments[index] = DocumentEntry(document: document)
            }
        } else if document != nil {
            successes += 1
        }
        statusByKey[key] = status
    }

    // MARK: - Authorization / acceptance

    private func verifyAuthorizationForNext() async -> Bool {
        guard !invalidated, !aborted, gateAllows(nil) else { return false }
        let allowed = await isAllowed()
        guard !Task.isCancelled else { return false }
        guard !invalidated, gateAllows(operationGeneration) else { return false }
        return allowed
    }

    private func verifyAcceptance(key: String) async -> Acceptance {
        guard !invalidated, !aborted, gateAllows(operationGeneration) else {
            return .unauthorized
        }
        let allowed = await isAllowed()
        guard !Task.isCancelled else { return .cancelled }
        guard !invalidated, gateAllows(operationGeneration) else {
            return .unauthorized
        }
        guard allowed else {
            return .unauthorized
        }
        guard now() < deadline else {
            return .deadline
        }
        _ = key
        return .accept
    }

    // MARK: - Adapter supplement read

    /// Reads one unread admitted candidate using the shared ledger. It never
    /// resets counters and rejects late results after revocation, deadline or
    /// a newer generation.
    func readCandidate(
        _ hit: SearchHit,
        read: @escaping ReaderAutoSearchPageReader.ReadHandler,
        onDispatch: @escaping @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async -> ReaderAutoSearchReadOperationResult {
        if Task.isCancelled { return .denied(.cancelled) }
        if invalidated || !gateAllows(nil) {
            markInvalidated()
            return .denied(.stale)
        }
        guard !activeOperation else { return .denied(.busy) }
        activeOperation = true
        let generation = gate?.currentGeneration ?? 1
        operationGeneration = generation
        defer { activeOperation = false }

        guard await isAllowed() else {
            markInvalidated()
            return .denied(.unauthorized)
        }
        if Task.isCancelled { return .denied(.cancelled) }
        guard !invalidated, gateAllows(generation) else {
            markInvalidated()
            return .denied(.stale)
        }
        guard now() < supplementDeadline else {
            reachedDeadline = true
            return .denied(.deadline)
        }
        guard limits.targetReadPages > 0, limits.maxReadDispatches > 0 else {
            return .denied(.readBudget)
        }
        let key = ReaderAutoSearchAggregator.automaticURLKey(hit.url)
        guard !attemptedKeys.contains(key) else {
            return .denied(.candidateUnavailable)
        }
        guard successes < supplementSuccessCap,
              dispatched < limits.maxReadDispatches,
              successes + inFlight < supplementSuccessCap else {
            return .denied(.readBudget)
        }

        attemptedKeys.insert(key)
        statusByKey[key] = .skipped
        dispatched += 1
        inFlight += 1
        await onDispatch(dispatched, min(limits.maxReadDispatches, dispatched))

        if Task.isCancelled {
            inFlight = max(0, inFlight - 1)
            return .denied(.cancelled)
        }
        guard await isAllowed() else {
            inFlight = max(0, inFlight - 1)
            markInvalidated()
            return .denied(.unauthorized)
        }
        if Task.isCancelled {
            inFlight = max(0, inFlight - 1)
            return .denied(.cancelled)
        }
        guard !invalidated, gateAllows(generation) else {
            inFlight = max(0, inFlight - 1)
            markInvalidated()
            return .denied(.stale)
        }

        let outcome = await ReaderAutoSearchPageReader.readOne(
            hit,
            read: read,
            deadline: supplementDeadline,
            now: now
        )
        switch outcome {
        case .deadline:
            inFlight = max(0, inFlight - 1)
            reachedDeadline = true
            statusByKey[key] = .failed(.timeout)
            return .completed(
                ReaderAutoSearchSupplementReadResult(
                    status: .failed(.timeout),
                    document: nil,
                    source: nil,
                    dispatches: dispatched,
                    successes: successes,
                    reachedDeadline: true,
                    aborted: aborted
                )
            )
        case .cancelled:
            inFlight = max(0, inFlight - 1)
            if Task.isCancelled {
                return .denied(.cancelled)
            }
            guard await isAllowed() else {
                markInvalidated()
                return .denied(.unauthorized)
            }
            guard !invalidated, gateAllows(generation) else {
                markInvalidated()
                return .denied(.stale)
            }
            statusByKey[key] = .failed(.unknown)
            return .completed(
                ReaderAutoSearchSupplementReadResult(
                    status: .failed(.unknown),
                    document: nil,
                    source: nil,
                    dispatches: dispatched,
                    successes: successes,
                    reachedDeadline: reachedDeadline,
                    aborted: aborted
                )
            )
        case .value(let value):
            if Task.isCancelled {
                inFlight = max(0, inFlight - 1)
                return .denied(.cancelled)
            }
            guard await isAllowed() else {
                inFlight = max(0, inFlight - 1)
                markInvalidated()
                return .denied(.unauthorized)
            }
            if Task.isCancelled {
                inFlight = max(0, inFlight - 1)
                return .denied(.cancelled)
            }
            guard !invalidated, gateAllows(generation) else {
                inFlight = max(0, inFlight - 1)
                markInvalidated()
                return .denied(.stale)
            }
            guard now() < supplementDeadline else {
                inFlight = max(0, inFlight - 1)
                reachedDeadline = true
                statusByKey[key] = .failed(.timeout)
                return .completed(
                    ReaderAutoSearchSupplementReadResult(
                        status: .failed(.timeout),
                        document: nil,
                        source: nil,
                        dispatches: dispatched,
                        successes: successes,
                        reachedDeadline: true,
                        aborted: aborted
                    )
                )
            }
            inFlight = max(0, inFlight - 1)
            switch value {
            case .document(let document):
                let text = EvidenceReader.normalizedText(document.text)
                guard text.count >= PageReader.minScrapedCharacters else {
                    statusByKey[key] = .tooShort(characters: text.count)
                    return .completed(
                        ReaderAutoSearchSupplementReadResult(
                            status: .tooShort(characters: text.count),
                            document: nil,
                            source: nil,
                            dispatches: dispatched,
                            successes: successes,
                            reachedDeadline: reachedDeadline,
                            aborted: aborted
                        )
                    )
                }
                let trimmed = ResearchDocument(
                    url: document.url,
                    title: document.title,
                    text: text,
                    publishedAt: document.publishedAt,
                    fetchedAt: document.fetchedAt,
                    source: document.source
                )
                successes += 1
                let source = AISearchSource(
                    index: successes,
                    url: trimmed.url,
                    title: trimmed.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? hit.title
                        : trimmed.title,
                    text: trimmed.text,
                    textLimit: limits.pageTextCharacters,
                    publishedAt: trimmed.publishedAt ?? hit.publishedAt,
                    fetchedAt: trimmed.fetchedAt,
                    origin: .web,
                    provider: hit.provider
                )
                statusByKey[key] = .read(characters: text.count)
                return .completed(
                    ReaderAutoSearchSupplementReadResult(
                        status: .read(characters: text.count),
                        document: trimmed,
                        source: source,
                        dispatches: dispatched,
                        successes: successes,
                        reachedDeadline: reachedDeadline,
                        aborted: aborted
                    )
                )
            case .tooShort(let characters):
                statusByKey[key] = .tooShort(characters: characters)
                return .completed(
                    ReaderAutoSearchSupplementReadResult(
                        status: .tooShort(characters: characters),
                        document: nil,
                        source: nil,
                        dispatches: dispatched,
                        successes: successes,
                        reachedDeadline: reachedDeadline,
                        aborted: aborted
                    )
                )
            case .failed(let failure):
                statusByKey[key] = .failed(failure)
                return .completed(
                    ReaderAutoSearchSupplementReadResult(
                        status: .failed(failure),
                        document: nil,
                        source: nil,
                        dispatches: dispatched,
                        successes: successes,
                        reachedDeadline: reachedDeadline,
                        aborted: aborted
                    )
                )
            }
        }
    }

    // MARK: - State

    func stats() -> ReaderAutoSearchReadStats {
        ReaderAutoSearchReadStats(
            dispatches: dispatched,
            successes: successes,
            remainingDispatches: max(0, limits.maxReadDispatches - dispatched),
            remainingSuccesses: max(0, limits.targetReadPages - successes),
            remainingSupplementSuccesses: max(0, supplementSuccessCap - successes),
            reachedDeadline: reachedDeadline,
            aborted: aborted,
            busy: activeOperation,
            inFlight: inFlight
        )
    }

    func status(forKey key: String) -> ReadStatus? {
        statusByKey[key]
    }

    func markInvalidated() {
        guard !invalidated else { return }
        invalidated = true
        aborted = true
        stopped = true
        attemptedKeys.removeAll(keepingCapacity: false)
        statusByKey.removeAll(keepingCapacity: false)
        batchDocuments.removeAll(keepingCapacity: false)
        if !activeOperation {
            batchCandidates.removeAll(keepingCapacity: false)
            batchStatuses.removeAll(keepingCapacity: false)
            cursor = 0
        }
        gate?.invalidate()
    }

    func abort() {
        aborted = true
        stopped = true
    }

    func markDeadline() {
        reachedDeadline = true
    }

    func invalidate() {
        markInvalidated()
        if !activeOperation {
            batchCandidates.removeAll(keepingCapacity: false)
            batchStatuses.removeAll(keepingCapacity: false)
            batchDocuments.removeAll(keepingCapacity: false)
            cursor = 0
        }
    }

    private func gateAllows(_ captured: UInt64?) -> Bool {
        guard let gate else { return true }
        if let captured {
            return gate.isCurrent(captured)
        }
        return !gate.isInvalidated
    }
}
