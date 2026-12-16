import Foundation

/// One ordered H2 delivery frame for the current search run.
///
/// The adapter owns wire decoding and maps AI Core stages to `Stage`. The
/// session consumes this value on the main actor through its independent
/// delivery callback; the legacy `.candidates/.pages/.summary` switch never
/// guesses H2 kinds. This type intentionally depends only on NewsBar types and
/// has no AI Core import.
struct ReaderSearchDelivery: Sendable, Equatable {
    let runID: UUID
    let authorizationEpoch: Int
    let seq: UInt64
    let revision: Int
    let kind: Kind

    enum Kind: Sendable, Equatable {
        case stage(Stage)
        case candidatePatch(ReaderAutoSearchCandidateBatch)
        case evidenceReplaced(ReaderAutoSearchEvidenceSnapshot)
        case evidenceFrozen
        case verifiedUnit(ReaderAutoSearchSummary.Point)
        case complete(ReaderAutoSearchSummary)
        case ended(ReaderAutoSearchEnd)
    }

    enum Stage: Sendable, Equatable, CaseIterable {
        case checking
        case supplementing
        case generating
        case verifying
    }

    init(
        runID: UUID,
        authorizationEpoch: Int,
        seq: UInt64,
        revision: Int,
        kind: Kind
    ) {
        self.runID = runID
        self.authorizationEpoch = authorizationEpoch
        self.seq = seq
        self.revision = revision
        self.kind = kind
    }
}

enum ReaderSearchDeliveryError: Error, Equatable, Sendable {
    case invalidSequence
    case outOfOrder
    case sequenceGap(expected: UInt64, actual: UInt64)
    case duplicateSequence
    case invalidRevision
    case outOfOrderRevision
    case invalidSnapshot
    case missingSource
    case sourceReplaced
    case missingFrozenEvidence
    case frozenEvidenceChanged
    case unfrozenPublication
    case frameTooLarge
    case invalidPoint
    case duplicateVerifiedUnit
    case invalidPrefix
    case duplicateCompletion
    case invalidTerminal
    case afterComplete
}

enum ReaderSearchDeliveryOutcome: Equatable, Sendable {
    case accepted
    case ignored
    case rejected(ReaderSearchDeliveryError)
}

/// Validates the monotonic H2 stream for one run and one authorization epoch.
///
/// It is a value type consumed on the session's main actor. A stale run ID or
/// wrong epoch is dropped; exact same-sequence replays are dropped; a gap,
/// out-of-order/replacement snapshot, same-sequence conflict, replaced source
/// or quote, publication before freeze, changed prefix, duplicate completion,
/// or success without completion terminates the stream with a protocol error.
/// Events after a terminal end are dropped. `invalidate()` clears every piece
/// of external content synchronously for revocation/privacy/offline teardown.
struct ReaderSearchDeliveryValidator: Sendable {
    static let maxSequence: UInt64 = 64
    static let maxRevision = 2
    static let maxVerifiedUnits = 2
    static let maxFrameCharacters = 64_000
    static let maxSnapshotSources = 24
    static let maxCandidates = ReaderAutoSearchLimits.standard.maxCandidates
    static let maxPoints = ReaderAutoSearchSummaryBuilder.maxPoints

    let runID: UUID
    let authorizationEpoch: Int

    private(set) var lastSequence: UInt64 = 0
    private(set) var revision: Int = 0
    private(set) var stage: ReaderSearchDelivery.Stage?
    private(set) var candidatesPatch: ReaderAutoSearchCandidateBatch?
    private(set) var visibleSnapshot: ReaderAutoSearchEvidenceSnapshot?
    private(set) var frozenRevision: Int?
    private(set) var frozenSnapshot: ReaderAutoSearchEvidenceSnapshot?
    private(set) var verifiedPoints: [ReaderAutoSearchSummary.Point] = []
    private(set) var completedSummary: ReaderAutoSearchSummary?
    private(set) var terminalEnd: ReaderAutoSearchEnd?
    private(set) var protocolError: ReaderSearchDeliveryError?
    private(set) var isInvalidated = false

