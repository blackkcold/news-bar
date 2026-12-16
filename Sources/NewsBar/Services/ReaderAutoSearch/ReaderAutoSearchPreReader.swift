import Foundation

/// Bounded zero-dispatch pre-read for the first useful candidate batch.
///
/// The automatic side window used to wait for every query and provider retry
/// before reading any page. That wasted the overlap between search and page
/// preparation. This helper starts only after the first batch contains an
/// on-topic, unique candidate and only calls the strict fetcher's
/// inline/cache-only path: no socket is opened, so it cannot raise the
/// five-request ceiling or race the network budget.
///
/// Results are kept by canonical URL. The final read path consults this store
/// first, so a page that was already prefetched is not fetched a second time,
/// and a candidate that later drops out of the final list is never emitted.
final class ReaderAutoSearchPreReader: @unchecked Sendable {
    typealias PrefetchHandler = @Sendable (SearchHit) async -> PageReadOutcome?

    private let prefetch: PrefetchHandler
    private let limits: ReaderAutoSearchLimits
    private let deadline: Date
    private let now: @Sendable () -> Date
    private let isAllowed: @Sendable () async -> Bool

    private let lock = NSLock()
    private var documents: [String: ResearchDocument] = [:]
    private var started = false
    private var cancelled = false
    private var task: Task<Void, Never>?

    init(
        prefetch: @escaping PrefetchHandler,
        limits: ReaderAutoSearchLimits,
        deadline: Date,
        now: @escaping @Sendable () -> Date,
        isAllowed: @escaping @Sendable () async -> Bool
    ) {
        self.prefetch = prefetch
        self.limits = limits.normalized
        self.deadline = deadline
        self.now = now
        self.isAllowed = isAllowed
    }

    /// Starts at most once, and only when the batch has a candidate worth
    /// preparing. Off-topic rows, duplicates and rows already seen are ignored.
    func observe(_ batch: ReaderAutoSearchCandidateBatch) {
        guard limits.targetReadPages > 0, limits.maxReadDispatches > 0 else { return }

        lock.lock()
        guard !started, !cancelled else {
            lock.unlock()
            return
        }
        var seen: Set<String> = []
        let hits = batch.candidates.compactMap { candidate -> SearchHit? in
            guard candidate.isOnTopic, candidate.duplicateOf == nil else { return nil }
            let canonical = ContentIdentity.canonicalURL(candidate.hit.url)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else { return nil }
            return candidate.hit
        }
        guard !hits.isEmpty else {
            lock.unlock()
            return
        }
        started = true
        let capped = Array(hits.prefix(limits.maxReadDispatches))
        // Publish the task before releasing the lock so a caller that observes
        // the batch can immediately wait for this exact prefetch.
        task = Task { [weak self] in
            await self?.run(capped)
        }
        lock.unlock()
    }

    /// Canonical URL lookup for the final read path. `nil` means the page was
    /// not prefetched; the caller may then use its normal bounded read.
    func document(for url: String) -> ResearchDocument? {
        let canonical = ContentIdentity.canonicalURL(url)
        guard !canonical.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return documents[canonical]
    }

    /// Waits for the bounded prefetch. Every lookup also races the session
    /// deadline, so this cannot keep the run open past it.
    func waitUntilFinished() async {
        let task = currentTask()
        await task?.value
    }

    private func currentTask() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return task
    }

    /// Synchronous best-effort stop, used by every early service exit.
    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    // MARK: - Work

    private func run(_ hits: [SearchHit]) async {
        let workerCount = max(1, min(limits.readConcurrency, hits.count))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask { [weak self] in
                    await self?.worker(hits)
                }
            }
            await group.waitForAll()
        }
    }

    private func worker(_ hits: [SearchHit]) async {
        while true {
            guard !isCancelled else { return }
            guard await isAllowed() else { return }
            guard now() < deadline else { return }
            let index = nextIndex(upTo: hits.count)
            guard let index else { return }

            let outcome = await ReaderAutoSearchDeadline.run(
                deadline: deadline,
                now: now
            ) { [prefetch] in
                await prefetch(hits[index])
            }
            guard !isCancelled else { return }
            guard case .value(.some(.document(let document))) = outcome else { continue }
            store(document)
        }
    }

    private func nextIndex(upTo count: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, cursor < count else { return nil }
        let index = cursor
        cursor += 1
        return index
    }

    private var cursor = 0

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func store(_ document: ResearchDocument) {
        let canonical = document.canonicalURL.isEmpty
            ? ContentIdentity.canonicalURL(document.url)
            : document.canonicalURL
        guard !canonical.isEmpty else { return }
        lock.lock()
        if !cancelled, documents[canonical] == nil {
            documents[canonical] = document
        }
        lock.unlock()
    }
}