    private var seen: [UInt64: ReaderSearchDelivery] = [:]

    init(runID: UUID, authorizationEpoch: Int) {
        self.runID = runID
        self.authorizationEpoch = authorizationEpoch
    }

    var isTerminal: Bool { terminalEnd != nil }

    /// Synchronous permission/teardown barrier. No further frame is accepted
    /// and all displayed/retryable external output is cleared at once.
    mutating func invalidate() {
        isInvalidated = true
        clearAcceptedState()
        seen.removeAll()
        lastSequence = 0
        revision = 0
        stage = nil
    }

    mutating func receive(_ delivery: ReaderSearchDelivery) -> ReaderSearchDeliveryOutcome {
        if isInvalidated || protocolError != nil {
            return .ignored
        }
        // Late frames from another run or an older permission epoch are
        // dropped, never allowed to rebind this run.
        guard delivery.runID == runID,
              delivery.authorizationEpoch == authorizationEpoch
        else { return .ignored }
        // Terminal state is final; late events are dropped even if their
        // sequence would otherwise continue.
        if terminalEnd != nil { return .ignored }

        if let seenFrame = seen[delivery.seq] {
            return seenFrame == delivery ? .ignored : fail(.duplicateSequence)
        }
        guard delivery.seq > 0, delivery.seq <= Self.maxSequence else {
            return fail(.invalidSequence)
        }
        let expected = lastSequence &+ 1
        if delivery.seq < expected { return fail(.outOfOrder) }
        if delivery.seq > expected {
            return fail(.sequenceGap(expected: expected, actual: delivery.seq))
        }

        if completedSummary != nil {
            if case .ended = delivery.kind {
                // Allowed to close the run after complete.
            } else {
                return fail(.afterComplete)
            }
        }

        switch delivery.kind {
        case .stage(let stage):
            guard validStageRevision(delivery.revision),
                  stageAccepted(stage)
            else { return fail(.invalidRevision) }
            self.stage = stage
        case .candidatePatch(let batch):
            guard frozenRevision == nil else { return fail(.frozenEvidenceChanged) }
            guard validCandidateRevision(delivery.revision) else {
                return fail(
                    delivery.revision < revision ? .outOfOrderRevision : .invalidRevision
                )
            }
            guard Self.validateCandidateBatch(batch) else {
                return fail(.frameTooLarge)
            }
            candidatesPatch = batch
        case .evidenceReplaced(let snapshot):
            guard frozenRevision == nil else { return fail(.frozenEvidenceChanged) }
            let next = revision + 1
            if delivery.revision <= revision {
                return fail(.outOfOrderRevision)
            }
            guard delivery.revision == next, delivery.revision <= Self.maxRevision else {
                return fail(.invalidRevision)
            }
            guard let validated = Self.validateSnapshot(snapshot) else {
                return fail(.invalidSnapshot)
            }
            if let previous = visibleSnapshot {
                guard Self.snapshotPreserves(previous, in: validated) else {
                    return fail(.sourceReplaced)
                }
            }
            revision = delivery.revision
            visibleSnapshot = validated
        case .evidenceFrozen:
            guard frozenRevision == nil else { return fail(.frozenEvidenceChanged) }
            guard delivery.revision == revision else { return fail(.invalidRevision) }
            guard let snapshot = visibleSnapshot,
                  let frozen = Self.freezeSnapshot(snapshot)
            else { return fail(.missingFrozenEvidence) }
            frozenRevision = revision
            frozenSnapshot = frozen
            visibleSnapshot = frozen
        case .verifiedUnit(let point):
            guard let frozen = frozenSnapshot, let frozenRev = frozenRevision else {
                return fail(.unfrozenPublication)
            }
            guard delivery.revision == frozenRev else { return fail(.invalidRevision) }
            guard verifiedPoints.count < Self.maxVerifiedUnits else {
                return fail(.frameTooLarge)
            }
            guard Self.validatePoint(point, against: frozen) else {
                return fail(.invalidPoint)
            }
            if verifiedPoints.contains(where: { $0.id == point.id }) {
                return fail(.duplicateVerifiedUnit)
            }
            verifiedPoints.append(point)
        case .complete(let summary):
            guard let frozen = frozenSnapshot, let frozenRev = frozenRevision else {
                return fail(.unfrozenPublication)
            }
            guard delivery.revision == frozenRev else { return fail(.invalidRevision) }
            guard completedSummary == nil else { return fail(.duplicateCompletion) }
            guard Self.validateSummary(summary, against: frozen) else {
                return fail(.invalidPoint)
            }
            guard summary.sources == frozen.sources else {
                return fail(.sourceReplaced)
            }
            if !verifiedPoints.isEmpty {
                guard summary.points.count >= verifiedPoints.count,
                      Array(summary.points.prefix(verifiedPoints.count)) == verifiedPoints
                else { return fail(.invalidPrefix) }
            }
            completedSummary = summary
            verifiedPoints = summary.points
        case .ended(let end):
            guard validEndRevision(delivery.revision) else {
                return fail(.invalidRevision)
            }
            switch end {
            case .completed(let completion):
                if let summary = completedSummary {
                    guard completion.producedSummary else { return fail(.invalidTerminal) }
                    verifiedPoints = summary.points
                } else {
                    guard !completion.producedSummary else { return fail(.invalidTerminal) }
                    verifiedPoints = []
                }
            case .localOnly, .cancelled, .invalidated, .failed:
                // Interruption removes every incomplete card immediately.
                verifiedPoints = []
                completedSummary = nil
            }
            terminalEnd = end
        }

        seen[delivery.seq] = delivery
        lastSequence = delivery.seq
        return .accepted
    }

    // MARK: - Revision rules

    private func validStageRevision(_ candidate: Int) -> Bool {
        if candidate == revision { return true }
        // A stage frame may precede the first snapshot/revision marker.
        if revision == 0, candidate == 1 { return true }
        return false
    }

    private func stageAccepted(_ stage: ReaderSearchDelivery.Stage) -> Bool {
        _ = stage
        return true
    }

    private func validCandidateRevision(_ candidate: Int) -> Bool {
        if revision == 0 { return candidate == 0 || candidate == 1 }
        return candidate == revision
    }

    private func validEndRevision(_ candidate: Int) -> Bool {
        if revision == 0 { return candidate == 0 || candidate == 1 }
        return candidate == revision
    }

    // MARK: - Validation

    private static func snapshotSourceMap(
        _ snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> [Int: AISearchSource]? {
        var sources: [Int: AISearchSource] = [:]
        for source in snapshot.sources {
            guard source.index > 0, sources[source.index] == nil else { return nil }
            sources[source.index] = source
        }
        return sources
    }

    /// Effective visible text per source index. The adapter's frozen
    /// `visibleEvidence` wins; a legacy snapshot without it falls back to the
    /// already-bounded source text, never to a fresh page fetch.
    static func visibleTexts(
        for snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> [Int: String]? {
        guard !snapshot.sources.isEmpty,
              snapshot.sources.count <= maxSnapshotSources,
              let sources = snapshotSourceMap(snapshot)
        else { return nil }
        guard let explicit = snapshot.visibleEvidence else {
            var texts: [Int: String] = [:]
            for (index, source) in sources {
                let text = source.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                texts[index] = source.text
            }
            return texts
        }
        guard explicit.count == sources.count else { return nil }
        var texts: [Int: String] = [:]
        for (index, text) in explicit {
            guard sources[index] != nil,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            texts[index] = text
        }
        return texts
    }

    private static func validateSnapshot(
        _ snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> ReaderAutoSearchEvidenceSnapshot? {
        guard !snapshot.sources.isEmpty,
              snapshot.sources.count <= maxSnapshotSources,
              snapshotSourceMap(snapshot) != nil,
              visibleTexts(for: snapshot) != nil
        else { return nil }
        guard frameCharacters(of: snapshot) <= maxFrameCharacters else { return nil }
        var normalized = snapshot
        if normalized.visibleEvidence == nil {
            normalized.visibleEvidence = visibleTexts(for: snapshot)
        }
        return normalized
    }

    private static func freezeSnapshot(
        _ snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> ReaderAutoSearchEvidenceSnapshot? {
        guard let validated = validateSnapshot(snapshot),
              let visible = visibleTexts(for: validated),
              !visible.isEmpty
        else { return nil }
        var frozen = validated
        frozen.visibleEvidence = visible
        return frozen
    }

    private static func snapshotPreserves(
        _ old: ReaderAutoSearchEvidenceSnapshot,
        in new: ReaderAutoSearchEvidenceSnapshot
    ) -> Bool {
        guard old.question == new.question,
              old.originalQuery == new.originalQuery,
              let oldSources = snapshotSourceMap(old),
              let newSources = snapshotSourceMap(new),
              let oldTexts = visibleTexts(for: old),
              let newTexts = visibleTexts(for: new)
        else { return false }
        for (index, oldSource) in oldSources {
            guard let newSource = newSources[index],
                  let oldText = oldTexts[index],
                  let newText = newTexts[index],
                  newSource.url == oldSource.url,
                  newSource.title == oldSource.title,
                  newText.hasPrefix(oldText)
            else { return false }
        }
        return true
    }

    private static func validateCandidateBatch(
        _ batch: ReaderAutoSearchCandidateBatch
    ) -> Bool {
        guard batch.candidates.count <= maxCandidates else { return false }
        var size = batch.query.count
        for candidate in batch.candidates {
            let hit = candidate.hit
            size += hit.url.count + hit.title.count + hit.snippet.count
            if size > maxFrameCharacters { return false }
        }
        return size <= maxFrameCharacters
    }

    private static func validatePoint(
        _ point: ReaderAutoSearchSummary.Point,
        against snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> Bool {
        let text = point.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              text.count <= ReaderAutoSearchSummaryBuilder.maxPointCharacters,
              !point.evidence.isEmpty,
              point.evidence.count <= 3,
              point.quotes.count == point.evidence.count,
              let visible = visibleTexts(for: snapshot)
        else { return false }
        for (index, quote) in zip(point.evidence, point.quotes) {
            guard let sourceText = visible[index] else { return false }
            let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 12,
                  trimmed.count <= 400,
                  sourceText.contains(trimmed)
            else { return false }
        }
        return true
    }

    private static func validateSummary(
        _ summary: ReaderAutoSearchSummary,
        against snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> Bool {
        guard !summary.points.isEmpty,
              summary.points.count <= maxPoints,
              summary.sources.count <= maxSnapshotSources,
              frameCharacters(of: summary) <= maxFrameCharacters
        else { return false }
        var ids: Set<Int> = []
        var texts: Set<String> = []
        for point in summary.points {
            guard ids.insert(point.id).inserted,
                  texts.insert(point.text).inserted,
                  validatePoint(point, against: snapshot)
            else { return false }
        }
        return true
    }

    private static func frameCharacters(
        of snapshot: ReaderAutoSearchEvidenceSnapshot
    ) -> Int {
        var size = snapshot.question.count + snapshot.originalQuery.count + snapshot.leadTitle.count
        for source in snapshot.sources {
            size += source.url.count + source.title.count + source.text.count + source.excerpt.count
        }
        if let visible = snapshot.visibleEvidence {
            for text in visible.values { size += text.count }
        }
        return size
    }

    private static func frameCharacters(of summary: ReaderAutoSearchSummary) -> Int {
        var size = summary.question.count + summary.model.count
        for point in summary.points {
            size += point.text.count
            for quote in point.quotes { size += quote.count }
        }
        for source in summary.sources {
            size += source.url.count + source.title.count + source.text.count + source.excerpt.count
        }
        return size
    }

    private mutating func fail(
        _ error: ReaderSearchDeliveryError
    ) -> ReaderSearchDeliveryOutcome {
        protocolError = error
        clearAcceptedState()
        seen.removeAll()
        return .rejected(error)
    }

    private mutating func clearAcceptedState() {
        stage = nil
        candidatesPatch = nil
        visibleSnapshot = nil
        frozenRevision = nil
        frozenSnapshot = nil
        verifiedPoints = []
        completedSummary = nil
        terminalEnd = nil
    }
}
